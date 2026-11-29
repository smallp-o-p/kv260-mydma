`timescale 1ns / 1ps
// tb_raw_sums_out.v - self-checking test of raw_sums_out.v on its own.
//
//   Sends GRANULES descriptors with random 44-bit sums (negative ones
//   included), random gaps between them and random S2MM back-pressure. After
//   each accept it scribbles over t_c, so a stage that reads t_c late fails.
//   Checks every beat (2 sign-extended sums per beat, column order), that
//   TLAST is on the last beat of the gr_last_call granules only, and the
//   beat count.
//
//   iverilog -g2005 -o tbr tb_raw_sums_out.v ../../sources_1/new/raw_sums_out.v && vvp tbr

module tb_raw_sums_out;
    localparam GRANULES = 200;

    reg clk = 0, rstn = 0;
    always #2 clk = ~clk;

    reg  [16*44-1:0] t_c = 0;
    reg              gr_valid = 0, gr_last_call = 0;
    wire             gr_ready;
    // descriptor: only last_call (bit 68, granule_desc.vh) matters here; the rest is noise
    wire [71:0]      gr_tdata = {3'b000, gr_last_call, 4'b1010, 64'hDEADBEEF_CAFEF00D};
    wire [127:0]     tdata;
    wire [15:0]      tkeep;
    wire             tvalid, tlast;
    reg              tready = 0;
    always @(posedge clk) tready <= ($random & 3) != 0;

    raw_sums_out dut (
        .aclk(clk), .aresetn(rstn), .t_c(t_c),
        .s_gr_tdata(gr_tdata), .s_gr_tvalid(gr_valid), .s_gr_tready(gr_ready),
        .m_res_tdata(tdata), .m_res_tkeep(tkeep), .m_res_tlast(tlast),
        .m_res_tvalid(tvalid), .m_res_tready(tready));

    // what was sent, for the checker
    reg [16*44-1:0] sent_sums [0:GRANULES-1];
    reg             sent_last [0:GRANULES-1];

    function [43:0] rand44(input integer dummy);
        rand44 = {$random, $random} & 44'hFFFFFFFFFFF;
    endfunction

    integer gi, c, w;
    initial begin
        repeat (4) @(posedge clk);
        rstn = 1;
        for (gi = 0; gi < GRANULES; gi = gi + 1) begin
            repeat ($random & 7) @(posedge clk);
            for (c = 0; c < 16; c = c + 1) t_c[44*c +: 44] = rand44(0);
            sent_sums[gi] = t_c;
            sent_last[gi] = (gi % 7 == 6) || (gi == GRANULES - 1);
            // gr_ready only changes on a rising edge: raise valid mid-cycle while
            // ready is 1, so the next rising edge is exactly one accept
            @(negedge clk);
            while (!gr_ready) @(negedge clk);
            gr_last_call = sent_last[gi];
            gr_valid = 1;
            @(posedge clk);                          // accepted on this edge
            #1 gr_valid = 0;
            for (c = 0; c < 16; c = c + 1) t_c[44*c +: 44] = rand44(0);   // must not be seen
        end
    end

    integer beats = 0, bad = 0, gr, bt;
    reg [63:0] want_lo, want_hi;
    always @(posedge clk) if (rstn && tvalid && tready) begin
        gr = beats / 8; bt = beats % 8;
        want_lo = {{20{sent_sums[gr][44*(2*bt)   + 43]}}, sent_sums[gr][44*(2*bt)   +: 44]};
        want_hi = {{20{sent_sums[gr][44*(2*bt+1) + 43]}}, sent_sums[gr][44*(2*bt+1) +: 44]};
        if (tdata !== {want_hi, want_lo}) begin
            if (bad < 5) $display("granule %0d beat %0d: got %h, want %h", gr, bt, tdata, {want_hi, want_lo});
            bad = bad + 1;
        end
        if (tlast !== (sent_last[gr] && bt == 7)) begin
            if (bad < 5) $display("granule %0d beat %0d: TLAST %b", gr, bt, tlast);
            bad = bad + 1;
        end
        if (tkeep !== 16'hFFFF) bad = bad + 1;
        beats = beats + 1;
        if (beats == 8 * GRANULES) begin
            repeat (20) @(posedge clk);
            if (tvalid) begin $display("FAIL: extra beats"); bad = bad + 1; end
            if (bad == 0) $display("PASS: %0d granules x 8 beats, sums sign-extended in column order, TLAST only on gr_last_call", GRANULES);
            else          $display("FAIL: %0d errors", bad);
            $finish;
        end
    end

    initial begin #2000000; $display("FAIL: timeout after %0d beats", beats); $finish; end
endmodule
