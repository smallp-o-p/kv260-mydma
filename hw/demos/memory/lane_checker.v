// lane_checker.v - the PL end of the memory-system demo.
//
// It sits where the matmul array normally goes: four weight streams
// (s_w0..s_w3, one per HP port) and the activation stream (s_act) come in,
// and one result packet goes back out through the activation DMA's S2MM
// (m_res). It does no maths. It only proves that every byte arrived and
// measures how fast it arrived, so software can check the whole memory path
// (driver -> DMA -> HP port -> FIFO -> PL) and its bandwidth.
//
// One MYDMA_STREAM_CMD call = one "call" here:
//
//   s_act  : the activation packet. Its first beat is also the header:
//            bits [3:0] = which weight lanes this call uses (bit i = w<i>).
//   s_w<i> : one packet (ended by TLAST) on every lane in that mask.
//
// For every packet the checker keeps three numbers:
//   xor    - every 128-bit beat folded to 64 bits (hi ^ lo) and XORed together
//   beats  - how many beats arrived
//   cycles - clock cycles from the first beat of the call (on any lane) to
//            this packet's last beat, inclusive
// A lane that has seen its TLAST holds TREADY low until the result is out.
//
// When the activation packet and every masked weight packet have finished,
// it sends ONE result packet of 6 beats (96 bytes), TLAST on the last one.
// Each beat is 16 bytes = four little-endian 32-bit words:
//
//   beat 0 (header): w0 = call number (0, 1, 2, ... since reset)
//                    w1 = total cycles (first beat -> last packet done)
//                    w2 = 0
//                    w3 = 0xC0FFEE00 | mask
//   beat 1..4 (w0..w3), beat 5 (act):
//                    w0,w1 = xor (low word first)
//                    w2    = beats
//                    w3    = cycles (0 for a lane that was not used)
//
// Software computes the same xor and beat count over its own buffers and
// compares; bandwidth is bytes / (cycles / f_clk).
//
// In Vivado: Add Sources > this file, then right-click the block design >
// Add Module > lane_checker. The X_INTERFACE attributes turn the ports into
// AXI-Stream interfaces s_w0..s_w3, s_act and m_res on aclk.
`timescale 1ns / 1ps

module lane_checker (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_w0:s_w1:s_w2:s_w3:s_act:m_res, ASSOCIATED_RESET aresetn" *)
    input  wire         aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire         aresetn,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w0 TDATA" *)  input  wire [127:0] s_w0_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w0 TKEEP" *)  input  wire [15:0]  s_w0_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w0 TLAST" *)  input  wire         s_w0_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w0 TVALID" *) input  wire         s_w0_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w0 TREADY" *) output wire         s_w0_tready,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w1 TDATA" *)  input  wire [127:0] s_w1_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w1 TKEEP" *)  input  wire [15:0]  s_w1_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w1 TLAST" *)  input  wire         s_w1_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w1 TVALID" *) input  wire         s_w1_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w1 TREADY" *) output wire         s_w1_tready,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w2 TDATA" *)  input  wire [127:0] s_w2_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w2 TKEEP" *)  input  wire [15:0]  s_w2_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w2 TLAST" *)  input  wire         s_w2_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w2 TVALID" *) input  wire         s_w2_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w2 TREADY" *) output wire         s_w2_tready,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w3 TDATA" *)  input  wire [127:0] s_w3_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w3 TKEEP" *)  input  wire [15:0]  s_w3_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w3 TLAST" *)  input  wire         s_w3_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w3 TVALID" *) input  wire         s_w3_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_w3 TREADY" *) output wire         s_w3_tready,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_act TDATA" *)  input  wire [127:0] s_act_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_act TKEEP" *)  input  wire [15:0]  s_act_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_act TLAST" *)  input  wire         s_act_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_act TVALID" *) input  wire         s_act_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_act TREADY" *) output wire         s_act_tready,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TDATA" *)  output wire [127:0] m_res_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TKEEP" *)  output wire [15:0]  m_res_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TLAST" *)  output wire         m_res_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TVALID" *) output wire         m_res_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TREADY" *) input  wire         m_res_tready
);
    // Lanes 0..3 are the weight streams, lane 4 is the activation stream.
    localparam N   = 5;
    localparam ACT = 4;

    // ---- gather the five inputs into arrays ------------------------------
    wire [127:0] in_data [0:N-1];
    assign in_data[0] = s_w0_tdata;  assign in_data[1] = s_w1_tdata;
    assign in_data[2] = s_w2_tdata;  assign in_data[3] = s_w3_tdata;
    assign in_data[4] = s_act_tdata;
    wire [N-1:0] in_valid = {s_act_tvalid, s_w3_tvalid, s_w2_tvalid, s_w1_tvalid, s_w0_tvalid};
    wire [N-1:0] in_last  = {s_act_tlast,  s_w3_tlast,  s_w2_tlast,  s_w1_tlast,  s_w0_tlast};

    // ---- state ----------------------------------------------------------
    reg  [63:0] x_acc  [0:N-1];   // running XOR of the packet
    reg  [31:0] n_acc  [0:N-1];   // beats so far
    reg  [31:0] cyc_at [0:N-1];   // cycle count when the packet's TLAST arrived
    reg  [N-1:0] done;            // TLAST seen on this lane in this call
    reg  [3:0]  mask;             // weight lanes in this call (from the header)
    reg         started;          // first beat of the call has arrived
    reg  [31:0] cyc;              // cycles of the call so far (1 on the first beat's cycle)
    reg  [31:0] call_no;          // calls finished since reset
    reg         sending;          // result packet going out
    reg  [2:0]  beat_idx;         // which result beat is on m_res (0..5)

    // A lane takes data until its packet is done; nobody takes data while
    // the result is going out.
    wire [N-1:0] in_ready = ~done & {N{~sending}};
    wire [N-1:0] take     = in_valid & in_ready;
    assign {s_act_tready, s_w3_tready, s_w2_tready, s_w1_tready, s_w0_tready} = in_ready;

    // The call is complete when the activation packet and every weight
    // packet named in its header are done.
    wire all_done = done[ACT] && ((done[3:0] & mask) == mask);

    // ---- per-lane counters ----------------------------------------------
    integer i;
    always @(posedge aclk) begin
        if (!aresetn || (sending && m_res_tready && beat_idx == 3'd5)) begin
            // reset, or the last result beat just left: start a new call
            for (i = 0; i < N; i = i + 1) begin
                x_acc[i]  <= 64'd0;
                n_acc[i]  <= 32'd0;
                cyc_at[i] <= 32'd0;
            end
            done    <= {N{1'b0}};
            mask    <= 4'd0;
            started <= 1'b0;
            cyc     <= 32'd0;
        end else begin
            if (|take)
                started <= 1'b1;
            // count from the first beat of the call until everything is done
            if ((started || |take) && !all_done)
                cyc <= cyc + 32'd1;
            for (i = 0; i < N; i = i + 1) begin
                if (take[i]) begin
                    x_acc[i] <= x_acc[i] ^ in_data[i][127:64] ^ in_data[i][63:0];
                    n_acc[i] <= n_acc[i] + 32'd1;
                    if (in_last[i]) begin
                        done[i]   <= 1'b1;
                        cyc_at[i] <= cyc + 32'd1;   // this cycle, counted
                    end
                end
            end
            // The first activation beat is the header: keep its lane mask.
            if (take[ACT] && n_acc[ACT] == 32'd0)
                mask <= s_act_tdata[3:0];
        end
    end

    // ---- result packet --------------------------------------------------
    always @(posedge aclk) begin
        if (!aresetn) begin
            sending  <= 1'b0;
            beat_idx <= 3'd0;
            call_no  <= 32'd0;
        end else if (!sending) begin
            if (all_done) begin
                sending  <= 1'b1;
                beat_idx <= 3'd0;
            end
        end else if (m_res_tready) begin
            if (beat_idx == 3'd5) begin
                sending <= 1'b0;
                call_no <= call_no + 32'd1;
            end else begin
                beat_idx <= beat_idx + 3'd1;
            end
        end
    end

    // beat 0 = header, beat 1..5 = lane 0..4
    wire [2:0] lane = beat_idx - 3'd1;
    assign m_res_tvalid = sending;
    assign m_res_tlast  = (beat_idx == 3'd5);
    assign m_res_tkeep  = 16'hFFFF;
    assign m_res_tdata  = (beat_idx == 3'd0)
        ? {24'hC0FFEE, 4'd0, mask, 32'd0, cyc, call_no}
        : {cyc_at[lane], n_acc[lane], x_acc[lane]};

endmodule
