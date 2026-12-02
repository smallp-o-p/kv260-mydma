`timescale 1ns / 1ps
// matmul_demo.v - the FP8 systolic array on its own: one 16 x 16 matmul per
// DMA transfer, C = A * B with A [16 x K] and B [K x 16], all E4M3.
//
//   s_axis (from the DMA's MM2S)            m_axis (to the DMA's S2MM)
//   2 beats per k, K steps, TLAST at end    128 beats, TLAST on the last
//        |                                        ^
//        v                                        |
//   [ LOAD ] --> systolic_tile 16 x 16 --> [ WAIT ] --> [ SEND row by row ]
//
// Input packet, 128-bit beats (16 bytes), for k = 0 .. K-1:
//   beat 2k     byte r = A[r][k]   column k of A    (E4M3 code)
//   beat 2k+1   byte c = B[k][c]   row k of B       (E4M3 code)
//   TLAST on beat 2K-1. Any K from 1 up works; up to K = 2048 no sum can
//   overflow even with every value at +-448.
//
// Output packet, 128 beats: beat 8r + j = C[r][2j] in bits 63:0 and
// C[r][2j+1] in bits 127:64, each a signed int64 equal to C * 2^18 (exact:
// every E4M3 value is a multiple of 2^-9, so every product of two is a
// multiple of 2^-18). Divide by 262144 to get the real number.
//
// One packet in gives one packet out, so a single MYDMA_XFER_CMD runs one
// matmul. No CPU registers: the DMA lengths and TLAST say everything.
//
// What happens inside (the state machine below):
//   CLEAR  pulse t_clear: every PE's sum back to 0
//   LOAD   take beats. An A beat is held; the B beat after it fires one
//          tile step (t_valid) with both. TLAST ends the packet.
//   WAIT   let the last step ripple through the array (t_done)
//   ROW    copy row r's 16 sums into a register (a 16:1 mux, once per row)
//   SEND   8 beats of 2 sums each from that register
//   DRAIN  wait for the last beat to leave, then CLEAR for the next packet

module matmul_demo (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axis:m_axis, ASSOCIATED_RESET aresetn" *)
    input  wire          aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire          aresetn,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_axis TDATA" *)
    input  wire [127:0]  s_axis_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_axis TKEEP" *)
    input  wire [15:0]   s_axis_tkeep,      // ignored: whole beats only
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_axis TLAST" *)
    input  wire          s_axis_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_axis TVALID" *)
    input  wire          s_axis_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 s_axis TREADY" *)
    output wire          s_axis_tready,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_axis TDATA" *)
    output reg  [127:0]  m_axis_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_axis TKEEP" *)
    output wire [15:0]   m_axis_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_axis TLAST" *)
    output reg           m_axis_tlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_axis TVALID" *)
    output reg           m_axis_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_axis TREADY" *)
    input  wire          m_axis_tready
);
    localparam N = 16;              // 16 x 16 array, 16 bytes per beat

    // ------------------------------------------------------------------
    // The array: the same systolic_tile.v the accelerator uses, built with
    // all 16 rows (256 PEs = 256 DSPs) instead of the decode build's 1.
    // ------------------------------------------------------------------
    reg              t_valid = 1'b0, t_clear = 1'b0;
    reg  [8*N-1:0]   t_a, t_b;
    wire             t_done;
    wire [N*N*48-1:0] sums;         // PE(r, c) = C[r][c] * 2^18 at [48(16r + c) +: 48]

    systolic_tile #(.N(N), .ROWS(N)) tile (
        .aclk(aclk), .aresetn(aresetn),
        .t_valid(t_valid), .t_clear(t_clear), .t_a(t_a), .t_b(t_b),
        .t_done(t_done), .t_c(), .t_c_all(sums));

    // ------------------------------------------------------------------
    // Control
    // ------------------------------------------------------------------
    localparam [2:0] S_CLEAR = 3'd0, S_LOAD = 3'd1, S_WAIT = 3'd2,
                     S_ROW   = 3'd3, S_SEND = 3'd4, S_DRAIN = 3'd5;
    reg  [2:0]     state;
    reg            half;            // 0: next beat is an A column, 1: a B row
    reg  [8*N-1:0] a_col;           // the A column waiting for its B row
    reg  [1:0]     settle;          // WAIT: t_done needs 2 clocks to fall
    reg  [3:0]     row;             // SEND: which row of C
    reg  [2:0]     pair;            //       which 2 columns of that row
    reg  [N*48-1:0] row_q;          // row `row` of C, copied out of the array

    assign s_axis_tready = (state == S_LOAD);
    assign m_axis_tkeep  = 16'hffff;

    wire in_beat  = s_axis_tvalid && s_axis_tready;
    wire out_beat = m_axis_tvalid && m_axis_tready;

    // sum -> int64 (the array's sums are 48-bit two's complement)
    function [63:0] sext(input [47:0] x);
        sext = {{16{x[47]}}, x};
    endfunction

    always @(posedge aclk) begin
        t_valid <= 1'b0;            // one-clock pulses unless set below
        t_clear <= 1'b0;
        if (!aresetn) begin
            state         <= S_CLEAR;
            m_axis_tvalid <= 1'b0;
        end else begin
            if (out_beat) m_axis_tvalid <= 1'b0;   // a new beat below overrides

            case (state)
            S_CLEAR: begin
                t_clear <= 1'b1;
                half    <= 1'b0;
                state   <= S_LOAD;
            end

            S_LOAD: if (in_beat) begin
                if (!half) begin
                    a_col   <= s_axis_tdata;
                end else begin
                    t_a     <= a_col;           // one k-step: A[:, k] and B[k, :]
                    t_b     <= s_axis_tdata;
                    t_valid <= 1'b1;
                end
                half <= !half;
                if (s_axis_tlast) begin
                    settle <= 2'd0;
                    state  <= S_WAIT;
                end
            end

            S_WAIT: begin
                // The tile drops t_done the clock after it sees t_valid, so
                // skip a few clocks before trusting it.
                if (settle != 2'd3)  settle <= settle + 2'd1;
                else if (t_done) begin
                    row   <= 4'd0;
                    state <= S_ROW;
                end
            end

            S_ROW: begin
                row_q <= sums[row*N*48 +: N*48];
                pair  <= 3'd0;
                state <= S_SEND;
            end

            S_SEND: if (!m_axis_tvalid || m_axis_tready) begin
                m_axis_tdata  <= {sext(row_q[(2*pair + 1)*48 +: 48]),
                                  sext(row_q[(2*pair    )*48 +: 48])};
                m_axis_tlast  <= (row == N - 1) && (pair == N/2 - 1);
                m_axis_tvalid <= 1'b1;
                pair          <= pair + 3'd1;
                if (pair == N/2 - 1) begin
                    row   <= row + 4'd1;
                    state <= (row == N - 1) ? S_DRAIN : S_ROW;
                end
            end

            S_DRAIN: if (!m_axis_tvalid || out_beat) state <= S_CLEAR;

            default: state <= S_CLEAR;
            endcase
        end
    end
endmodule
