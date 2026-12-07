`timescale 1ns/1ps
`default_nettype none

module systolic_top #(
    parameter N = 16,               // Number of rows and columns in the systolic array
    parameter DATA_WIDTH = 8,       // Bit width of each input operand (INT8)
    parameter ACC_WIDTH = 32,       // Bit width of each PE accumulator (INT32)
    parameter RESULT_WIDTH = 32,    // Bit width of each output result
    parameter BUS_WIDTH = 128,      // Output communication bus width (16 bytes)

    parameter RESULTS_PER_BEAT = BUS_WIDTH / RESULT_WIDTH,  // Results per transfer (4)
    parameter GROUPS_PER_ROW = N / RESULTS_PER_BEAT,        // Transfers per row (4)
    parameter OUT_BEATS = N * GROUPS_PER_ROW,               // Transfers per matrix (64)
    parameter OUT_W = (OUT_BEATS > 1) ? $clog2(OUT_BEATS) : 1 // Segment selector width (6 bits)
)(
    // Global control signals
    input wire clk,                 // Global system clock
    input wire rst,                 // Active-high synchronous reset

    // Operation control
    input wire start,               // Initiates a new matrix multiplication
    output wire ready,              // Accelerator is ready for a new operation

    // Input communication control
    input wire in_valid,            // External master provides valid operands
    input wire in_last,             // Indicates the final valid computation cycle
    output wire in_ready,           // Accelerator is ready to receive operands

    // Input operand buses
    input wire [N*DATA_WIDTH-1:0] a_input, // A operands entering the left side of the array
    input wire [N*DATA_WIDTH-1:0] b_input, // B operands entering the top of the array

    // Output communication control
    input wire out_ready,                    // Master is ready to receive results
    input wire [OUT_W-1:0] segment_select,    // Selects the output segment asynchronously

    // Output status and data
    output wire out_valid,                   // Indicates that output results are valid
    output wire transfer_done,               // One-cycle pulse indicating transfer completion
    output wire [BUS_WIDTH-1:0] out_data      // Selected segment containing accumulator results
);

    wire clear;
    wire enable;
    wire [OUT_W-1:0] transfer_index;

    systolic_controller #(
        .N(N),
        .OUT_W(OUT_W)
    ) controller (
        .clk(clk),
        .rst(rst),
        .start(start),

        .in_valid(in_valid),
        .in_last(in_last),

        .out_ready(out_ready),
        .segment_select(segment_select),

        .ready(ready),
        .in_ready(in_ready),
        .out_valid(out_valid),
        .transfer_done(transfer_done),

        .clear(clear),
        .enable(enable),
        .transfer_index(transfer_index)
    );

    systolic_datapath #(
        .N(N),
        .DATA_WIDTH(DATA_WIDTH),
        .ACC_WIDTH(ACC_WIDTH),
        .RESULT_WIDTH(RESULT_WIDTH),
        .BUS_WIDTH(BUS_WIDTH),
        .OUT_W(OUT_W)
    ) datapath (
        .clk(clk),
        .rst(rst),

        .clear(clear),
        .enable(enable),

        .a_input(a_input),
        .b_input(b_input),

        .transfer_index(transfer_index),
        .out_data(out_data)
    );

endmodule

`default_nettype wire