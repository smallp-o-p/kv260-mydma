// lane_checker.v - the PL end of the memory demo: a loopback plus a
// checksum of every weight lane.
//
// It sits where the matmul array normally goes, with the same ports:
//   s_w0..s_w3 : weight lanes. Every beat is folded into that lane's checksum
//                and dropped.
//   s_act      : activation stream. Sent straight back out on m_res, byte for
//                byte. Bits [3:0] of its first beat say which weight lanes
//                this call uses (bit i = w<i>); the data is still looped
//                unchanged.
//   m_res      : to the activation DMA's S2MM.
//
// One MYDMA_STREAM_CMD is one call. m_res carries the activation data
// (without TLAST), then, once the activation packet and every weight lane in
// the mask have seen TLAST, two more beats, the second with TLAST:
//   beat A = {sum1, sum0}   (low 64 bits = w0)
//   beat B = {sum3, sum2}
// so the result in the rx buffer is the activation data followed by 32 bytes:
// four little-endian 64-bit checksums, w0 first, 0 for an unused lane.
//
// Checksum of a lane: for each 128-bit beat, sum = rotl(sum, 1) ^ hi ^ lo.
// The rotate makes it notice beats that arrive in the wrong order, which a
// plain XOR would not.
//
// A lane that has finished, and the activation lane once its TLAST has gone
// through, hold TREADY low until the checksums are out, so the next call's
// data can't mix in.
//
// In Vivado: Add Sources > this file, then right-click the block design >
// Add Module > lane_checker. Connect FIFO i -> s_w<i>, axi_dma_4 MM2S -> s_act,
// m_res -> axi_dma_4 S2MM, aclk = pl_clk0, aresetn = peripheral_aresetn.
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
    // ---- the weight lanes as arrays -------------------------------------
    wire [127:0] w_data [0:3];
    assign w_data[0] = s_w0_tdata;  assign w_data[1] = s_w1_tdata;
    assign w_data[2] = s_w2_tdata;  assign w_data[3] = s_w3_tdata;
    wire [3:0] w_valid = {s_w3_tvalid, s_w2_tvalid, s_w1_tvalid, s_w0_tvalid};
    wire [3:0] w_last  = {s_w3_tlast,  s_w2_tlast,  s_w1_tlast,  s_w0_tlast};

    // ---- state ----------------------------------------------------------
    reg  [63:0] sum [0:3];   // checksum of each weight lane
    reg  [3:0]  w_done;      // TLAST seen on this weight lane
    reg         act_done;    // TLAST seen on the activation lane
    reg         act_first;   // next activation beat is the first of the call
    reg  [3:0]  mask;        // weight lanes in this call (first activation beat)
    reg         trailer;     // sending the two checksum beats
    reg         beat_b;      // ... and this is the second one

    wire all_done = act_done && ((w_done & mask) == mask);
    wire last_out = trailer && beat_b && m_res_tready;   // call finished

    // ---- weight lanes: always ready until their packet is done --------------
    wire [3:0] w_ready = ~w_done;
    wire [3:0] w_take  = w_valid & w_ready;
    assign {s_w3_tready, s_w2_tready, s_w1_tready, s_w0_tready} = w_ready;

    // ---- activation lane: straight through to m_res --------------------------
    wire act_pass = !act_done && !trailer;         // looping activation data now
    assign s_act_tready = act_pass && m_res_tready;
    wire act_take = s_act_tvalid && s_act_tready;

    assign m_res_tvalid = act_pass ? s_act_tvalid : trailer;
    assign m_res_tdata  = act_pass ? s_act_tdata
                        : beat_b   ? {sum[3], sum[2]} : {sum[1], sum[0]};
    assign m_res_tkeep  = act_pass ? s_act_tkeep : 16'hFFFF;
    assign m_res_tlast  = trailer && beat_b;       // never on the activation data

    integer i;
    always @(posedge aclk) begin
        if (!aresetn || last_out) begin
            for (i = 0; i < 4; i = i + 1)
                sum[i] <= 64'd0;
            w_done    <= 4'd0;
            act_done  <= 1'b0;
            act_first <= 1'b1;
            mask      <= 4'd0;
            trailer   <= 1'b0;
            beat_b    <= 1'b0;
        end else begin
            for (i = 0; i < 4; i = i + 1)
                if (w_take[i]) begin
                    sum[i] <= {sum[i][62:0], sum[i][63]} ^ w_data[i][127:64] ^ w_data[i][63:0];
                    if (w_last[i])
                        w_done[i] <= 1'b1;
                end
            if (act_take) begin
                act_first <= 1'b0;
                if (act_first)
                    mask <= s_act_tdata[3:0];
                if (s_act_tlast)
                    act_done <= 1'b1;
            end
            if (!trailer && all_done)
                trailer <= 1'b1;
            else if (trailer && m_res_tready)
                beat_b <= 1'b1;              // beat A went out
        end
    end
endmodule
