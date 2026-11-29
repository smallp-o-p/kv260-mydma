`timescale 1ns / 1ps
// axi_controller.v - matmul sequencer for one compute block. It feeds the
// block and says when each granule's results are ready; it never touches the
// results themselves.
//
//   activation_buffer --rd_*--> [ controller ] --t_valid/t_clear/t_a/t_b--> compute block
//   weight lanes s_w0..3 -----> [            ] <--t_done--------------------      |
//                               [            ] --gr_* (granule descriptor)--> output stage --> axi_dma_4 S2MM
//                               [            ] <--gr_ready------------------      ^ t_c
//
// The output stage (dequant_accumulator.v for the FP8 path, raw_sums_out.v
// for blocks that need no decode) takes the block's t_c when it accepts the
// descriptor, and owns the S2MM stream.
//
// Per LINEAR call:
//   * The buffer holds x as 8G words (16 codes per word, G = K/128), then
//     G more words: s_a[g] (fp32, bytes 0-3) at word 8G + g. So
//     beat_count = 9G, and G comes from it: there is no header.
//   * Weights arrive as granules: 1 scale beat + 128 rows (one k each).
//     Order: for quad, for g, for lane p = 0..3 (see fp8_golden.py).
//   * For every granule the block gets 128 steps, then the controller sends
//     a granule descriptor (scales, lane, first/last group, last of call)
//     and waits until the output stage accepts it.
//   * The call ends after lane 3's granule whose last row carries TLAST.
//   * The block has no start/end markers: t_clear zeroes its sums before a
//     granule's 128 steps, and after the last step the controller waits
//     for the block's t_done (no step in flight) before sending the
//     descriptor. t_clear for the next granule only comes after the
//     descriptor was accepted, so t_c is stable while the output stage
//     latches it.
//
// See the "Matmul controller sketch" doc for the full design.

module axi_controller #(
    parameter AXI_STREAM_DATA_BITS = 128,
    parameter ADDR_WIDTH = 12
)(
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_w0:s_w1:s_w2:s_w3, ASSOCIATED_RESET aresetn" *)
    input  wire aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire aresetn,

    // ---- activation buffer (read side) ----
    input  wire                            loaded,
    input  wire [ADDR_WIDTH-1:0]           beat_count,
    input  wire [AXI_STREAM_DATA_BITS-1:0] rd_data,
    input  wire                            rd_valid,
    output wire                            rd_en,
    output wire [ADDR_WIDTH-1:0]           rd_addr,
    output reg                             rel,

    // ---- compute block (plain wires, no AXI) ----
    output wire                            t_valid, t_clear,
    output wire [AXI_STREAM_DATA_BITS-1:0] t_a,      // 16 x 8-bit, row i in byte i
    output wire [AXI_STREAM_DATA_BITS-1:0] t_b,      // 16 x 8-bit, column c in byte c
    input  wire                            t_done,   // no step in flight: t_c is final

    // ---- granule descriptor to the output stage (valid/ready) ----
    output wire                            gr_valid,     // this granule's t_c is final
    input  wire                            gr_ready,     // the output stage took it (and t_c)
    output wire [31:0]                     gr_sa,        // activation scale s_a[g]
    output wire [31:0]                     gr_sw,        // weight scale of this granule
    output wire [1:0]                      gr_bank,      // lane p = output tile 4q+p
    output wire                            gr_first,     // g = 0
    output wire                            gr_last_g,    // g = G-1: the outputs are complete
    output wire                            gr_last_call, // last granule of the call

    // ---- sticky error: bad beat_count or misplaced TLAST (ILA / LED).
    //      A bad beat_count releases the buffer without running the call,
    //      so the DMAs time out instead of returning wrong numbers. ----
    output reg                             err,

    // ---- weight lane 0 ----
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w0 TDATA" *)  input  wire [AXI_STREAM_DATA_BITS-1:0]   s_w0_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w0 TKEEP" *)  input  wire [AXI_STREAM_DATA_BITS/8-1:0] s_w0_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w0 TLAST" *)  input  wire                              s_w0_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w0 TVALID" *) input  wire                              s_w0_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w0 TREADY" *) output wire                              s_w0_tready,
    // ---- weight lane 1 ----
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w1 TDATA" *)  input  wire [AXI_STREAM_DATA_BITS-1:0]   s_w1_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w1 TKEEP" *)  input  wire [AXI_STREAM_DATA_BITS/8-1:0] s_w1_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w1 TLAST" *)  input  wire                              s_w1_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w1 TVALID" *) input  wire                              s_w1_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w1 TREADY" *) output wire                              s_w1_tready,
    // ---- weight lane 2 ----
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w2 TDATA" *)  input  wire [AXI_STREAM_DATA_BITS-1:0]   s_w2_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w2 TKEEP" *)  input  wire [AXI_STREAM_DATA_BITS/8-1:0] s_w2_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w2 TLAST" *)  input  wire                              s_w2_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w2 TVALID" *) input  wire                              s_w2_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w2 TREADY" *) output wire                              s_w2_tready,
    // ---- weight lane 3 ----
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w3 TDATA" *)  input  wire [AXI_STREAM_DATA_BITS-1:0]   s_w3_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w3 TKEEP" *)  input  wire [AXI_STREAM_DATA_BITS/8-1:0] s_w3_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w3 TLAST" *)  input  wire                              s_w3_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w3 TVALID" *) input  wire                              s_w3_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w3 TREADY" *) output wire                              s_w3_tready
);
    localparam W = AXI_STREAM_DATA_BITS;

    // ------------------------------------------------------------------
    // States. Each one does one job and says where to go next.
    // ------------------------------------------------------------------
    localparam [2:0] IDLE  = 3'd0,   // wait for the buffer to be loaded
                     LOADA = 3'd1,   // copy group g's 8 code words into A_REG, then s_a[g]
                     SCALE = 3'd2,   // pop lane p's scale beat
                     RUN   = 3'd3,   // 128 steps: pop a row, feed the tile
                     WAIT  = 3'd4,   // wait for the tile's t_done
                     HAND  = 3'd5,   // send the granule descriptor, wait for gr_ready
                     NEXT  = 3'd6,   // loop bookkeeping: next lane / group / quad / done
                     REL   = 3'd7;   // hand the buffer back
    reg [2:0] current_state;

    // ------------------------------------------------------------------
    // Loop counters (a hardware loop = a register + a state)
    //   for g in 0..G-1:        group (128 k each)
    //     for p in 0..3:        lane, i.e. output tile 4q+p
    //       for kk in 0..127:   one row/step per popped beat
    //   ...repeated per quad until lane 3's TLAST.
    // ------------------------------------------------------------------
    localparam MAX_G = 24;   // K <= 3072
    reg [4:0]  G;            // number of K-groups, beat_count / 9
    // beat_count / 9 without a divider: x * 57 >> 9 is exact for multiples of 9 below 4608
    // Registered in two steps (timing). IDLE only starts once loaded has been
    // high for 3 clocks in a row, so G9 and bad_len belong to this load.
    reg  [ADDR_WIDTH+5:0] bc57;
    reg  [ADDR_WIDTH-1:0] bc_r;
    reg  [ADDR_WIDTH-4:0] G9;
    reg                   bad_len;
    reg  [1:0]            ld_q;      // loaded, 1 and 2 clocks ago (continuously)
    always @(posedge aclk) begin
        bc57    <= beat_count * 57;
        bc_r    <= beat_count;
        G9      <= bc57[ADDR_WIDTH+5:9];
        bad_len <= (bc_r == 0) || (bc57[ADDR_WIDTH+5:9] > MAX_G) || (bc57[ADDR_WIDTH+5:9] * 9 != bc_r);
        ld_q    <= aresetn ? {ld_q[0] & loaded, loaded} : 2'b00;
    end
    wire load_ready = loaded && ld_q[1] && ld_q[0];
    reg [4:0]  g;
    reg [1:0]  p;
    reg [6:0]  kk;
    reg        saw_tlast;    // TLAST was on the last row of the granule just run

    // ------------------------------------------------------------------
    // LOADA: read words 8g .. 8g+7 into A_REG, then word 8G+g, the
    // activation scale s_a[g].
    //   issue counts requests, got counts arrivals (2 clocks later).
    //   We leave on the last ARRIVAL, so any read latency works.
    // ------------------------------------------------------------------
    localparam [3:0] LAST_WORD = 4'd8;                     // 9 words per group
    reg [3:0]     issue, got;
    reg           issued_all;
    reg [8*W-1:0] A_REG;     // the 128 codes of group g, code kk in A_REG[8*kk +: 8]
    reg [31:0]    s_a;       // activation scale of group g

    assign rd_en   = (current_state == LOADA) && !issued_all;
    assign rd_addr = issue[3] ? ({G, 3'b000} + g)                      // 8G + g: s_a[g]
                              : {{(ADDR_WIDTH-8){1'b0}}, g, issue[2:0]};  // 8g + issue

    // ------------------------------------------------------------------
    // Weight lanes. "Pop" = raise tready on lane p; the beat is ours on
    // the clock edge where tvalid && tready. Other lanes wait (their FIFOs
    // fill). tready never looks at tvalid.
    // ------------------------------------------------------------------
    wire want_data = (current_state == SCALE) || (current_state == RUN);

    assign s_w0_tready = want_data && (p == 2'd0);
    assign s_w1_tready = want_data && (p == 2'd1);
    assign s_w2_tready = want_data && (p == 2'd2);
    assign s_w3_tready = want_data && (p == 2'd3);

    wire [W-1:0] lane_data  = (p == 2'd0) ? s_w0_tdata  : (p == 2'd1) ? s_w1_tdata  :
                              (p == 2'd2) ? s_w2_tdata  :               s_w3_tdata;
    wire         lane_valid = (p == 2'd0) ? s_w0_tvalid : (p == 2'd1) ? s_w1_tvalid :
                              (p == 2'd2) ? s_w2_tvalid :               s_w3_tvalid;
    wire         lane_last  = (p == 2'd0) ? s_w0_tlast  : (p == 2'd1) ? s_w1_tlast  :
                              (p == 2'd2) ? s_w2_tlast  :               s_w3_tlast;

    wire pop = want_data && lane_valid;     // the handshake on lane p this clock

    reg [31:0] s_w;          // weight scale of this granule

    // ------------------------------------------------------------------
    // Tile: one k step per popped row. If the lane stalls, t_valid is 0
    // and nothing moves (the tile must carry valid along with the data).
    // ------------------------------------------------------------------
    assign t_valid = (current_state == RUN) && pop;
    // t_clear: one-clock pulse that zeroes the tile's sums. It comes with the
    // granule's scale beat (SCALE), i.e. before its first step and after
    // HAND has copied the previous sums, so the tile is always idle then.
    assign t_clear = (current_state == SCALE) && pop;
    assign t_b     = lane_data;                              // row kk: W[n0+c][k] in byte c
    assign t_a     = {{(W-8){1'b0}}, A_REG[8*kk +: 8]};      // decode: only row 0 = x[k]

    // ------------------------------------------------------------------
    // Granule descriptor: valid in HAND. The output stage copies t_c when it
    // accepts, so the block is free for the next granule straight away. It
    // sends the results itself, TLAST on the call's last beat.
    // ------------------------------------------------------------------
    assign gr_valid     = (current_state == HAND);
    assign gr_sa        = s_a;
    assign gr_sw        = s_w;
    assign gr_bank      = p;
    assign gr_first     = (g == 5'd0);
    assign gr_last_g    = (g == G - 1'b1);
    assign gr_last_call = (p == 2'd3) && gr_last_g && saw_tlast;

    // ------------------------------------------------------------------
    // The state machine: everything registered lives here.
    // ------------------------------------------------------------------
    always @(posedge aclk) begin
        if (!aresetn) begin
            current_state <= IDLE;
            rel        <= 1'b0;
            err        <= 1'b0;
            G          <= 5'd0;
            g          <= 5'd0;
            p          <= 2'd0;
            kk         <= 7'd0;
            issue      <= 4'd0;
            got        <= 4'd0;
            s_a        <= 32'd0;
            issued_all <= 1'b0;
            saw_tlast  <= 1'b0;
            s_w        <= 32'd0;
        end else begin
            rel <= 1'b0;                     // default low: REL makes a 1-clock pulse

            case (current_state)
            // Wait for a load. !rel: in the clock after REL the buffer still
            // shows loaded = 1 (it clears on rel), so don't restart on it.
            IDLE: if (load_ready && !rel) begin
                G <= G9[4:0];
                g <= 5'd0;
                p <= 2'd0;
                if (bad_len) begin           // not 9G words with 1 <= G <= 24
                    err <= 1'b1;
                    current_state <= REL;
                end else
                    current_state <= LOADA;
            end

            // Requests and arrivals overlap: 10 clocks for 8 words.
            LOADA: begin
                if (rd_en) begin
                    issue <= issue + 1'b1;
                    if (issue == LAST_WORD) issued_all <= 1'b1;
                end
                if (rd_valid) begin
                    if (got[3]) s_a <= rd_data[31:0];         // word 8: s_a[g]
                    else        A_REG[got[2:0]*W +: W] <= rd_data;  // codes 16*got .. 16*got+15
                    got <= got + 1'b1;
                    if (got == LAST_WORD) begin      // the last word just landed
                        issue         <= 4'd0;       // ready for the next group
                        got           <= 4'd0;
                        issued_all    <= 1'b0;
                        p             <= 2'd0;
                        current_state <= SCALE;
                    end
                end
            end

            // The first beat of every granule is the scale beat.
            SCALE: if (pop) begin
                s_w <= lane_data[31:0];
                if (lane_last) err <= 1'b1;          // TLAST can't be on a scale beat
                kk  <= 7'd0;
                current_state <= RUN;
            end

            // 128 rows, one per popped beat (stalls just pause).
            RUN: if (pop) begin
                kk <= kk + 1'b1;
                if (kk == 7'd127) begin
                    saw_tlast     <= lane_last;
                    current_state <= WAIT;
                end else if (lane_last) begin
                    err <= 1'b1;                     // TLAST in the middle of a granule
                end
            end

            // The last step was taken on edge T, which also entered WAIT, so
            // from the clock after T the block shows t_done = 0 until that step
            // is in t_c. The output stage copies t_c on the edge after HAND
            // starts at the earliest, when it's final.
            WAIT: if (t_done) current_state <= HAND;

            // Wait until the output stage takes the granule (it copies t_c).
            HAND: if (gr_ready) current_state <= NEXT;

            // The loop bookkeeping:
            //   next lane -> SCALE (same group, A_REG reused)
            //   next group -> LOADA
            //   lane 3 saw TLAST at the last group -> done
            //   otherwise -> next quad, starting again at group 0
            NEXT: begin
                if (p != 2'd3) begin
                    p <= p + 1'b1;
                    current_state <= SCALE;
                end else if (g != G - 1'b1) begin
                    if (saw_tlast) err <= 1'b1;      // lane ended before the last group
                    g <= g + 1'b1;
                    current_state <= LOADA;
                end else if (saw_tlast) begin
                    g <= 5'd0;
                    current_state <= REL;
                end else begin
                    g <= 5'd0;                       // next quad
                    current_state <= LOADA;
                end
            end

            // Release the buffer; it takes the next load from here.
            REL: begin
                rel <= 1'b1;
                current_state <= IDLE;
            end

            default: current_state <= IDLE;
            endcase
        end
    end
endmodule
