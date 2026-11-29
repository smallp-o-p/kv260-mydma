`timescale 1ns / 1ps
// raw_sums_out.v - output stage for compute blocks whose results need no
// fp32 decode: it streams every granule's 16 raw 44-bit sums to S2MM as they
// are. Same ports as dequant_accumulator.v, so the two are interchangeable
// behind axi_controller.
//
//   compute block --t_c (16 x 44-bit sums)----> [ raw_sums_out ] --m_res--> axi_dma_4 S2MM
//   axi_controller --granule descriptor-------> [              ]
//                  <--gr_ready-------------------
//
// Per accepted granule: 8 beats. Beat b holds column 2b in bits [63:0] and
// column 2b+1 in bits [127:64], each sign-extended to 64 bits, so software
// reads them as little-endian int64. Granules come out in the controller's
// order (for quad, for group, for lane), 128 bytes each, and nothing is added
// across groups: that is left to whatever reads them. TLAST is on the last
// beat of the call's last granule (gr_last_call).
//
// t_c is copied on the accept edge (gr_valid && gr_ready); the compute block
// holds it until the next t_clear, which only comes after the accept. The
// scale and group fields of the descriptor are not used here.

module raw_sums_out (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF m_res, ASSOCIATED_RESET aresetn" *)
    input  wire           aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire           aresetn,

    // ---- from the compute block ----
    input  wire [16*44-1:0] t_c,          // column c in [44c +: 44]

    // ---- granule descriptor from axi_controller (valid/ready) ----
    input  wire           gr_valid,
    output wire           gr_ready,
    input  wire [31:0]    gr_sa,          // unused
    input  wire [31:0]    gr_sw,          // unused
    input  wire [1:0]     gr_bank,        // unused
    input  wire           gr_first,       // unused
    input  wire           gr_last_g,      // unused
    input  wire           gr_last_call,   // TLAST on this granule's last beat

    // ---- raw sums to axi_dma_4 S2MM ----
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TDATA" *)  output wire [127:0] m_res_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TKEEP" *)  output wire [15:0]  m_res_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TLAST" *)  output wire         m_res_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TVALID" *) output wire         m_res_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_res TREADY" *) input  wire         m_res_tready
);
    reg [16*44-1:0] sums;      // the granule being sent; the next pair of columns is always in [87:0]
    reg [2:0]       b;         // beat 0..7 of the granule
    reg             busy, last_call;

    assign gr_ready     = !busy;
    assign m_res_tvalid = busy;
    assign m_res_tkeep  = 16'hFFFF;
    assign m_res_tlast  = last_call && (b == 3'd7);
    assign m_res_tdata  = {{20{sums[87]}}, sums[87:44], {20{sums[43]}}, sums[43:0]};

    always @(posedge aclk) begin
        if (!aresetn) begin
            busy <= 1'b0; b <= 3'd0; last_call <= 1'b0;
        end else if (!busy) begin
            if (gr_valid) begin
                sums <= t_c; last_call <= gr_last_call; b <= 3'd0; busy <= 1'b1;
            end
        end else if (m_res_tready) begin
            sums <= sums >> 88;                    // next two columns
            b    <= b + 1'b1;
            if (b == 3'd7) busy <= 1'b0;
        end
    end
endmodule
