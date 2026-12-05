`timescale 1ns/1ps
`default_nettype none
module processing_element #(
    parameter N = 16,
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH = 32
)(
    input wire clk, rst, clear, enable,
    input wire signed [DATA_WIDTH-1:0] a_in, b_in,
    output reg signed [DATA_WIDTH-1:0] a_out, b_out,
    output reg signed [ACC_WIDTH-1:0] result
);
    wire signed [2*DATA_WIDTH-1:0] product = 
                            ($signed(a_in) * $signed(b_in)); // for negative weights
    always @(posedge clk) begin
        if (rst || clear) begin
            a_out <= 0; b_out <= 0; result <= 0;
        end else if (enable) begin
            a_out <= a_in;
            b_out <= b_in;
            result <= result + product;
        end
    end
endmodule
`default_nettype wire
