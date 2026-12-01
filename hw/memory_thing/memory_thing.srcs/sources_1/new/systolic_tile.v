`timescale 1ns / 1ps
// systolic_tile.v - output-stationary array of pe_mac PEs, ROWS x N.
// Same contract as tile_ref.v, so it drops in behind axi_controller.
//
//                 b[0]   b[1]   b[2]  ...  b[N-1]     (weights, one per column)
//                  |      |      |           |
//   a[0] ======> PE00   PE01   PE02   ...  PE0,N-1    row 0 = token 0
//                  v      v      v           v
//   a[1] ======> PE10   PE11   ...                    row 1 = token 1
//                  v      v
//   ...                                                (ROWS rows)
//
//   * b moves one PE down every clock (systolic, like before).
//   * a is BROADCAST along its row: every PE of row r sees a[r][k] on the
//     same clock. (It used to hop one PE to the right per clock, which made
//     column c see step k c clocks late. With N = 64 that skew is 63 clocks
//     the controller has to wait out after every 128 steps.)
//   * So that a[r][k] meets b[c][k] in PE(r, c), row r's a enters r clocks
//     late (b needs r clocks to get down to row r). Columns need no skew.
//   * Each PE keeps its own sum: PE(r, c) = sum over k of a[r][k] * b[c][k].
//   * Nothing ever stalls inside: data moves every clock, and a valid bit
//     travels with each step (vs). A PE only adds when its valid bit is 1.
//
// Contract with axi_controller (same as tile_ref):
//   t_valid   a step: t_a byte r = row r's activation code, t_b byte c =
//             column c's weight code (E4M3 codes).
//   t_clear   zero every sum. Only comes while the tile is idle.
//   t_done    1 = no step in flight anywhere, every sum is final.
//   t_c       row 0's sums, column c in [44c +: 44]. Held until t_clear.
//
// Decode (one token) only needs ROWS = 1: a 1 x N row, N DSPs. axi_controller
// pops all four weight lanes at once, so N = 64 (4 lanes x 16 weights).
// Larger ROWS builds the full array (for prefill later), but the controller
// only sends and reads row 0 today, so Vivado removes rows 1.. again.
//
// Latency: a step taken on clock edge T is in PE(r, c)'s sum after edge
// T + 6 + r: input register (T), decode (T+1), broadcast register (T+2),
// then the PE's 4 stages, the first of which lands on edge T + 3 + r.

module systolic_tile #(
    parameter N    = 64,              // columns (weights per step); t_b is 8*N bits
    parameter ROWS = 1                // rows (tokens), 1..16
)(
    input  wire              aclk,
    input  wire              aresetn,
    input  wire              t_valid, t_clear,
    input  wire [127:0]      t_a,     // row r's code in byte r (decode: byte 0)
    input  wire [8*N-1:0]    t_b,     // column c's code in byte c
    output reg               t_done,
    output wire [N*44-1:0]   t_c
);
    // ------------------------------------------------------------------
    // Decoders: E4M3 code -> exact integer (value * 2^9).
    //   normal (e >= 1): (8 + m) << (e - 1).   subnormal (e = 0): m.
    //   NaN codes 0x7F / 0xFF -> 0.
    // The weight keeps one bit of its shift back so it fits the DSP's 18-bit
    // B port: value * 2^9 = b * (d ? 2 : 1), and the PE doubles a when d = 1.
    // ------------------------------------------------------------------
    function signed [19:0] deca(input [7:0] c);
        reg [18:0] mag;
        begin
            if (c[6:0] == 7'h7f)      mag = 19'd0;
            else if (c[6:3] == 4'd0)  mag = {16'd0, c[2:0]};
            else                      mag = {15'd0, 1'b1, c[2:0]} << (c[6:3] - 1'b1);
            deca = c[7] ? -$signed({1'b0, mag}) : $signed({1'b0, mag});
        end
    endfunction

    function [18:0] decb(input [7:0] c);     // {d, b[17:0]}
        reg [16:0] mag;
        reg        d;
        begin
            d = (c[6:3] >= 4'd2);
            if (c[6:0] == 7'h7f)      mag = 17'd0;
            else if (c[6:3] == 4'd0)  mag = {14'd0, c[2:0]};
            else if (!d)              mag = {13'd0, 1'b1, c[2:0]};
            else                      mag = {13'd0, 1'b1, c[2:0]} << (c[6:3] - 4'd2);
            decb = {d, c[7] ? -$signed({1'b0, mag}) : $signed({1'b0, mag})};
        end
    endfunction

    // ------------------------------------------------------------------
    // Valid shift register: vs[i] = 1 in the clock after edge T + i for a
    // step taken on edge T. PE(r, c) uses vs[2 + r] as its ce. The last
    // row's sums land on edge T + ROWS + 5, so the step is "in flight"
    // while any of vs[0 .. ROWS+4] is set.
    // ------------------------------------------------------------------
    localparam VW = ROWS + 5;
    reg [VW-1:0] vs;
    always @(posedge aclk) begin
        if (!aresetn) begin
            vs     <= {VW{1'b0}};
            t_done <= 1'b1;
        end else begin
            vs     <= {vs[VW-2:0], t_valid};
            t_done <= !t_valid && (vs[VW-2:0] == 0);   // = "the new vs is all 0", registered
        end
    end

    // t_clear goes to every DSP (RSTP), so register it once here: the
    // controller only sends it while the tile is idle, and the next step's
    // product lands at least 6 clocks later.
    (* max_fanout = 16 *) reg clr_q;
    always @(posedge aclk) clr_q <= t_clear;

    // ------------------------------------------------------------------
    // Input registers (edge T), decode (T+1), broadcast registers (T+2).
    // The broadcast register drives a whole row of N DSPs; max_fanout lets
    // Vivado copy it (one copy per 16 DSPs) so it still makes 250 MHz.
    // ------------------------------------------------------------------
    reg  [8*ROWS-1:0]  a0;
    reg  [8*N-1:0]     b0;
    reg  signed [19:0] a1 [0:ROWS-1];
    reg  signed [17:0] b1 [0:N-1];
    reg  [N-1:0]       d1;
    (* max_fanout = 16 *) reg signed [19:0] a2 [0:ROWS-1];
    reg  signed [17:0] b2 [0:N-1];
    reg  [N-1:0]       d2;
    integer i;
    always @(posedge aclk) begin
        a0 <= t_a[8*ROWS-1:0];
        b0 <= t_b;
        for (i = 0; i < ROWS; i = i + 1) a1[i] <= deca(a0[8*i +: 8]);
        for (i = 0; i < N; i = i + 1)    {d1[i], b1[i]} <= decb(b0[8*i +: 8]);
        for (i = 0; i < ROWS; i = i + 1) a2[i] <= a1[i];
        for (i = 0; i < N; i = i + 1)    begin b2[i] <= b1[i]; d2[i] <= d1[i]; end
    end

    // ------------------------------------------------------------------
    // The array. PE(r, c) is entry r*N + c of these:
    //   bv / dv       the b the PE sees this clock
    //   bv_q / dv_q   the same b one clock later, for the PE below
    //   a_in[r]       row r's a, delayed r clocks, seen by the whole row
    // ------------------------------------------------------------------
    wire signed [19:0] a_in [0:ROWS-1];
    wire signed [17:0] bv   [0:ROWS*N-1];
    wire               dv   [0:ROWS*N-1];
    reg  signed [17:0] bv_q [0:ROWS*N-1];
    reg                dv_q [0:ROWS*N-1];
    wire signed [47:0] p    [0:ROWS*N-1];

    always @(posedge aclk)
        for (i = 0; i < ROWS*N; i = i + 1) begin
            bv_q[i] <= bv[i];
            dv_q[i] <= dv[i];
        end

    genvar r, c;
    generate
        // row skew: r registers on row r's a
        for (r = 0; r < ROWS; r = r + 1) begin : SKA
            if (r == 0) begin : NONE
                assign a_in[r] = a2[r];
            end else begin : DLY
                (* max_fanout = 16 *) reg signed [19:0] sk [0:r-1];
                integer j;
                always @(posedge aclk) begin
                    sk[0] <= a2[r];
                    for (j = 1; j < r; j = j + 1) sk[j] <= sk[j-1];
                end
                assign a_in[r] = sk[r-1];
            end
        end

        // the PEs and the wires between them
        for (r = 0; r < ROWS; r = r + 1) begin : R
            for (c = 0; c < N; c = c + 1) begin : C
                if (r == 0) begin : TOP
                    assign bv[r*N + c] = b2[c];
                    assign dv[r*N + c] = d2[c];
                end else begin : FROM_ABOVE
                    assign bv[r*N + c] = bv_q[(r-1)*N + c];
                    assign dv[r*N + c] = dv_q[(r-1)*N + c];
                end

                pe_mac pe (
                    .clk(aclk), .clr(clr_q), .ce(vs[2 + r]),
                    .a(a_in[r]), .b(bv[r*N + c]), .d_en(dv[r*N + c]), .p(p[r*N + c]));
            end
        end

        // row 0's sums out
        for (c = 0; c < N; c = c + 1) begin : OUT
            assign t_c[44*c +: 44] = p[c][43:0];
        end
    endgenerate
endmodule
