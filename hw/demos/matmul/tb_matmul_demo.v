`timescale 1ns / 1ps
// tb_matmul_demo.v - drives matmul_demo.v the way the DMA does and checks
// every one of the 256 results.
//
//   1. The demo case: demo_in.hex / demo_out.hex, written by
//      `python3 app/matmul_demo.py --dump hw/demos/matmul` (random floats
//      quantized with fp8_golden). Prints the top-left of C.
//   2. Random cases: K = 1, 2, 3, 16, 100, then K = 2048 with every value
//      +448 and then -448 * +448 (the largest sums), then random K with all
//      256 codes (NaN codes count as 0). Expected sums computed here.
//   Every case uses random gaps on the input and random TREADY on the output.
//
// Run:  bash hw/demos/matmul/run_sim.sh            (Verilator 5, a few seconds)
//        bash hw/demos/matmul/run_sim.sh iverilog   (Icarus, about a minute)
// Run it from the repo root so it finds hw/demos/matmul/demo_*.hex.

module tb_matmul_demo;
    localparam N = 16, KMAX = 2048, RANDOM_CASES = 4;

    reg clk = 0, rstn = 0;
    always #2 clk = ~clk;

    reg  [127:0] s_tdata = 0;
    reg          s_tvalid = 0, s_tlast = 0;
    wire         s_tready;
    wire [127:0] m_tdata;
    wire [15:0]  m_tkeep;
    wire         m_tlast, m_tvalid;
    reg          m_tready = 0;

    matmul_demo dut (
        .aclk(clk), .aresetn(rstn),
        .s_axis_tdata(s_tdata), .s_axis_tkeep(16'hffff), .s_axis_tlast(s_tlast),
        .s_axis_tvalid(s_tvalid), .s_axis_tready(s_tready),
        .m_axis_tdata(m_tdata), .m_axis_tkeep(m_tkeep), .m_axis_tlast(m_tlast),
        .m_axis_tvalid(m_tvalid), .m_axis_tready(m_tready));

    // E4M3 code -> value * 2^9 (fp8_golden's E4M3_TO_INT9), NaN -> 0
    function signed [63:0] val(input [7:0] c);
        reg [17:0] mag;
        begin
            if (c[6:0] == 7'h7f)      mag = 0;
            else if (c[6:3] == 0)     mag = c[2:0];
            else                      mag = {1'b1, c[2:0]} << (c[6:3] - 1);
            val = c[7] ? -$signed({46'd0, mag}) : $signed({46'd0, mag});
        end
    endfunction

    reg  [127:0]       beats [0:2*KMAX];    // the input packet
    reg  signed [63:0] want  [0:N*N-1];     // C * 2^18, row-major
    reg  signed [63:0] got   [0:N*N-1];
    reg  [127:0]       demo_in [0:2*KMAX];  // line 0 = beat count
    integer nbeats, bad = 0, total_bad = 0, cases = 0;
    integer i, k, r, c, kk;
    reg [7:0] code;

    // ---- build a random case: K steps, mode 0 random codes, 1 all +448, 2 -448 * +448
    task make_case(input integer K, input integer mode);
        begin
            for (i = 0; i < N*N; i = i + 1) want[i] = 0;
            for (k = 0; k < K; k = k + 1) begin
                for (r = 0; r < N; r = r + 1) begin
                    code = (mode == 0) ? $random : (mode == 1) ? 8'h7e : 8'hfe;
                    beats[2*k][8*r +: 8] = code;                   // A[r][k]
                    code = (mode == 0) ? $random : 8'h7e;
                    beats[2*k + 1][8*r +: 8] = code;               // B[k][r]
                end
                for (r = 0; r < N; r = r + 1)
                    for (c = 0; c < N; c = c + 1)
                        want[r*N + c] = want[r*N + c]
                            + val(beats[2*k][8*r +: 8]) * val(beats[2*k + 1][8*c +: 8]);
            end
            nbeats = 2 * K;
        end
    endtask

    // ---- one matmul: send the packet with random gaps, read 128 beats with random stalls
    task run_case(input [8*24-1:0] name);
        integer b, o;
        begin
            for (b = 0; b < nbeats; b = b + 1) begin
                while (($random & 3) == 0) begin s_tvalid = 0; @(negedge clk); end
                s_tdata = beats[b]; s_tlast = (b == nbeats - 1); s_tvalid = 1;
                // signals are set and read at negedges, so the next posedge
                // moves the beat exactly when TREADY is 1 here
                while (!s_tready) @(negedge clk);
                @(negedge clk);
            end
            s_tvalid = 0; s_tlast = 0;

            o = 0;
            while (o < N*N/2) begin
                m_tready = ($random & 3) != 0;
                if (m_tvalid && m_tready) begin             // moves at the next posedge
                    got[2*o]     = m_tdata[63:0];
                    got[2*o + 1] = m_tdata[127:64];
                    if (m_tlast !== (o == N*N/2 - 1)) begin
                        bad = bad + 1;
                        $display("  %0s: TLAST wrong on output beat %0d", name, o);
                    end
                    if (m_tkeep !== 16'hffff) bad = bad + 1;
                    o = o + 1;
                end
                @(negedge clk);
            end
            m_tready = 0;

            for (i = 0; i < N*N; i = i + 1)
                if (got[i] !== want[i]) begin
                    if (bad < 5) $display("  %0s: C[%0d][%0d] got %0d, want %0d", name, i / N, i % N, got[i], want[i]);
                    bad = bad + 1;
                end
            cases = cases + 1;
            $display("K = %4d  %0s  %0s", nbeats / 2, bad ? "WRONG" : "ok   ", name);
            total_bad = total_bad + bad;
            bad = 0;
        end
    endtask

    initial begin
        repeat (5) @(posedge clk);
        rstn = 1;
        repeat (3) @(negedge clk);

        // 1. the demo case from the Python golden model
        $readmemh("hw/demos/matmul/demo_in.hex", demo_in);
        $readmemh("hw/demos/matmul/demo_out.hex", want);
        nbeats = demo_in[0];
        for (i = 0; i < nbeats; i = i + 1) beats[i] = demo_in[i + 1];
        run_case("demo (fp8_golden)");
        $display("  C from the array (top-left corner; matmul_demo.py --dump prints the same):");
        for (r = 0; r < 4; r = r + 1)
            $display("    %9.4f %9.4f %9.4f %9.4f %9.4f %9.4f ...",
                $itor(got[r*N+0]) / 262144.0, $itor(got[r*N+1]) / 262144.0, $itor(got[r*N+2]) / 262144.0,
                $itor(got[r*N+3]) / 262144.0, $itor(got[r*N+4]) / 262144.0, $itor(got[r*N+5]) / 262144.0);

        // 2. random and corner cases, back to back
        make_case(1, 0);     run_case("random");
        make_case(2, 0);     run_case("random");
        make_case(3, 0);     run_case("random");
        make_case(16, 0);    run_case("random");
        make_case(100, 0);   run_case("random");
        make_case(KMAX, 1);  run_case("all +448 (largest sum)");
        make_case(KMAX, 2);  run_case("-448 * +448");
        for (kk = 0; kk < RANDOM_CASES; kk = kk + 1) begin
            make_case(1 + ($random & 255), 0);
            run_case("random");
        end

        if (total_bad == 0) $display("PASS: %0d matmuls, all 256 sums of each exact", cases);
        else                $display("FAIL: %0d wrong", total_bad);
        $finish;
    end

    initial begin
        #50_000_000;
        $display("FAIL: timeout (a TLAST or t_done never came)");
        $finish;
    end
endmodule
