`timescale 1ns/1ps
`default_nettype none

module systolic_datapath #(
    parameter N = 16,
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH = 32,
    parameter RESULT_WIDTH = 32,
    parameter BUS_WIDTH = 128,

    parameter RESULTS_PER_BEAT = BUS_WIDTH / RESULT_WIDTH,
    parameter GROUPS_PER_ROW = N / RESULTS_PER_BEAT,
    parameter OUT_BEATS = N * GROUPS_PER_ROW,
    parameter OUT_W = (OUT_BEATS > 1) ? $clog2(OUT_BEATS) : 1
)(
    input wire clk,
    input wire rst,

    // Controller signals
    input wire clear,
    input wire enable,

    // External operands
    input wire [N*DATA_WIDTH-1:0] a_input,
    input wire [N*DATA_WIDTH-1:0] b_input,

    // Output segment selection
    input wire [OUT_W-1:0] transfer_index,

    // Selected result segment
    output wire [BUS_WIDTH-1:0] out_data
);

    // 1. Internal connections

    wire signed [DATA_WIDTH-1:0] a_link [0:N-1][0:N];
    wire signed [DATA_WIDTH-1:0] b_link [0:N][0:N-1];

    wire [N*N*ACC_WIDTH-1:0] c_output;

    // 2. Connect external inputs

    genvar k;

    generate
        for (k = 0; k < N; k = k + 1) begin : INPUTS

            assign a_link[k][0] =
                a_input[k*DATA_WIDTH +: DATA_WIDTH];

            assign b_link[0][k] =
                b_input[k*DATA_WIDTH +: DATA_WIDTH];

        end
    endgenerate

    // 3. Generate processing elements as a grid

    genvar i, j;

    generate
        for (i = 0; i < N; i = i + 1) begin : ROW
            for (j = 0; j < N; j = j + 1) begin : COL

                processing_element #(
                    .DATA_WIDTH(DATA_WIDTH),
                    .ACC_WIDTH(ACC_WIDTH)
                ) pe (
                    .clk(clk),
                    .rst(rst),
                    .clear(clear),
                    .enable(enable),

                    .a_in(a_link[i][j]),
                    .b_in(b_link[i][j]),

                    .a_out(a_link[i][j+1]),
                    .b_out(b_link[i+1][j]),

                    .result(
                        c_output[
                            (i*N+j)*ACC_WIDTH +: ACC_WIDTH
                        ]
                    )
                );

            end
        end
    endgenerate

    // 4. Decode the output segment selector

    localparam ROW_W =
        (N > 1) ? $clog2(N) : 1;

    localparam GROUP_W =
        (GROUPS_PER_ROW > 1) ? $clog2(GROUPS_PER_ROW) : 1;

    wire [ROW_W-1:0] selected_row;
    wire [GROUP_W-1:0] selected_group;

    // Select the row containing the requested results
    assign selected_row =
        transfer_index / GROUPS_PER_ROW;

    // Select the group of results within that row
    assign selected_group =
        transfer_index % GROUPS_PER_ROW;

    // 5. Asynchronous output selection

    genvar col;

    generate
        for (col = 0; col < RESULTS_PER_BEAT; col = col + 1)
        begin : OUTPUTS

            // Select the corresponding accumulator result
            // Return zero if the segment index is invalid

            assign out_data[col*RESULT_WIDTH +: RESULT_WIDTH] =
                (transfer_index < OUT_BEATS) ?
                c_output[
                    (
                        selected_row*N
                        + selected_group*RESULTS_PER_BEAT
                        + col
                    )*ACC_WIDTH +: RESULT_WIDTH
                ] : {RESULT_WIDTH{1'b0}};

        end
    endgenerate

endmodule

`default_nettype wire