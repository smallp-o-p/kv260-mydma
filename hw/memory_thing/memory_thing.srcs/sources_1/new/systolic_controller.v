`timescale 1ns/1ps
`default_nettype none

module systolic_controller #(
    parameter N = 16,
    parameter RESULT_WIDTH = 32,
    parameter BUS_WIDTH = 128,

    parameter OUT_BEATS = (N*N*RESULT_WIDTH)/BUS_WIDTH,
    parameter OUT_W = (OUT_BEATS > 1) ? $clog2(OUT_BEATS) : 1
)(
    input wire clk,
    input wire rst,
    input wire start,

    // External input control
    input wire in_valid,
    input wire in_last,

    // External output control
    input wire out_ready,
    input wire [OUT_W-1:0] segment_select,

    // Status signals
    output wire ready,
    output wire in_ready,
    output wire out_valid,
    output reg  transfer_done,

    // Datapath control
    output wire clear,
    output wire enable,
    output wire [OUT_W-1:0] transfer_index
);

    // 1. FSM states

    localparam IDLE       = 3'd0;
    localparam CLEAR      = 3'd1;
    localparam COMPUTE    = 3'd2;
    localparam WAIT_READY = 3'd3;
    localparam TRANSFER   = 3'd4;

    reg [2:0] state;

    // 2. Combinational control signals

    assign ready = !rst && (state == IDLE);

    assign clear = !rst && (state == CLEAR);

    assign in_ready = !rst && (state == COMPUTE);

    // Only advance the systolic array when
    // the external master provides valid data.
    assign enable = in_ready && in_valid;

    assign out_valid = !rst && (state == TRANSFER);

    // Asynchronous row selection
    assign transfer_index = segment_select;

    // 3. State machine

    always @(posedge clk) begin
        if (rst) begin
            state <= IDLE;
            transfer_done <= 1'b0;
        end else begin

            // Default: one-cycle completion pulse
            transfer_done <= 1'b0;

            case (state)

                IDLE: begin
                    if (start)
                        state <= CLEAR;
                end

                CLEAR: begin
                    state <= COMPUTE;
                end

                COMPUTE: begin
                    if (in_valid && in_last)
                        state <= WAIT_READY;
                end

                WAIT_READY: begin
                    if (out_ready)
                        state <= TRANSFER;
                end

                TRANSFER: begin
                    if (!out_ready) begin
                        transfer_done <= 1'b1;
                        state <= IDLE;
                    end
                end

                default: begin
                    state <= IDLE;
                end

            endcase
        end
    end

endmodule

`default_nettype wire