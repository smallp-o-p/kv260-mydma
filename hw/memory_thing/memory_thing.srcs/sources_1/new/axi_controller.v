`timescale 1ns / 1ps
// axi_controller.v - matmul controller for a 1 x 64 tile row, level 2 on
// chip: the board returns y = W x as fp32 (level2.v), bit-exact with fp8_golden.
//
//   activation_buffer --rd_*--> [ controller ] --t_*--> 1 x 64 tile row
//   weight lanes s_w0..3 -----> [            ] <--t_c-- (64 row-0 sums)
//                               [            ] --m_res--> axi_dma_4 S2MM
//
// All four weight lanes are popped on the SAME clock (lockstep): one step
// takes 16 weights from each lane, 64 in all, so the tile eats 64 B/clock
// = 16 GB/s at 250 MHz, more than DDR can deliver over the 4 HP ports.
// Lane p's 16 bytes are tile columns 16p .. 16p+15, i.e. outputs
// n = 64q + 16p + c. The stream layout is unchanged (fp8_golden
// pack_weight_streams): lane p already holds n-tile 4q + p, and all four
// lanes have the same granule sequence, so they line up beat for beat.
//
// Per LINEAR call:
//   * The buffer holds x as 8G words (16 codes per word, G = K/128), then
//     G more words: s_a[g] (fp32, bytes 0-3) at word 8G + g. So
//     beat_count = 9G, and G comes from it: there is no header.
//   * Weights arrive as granules: 1 scale beat + 128 rows (one k each).
//     Every lane: for quad, for g: one granule (see fp8_golden.py).
//   * For every (quad, g) the four lanes' scale beats are popped together,
//     then 128 steps, then the tile's 64 row-0 sums and the four s_w go to
//     level 2, which sends the fp32 results (4 per beat, ascending n).
//   * The call ends after the granule whose last row carries TLAST (on all
//     four lanes at once; lanes that disagree raise err).
//   * The tile has no start/end markers: t_clear zeroes its sums before a
//     granule's 128 steps, and after the last step the controller waits
//     for the tile's t_done (no step in flight), then reads t_c.
//   * While a granule runs, the next group's activations are prefetched
//     from the buffer, so a new group costs no extra clocks.
//   * Per (quad, g): 1 scale clock + 128 steps + ~9 clocks (drain, hand
//     over, next) = ~138 clocks for 128 rows, ~93% of 16 GB/s = ~14.8 GB/s
//     if the lanes never stall.
//
// See the "Matmul controller sketch" doc for the full design.

module axi_controller #(
    parameter AXI_STREAM_DATA_BITS = 128,
    parameter ADDR_WIDTH = 12
)(
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_w0:s_w1:s_w2:s_w3:m_res, ASSOCIATED_RESET aresetn" *)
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

    // ---- tile (plain wires, no AXI) ----
    output wire                            t_valid, t_clear,
    output wire [127:0]                    t_a,      // row i's code in byte i (decode: byte 0 only)
    output wire [64*8-1:0]                 t_b,      // 64 x 8-bit, column c in byte c (lane c/16)
    input  wire [64*44-1:0]                t_c,      // row 0's 64 sums (decode only)
    input  wire                            t_done,   // no step in flight: t_c is final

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
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w3 TREADY" *) output wire                              s_w3_tready,

    // ---- results to axi_dma_4 S2MM ----
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TDATA" *)  output wire [AXI_STREAM_DATA_BITS-1:0]   m_res_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TKEEP" *)  output wire [AXI_STREAM_DATA_BITS/8-1:0] m_res_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TLAST" *)  output wire                              m_res_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TVALID" *) output wire                              m_res_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TREADY" *) input  wire                              m_res_tready
);
    localparam W = AXI_STREAM_DATA_BITS;

    // ------------------------------------------------------------------
    // States. Each one does one job and says where to go next.
    // ------------------------------------------------------------------
    localparam [2:0] IDLE  = 3'd0,   // wait for the buffer to be loaded
                     LOADA = 3'd1,   // wait for group 0's activations (first group of a call)
                     SCALE = 3'd2,   // pop the four lanes' scale beats
                     RUN   = 3'd3,   // 128 steps: pop a row on every lane, feed the tile
                     WAIT  = 3'd4,   // wait for the tile's t_done
                     HAND  = 3'd5,   // hand the 64 sums to level 2
                     NEXT  = 3'd6,   // loop bookkeeping: next group / quad / done
                     REL   = 3'd7;   // hand the buffer back
    reg [2:0] current_state;

    // ------------------------------------------------------------------
    // Loop counters (a hardware loop = a register + a state)
    //   for quad (until TLAST):  64 outputs, 16 per lane
    //     for g in 0..G-1:       group (128 k each)
    //       for kk in 0..127:    one row/step per popped beat (all 4 lanes)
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
    reg [6:0]  kk;
    reg        saw_tlast;    // TLAST was on the last row of the granule just run
    wire [4:0] g_next = (g == G - 1'b1) ? 5'd0 : g + 1'b1;       // group after g (wraps to the next quad)

    // ------------------------------------------------------------------
    // Activation fetch: reads group fg's words 8fg .. 8fg+7 into A_NXT,
    // then word 8G+fg, the activation scale, into sa_nxt. It runs in the
    // background: started for group 0 when a load arrives, and for the
    // next group whenever the controller moves on to a new group, so it
    // overlaps the 128 steps (it takes ~11 clocks).
    //   f_issue counts requests, f_got counts arrivals (2 clocks later,
    //   any read latency works). f_done: A_NXT/sa_nxt are complete.
    // ------------------------------------------------------------------
    localparam [3:0] LAST_WORD = 4'd8;                     // 9 words per group
    reg           f_busy, f_done;
    reg [3:0]     f_issue, f_got;
    reg [4:0]     f_g;
    reg [8*W-1:0] A_NXT;     // the 128 codes of group f_g, code kk in A_NXT[8*kk +: 8]
    reg [31:0]    sa_nxt;
    reg [8*W-1:0] A_REG;     // the 128 codes of group g (copied from A_NXT)
    reg [31:0]    s_a;       // activation scale of group g

    assign rd_en   = f_busy && (f_issue <= LAST_WORD);
    assign rd_addr = f_issue[3] ? ({G, 3'b000} + f_g)                      // 8G + f_g: s_a[f_g]
                                : {{(ADDR_WIDTH-8){1'b0}}, f_g, f_issue[2:0]};  // 8f_g + issue

    // ------------------------------------------------------------------
    // Weight lanes, in lockstep. "Pop" = all four lanes have a beat; then
    // tready goes up on all four and the four beats are ours on that clock
    // edge. (tready waits for tvalid, which AXI-Stream allows; tvalid never
    // waits for tready.) A slow lane just pauses the others: every lane
    // carries the same number of bytes, so a call always ends with the
    // slowest lane anyway, and the FIFOs keep the DMAs busy meanwhile.
    // ------------------------------------------------------------------
    wire want_data = (current_state == SCALE) || (current_state == RUN);
    wire all_valid = s_w0_tvalid && s_w1_tvalid && s_w2_tvalid && s_w3_tvalid;
    wire pop       = want_data && all_valid;     // the handshake on all lanes this clock

    assign s_w0_tready = pop;
    assign s_w1_tready = pop;
    assign s_w2_tready = pop;
    assign s_w3_tready = pop;

    wire [3:0] lasts    = {s_w3_tlast, s_w2_tlast, s_w1_tlast, s_w0_tlast};
    wire       any_last = |lasts;
    wire       all_last = &lasts;

    reg [127:0] s_w;         // the four weight scales: lane p's in [32p +: 32]

    // ------------------------------------------------------------------
    // Tile: one k step per pop. If a lane stalls, t_valid is 0 and nothing
    // moves (the tile carries valid along with the data).
    // ------------------------------------------------------------------
    assign t_valid = (current_state == RUN) && pop;
    // t_clear: one-clock pulse that zeroes the tile's sums. It comes with the
    // scale beats (SCALE), i.e. before the first step and after HAND has
    // copied the previous sums, so the tile is always idle then.
    assign t_clear = (current_state == SCALE) && pop;
    assign t_b     = {s_w3_tdata, s_w2_tdata, s_w1_tdata, s_w0_tdata};   // byte 16p + c = W[64q + 16p + c][k]
    assign t_a     = {{(W-8){1'b0}}, A_REG[8*kk +: 8]};                // decode: only row 0 = x[k]

    // ------------------------------------------------------------------
    // Level 2 copies the 64 sums when it accepts them (HAND), so the tile
    // is free for the next granule straight away. It sends the fp32
    // results itself, TLAST on the call's last beat.
    // ------------------------------------------------------------------
    wire last_granule = (g == G - 1'b1) && saw_tlast;
    wire l2_ready;
    assign m_res_tkeep = {(W/8){1'b1}};

    level2 l2 (
        .aclk(aclk), .aresetn(aresetn),
        .in_valid(current_state == HAND), .in_ready(l2_ready),
        .in_sums(t_c), .in_sa(s_a), .in_sw(s_w),
        .in_first_g(g == 5'd0), .in_last_g(g == G - 1'b1), .in_last_call(last_granule),
        .m_tdata(m_res_tdata), .m_tvalid(m_res_tvalid), .m_tlast(m_res_tlast),
        .m_tready(m_res_tready));

    // ------------------------------------------------------------------
    // The state machine and the fetch: everything registered lives here.
    // ------------------------------------------------------------------
    always @(posedge aclk) begin
        if (!aresetn) begin
            current_state <= IDLE;
            rel        <= 1'b0;
            err        <= 1'b0;
            G          <= 5'd0;
            g          <= 5'd0;
            kk         <= 7'd0;
            f_busy     <= 1'b0;
            f_done     <= 1'b0;
            f_issue    <= 4'd0;
            f_got      <= 4'd0;
            f_g        <= 5'd0;
            s_a        <= 32'd0;
            sa_nxt     <= 32'd0;
            saw_tlast  <= 1'b0;
            s_w        <= 128'd0;
        end else begin
            rel <= 1'b0;                     // default low: REL makes a 1-clock pulse

            // ---- the fetch (the state machine below starts it) ----
            if (rd_en) f_issue <= f_issue + 1'b1;
            if (rd_valid && f_busy) begin
                if (f_got[3]) sa_nxt <= rd_data[31:0];             // word 8: s_a[f_g]
                else          A_NXT[f_got[2:0]*W +: W] <= rd_data; // codes 16*got .. 16*got+15
                f_got <= f_got + 1'b1;
                if (f_got == LAST_WORD) begin                      // the last word just landed
                    f_busy <= 1'b0;
                    f_done <= 1'b1;
                end
            end

            case (current_state)
            // Wait for a load. !rel: in the clock after REL the buffer still
            // shows loaded = 1 (it clears on rel), so don't restart on it.
            IDLE: if (load_ready && !rel) begin
                G <= G9[4:0];
                g <= 5'd0;
                if (bad_len) begin           // not 9G words with 1 <= G <= 24
                    err <= 1'b1;
                    current_state <= REL;
                end else begin
                    f_busy <= 1'b1; f_done <= 1'b0; f_issue <= 4'd0; f_got <= 4'd0; f_g <= 5'd0;
                    current_state <= LOADA;
                end
            end

            // Group 0's words: ~11 clocks, once per call. Then start fetching group 1.
            LOADA: if (f_done) begin
                A_REG <= A_NXT;
                s_a   <= sa_nxt;
                f_busy <= 1'b1; f_done <= 1'b0; f_issue <= 4'd0; f_got <= 4'd0; f_g <= g_next;
                current_state <= SCALE;
            end

            // The first beat of every granule is the scale beat (all four lanes).
            SCALE: if (pop) begin
                s_w <= {s_w3_tdata[31:0], s_w2_tdata[31:0], s_w1_tdata[31:0], s_w0_tdata[31:0]};
                if (any_last) err <= 1'b1;           // TLAST can't be on a scale beat
                kk  <= 7'd0;
                current_state <= RUN;
            end

            // 128 rows, one per pop (stalls just pause).
            RUN: if (pop) begin
                kk <= kk + 1'b1;
                if (kk == 7'd127) begin
                    saw_tlast     <= all_last;
                    if (any_last && !all_last) err <= 1'b1;   // lanes of different lengths
                    current_state <= WAIT;
                end else if (any_last) begin
                    err <= 1'b1;                     // TLAST in the middle of a granule
                end
            end

            // The last step was taken on edge T, which also entered WAIT, so
            // from the clock after T the tile shows t_done = 0 until that step
            // is in t_c. Level 2 copies t_c on the edge after HAND, when it's final.
            WAIT: if (t_done) current_state <= HAND;

            // Wait until level 2 takes the granule (it copies the sums).
            HAND: if (l2_ready) current_state <= NEXT;

            // The loop bookkeeping:
            //   TLAST at the last group -> done (once the background fetch is idle)
            //   otherwise -> next group (g + 1, or group 0 of the next quad):
            //   swap in the prefetched activations and fetch the one after.
            NEXT: begin
                if (last_granule) begin
                    if (!f_busy) begin
                        g      <= 5'd0;
                        f_done <= 1'b0;
                        current_state <= REL;
                    end
                end else if (f_done) begin
                    if (saw_tlast) err <= 1'b1;      // lane ended before the last group
                    A_REG <= A_NXT;
                    s_a   <= sa_nxt;
                    g     <= g_next;
                    f_busy <= 1'b1; f_done <= 1'b0; f_issue <= 4'd0; f_got <= 4'd0;
                    f_g   <= (g_next == G - 1'b1) ? 5'd0 : g_next + 1'b1;
                    current_state <= SCALE;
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
