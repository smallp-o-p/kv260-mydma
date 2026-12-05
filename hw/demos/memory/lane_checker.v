// lane_checker.v - the PL end of the memory demo: a plain loopback.
//
// It sits where the matmul array normally goes, with the same ports:
//   s_w0..s_w3 : weight lanes. Always ready; the data is thrown away, so the
//                DMAs run as fast as the memory lets them.
//   s_act      : activation stream. Sent straight back out on m_res.
//   m_res      : to the activation DMA's S2MM, so whatever app/memtest sends
//                on the activation lane comes back into its rx buffer.
//
// No registers: every output is a wire from an input.
//
// In Vivado: Add Sources > this file, then right-click the block design >
// Add Module > lane_checker. Connect FIFO i -> s_w<i>, axi_dma_4 MM2S -> s_act,
// m_res -> axi_dma_4 S2MM, aclk = pl_clk0, aresetn = peripheral_aresetn.
`timescale 1ns / 1ps

module lane_checker (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_w0:s_w1:s_w2:s_w3:s_act:m_res, ASSOCIATED_RESET aresetn" *)
    input  wire         aclk,       // unused: only tells Vivado which clock the streams use
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire         aresetn,    // unused, as above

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
    // Weight lanes: take every beat as soon as it arrives.
    assign s_w0_tready = 1'b1;
    assign s_w1_tready = 1'b1;
    assign s_w2_tready = 1'b1;
    assign s_w3_tready = 1'b1;

    // Activation lane: straight back out.
    assign m_res_tdata  = s_act_tdata;
    assign m_res_tkeep  = s_act_tkeep;
    assign m_res_tlast  = s_act_tlast;
    assign m_res_tvalid = s_act_tvalid;
    assign s_act_tready = m_res_tready;
endmodule
