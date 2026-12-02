// tb_lane_checker.v - self-checking test for lane_checker.v.
//
// Runs CALLS calls. Each call picks a random lane mask and random packet
// lengths, drives the activation packet (header first) and the masked
// weight packets with random gaps in TVALID, takes the result packet with
// random gaps in TREADY, and checks every word of it: the header, each
// lane's xor and beat count, and each lane's cycle count against the cycle
// the test bench itself saw that lane's TLAST go through.
//
//   iverilog -g2012 -o tb lane_checker.v tb_lane_checker.v && vvp tb
`timescale 1ns / 1ps

module tb_lane_checker;
    localparam CALLS = 40;

    reg clk = 0, rstn = 0;
    always #2 clk = ~clk;              // 250 MHz

    reg  [127:0] d   [0:4];
    reg  [4:0]   v = 0, l = 0;
    wire [4:0]   r;
    wire [127:0] res;
    wire         res_v, res_l;
    reg          res_r = 0;

    lane_checker dut (
        .aclk(clk), .aresetn(rstn),
        .s_w0_tdata(d[0]), .s_w0_tkeep(16'hFFFF), .s_w0_tlast(l[0]), .s_w0_tvalid(v[0]), .s_w0_tready(r[0]),
        .s_w1_tdata(d[1]), .s_w1_tkeep(16'hFFFF), .s_w1_tlast(l[1]), .s_w1_tvalid(v[1]), .s_w1_tready(r[1]),
        .s_w2_tdata(d[2]), .s_w2_tkeep(16'hFFFF), .s_w2_tlast(l[2]), .s_w2_tvalid(v[2]), .s_w2_tready(r[2]),
        .s_w3_tdata(d[3]), .s_w3_tkeep(16'hFFFF), .s_w3_tlast(l[3]), .s_w3_tvalid(v[3]), .s_w3_tready(r[3]),
        .s_act_tdata(d[4]), .s_act_tkeep(16'hFFFF), .s_act_tlast(l[4]), .s_act_tvalid(v[4]), .s_act_tready(r[4]),
        .m_res_tdata(res), .m_res_tkeep(), .m_res_tlast(res_l), .m_res_tvalid(res_v), .m_res_tready(res_r)
    );

    // global cycle counter, used to predict the checker's cycle counts
    integer now = 0;
    always @(posedge clk) now <= now + 1;

    // per-call expectations, filled in by the lane drivers
    reg  [63:0] exp_x  [0:4];
    integer     exp_n  [0:4];
    integer     t_last [0:4];          // cycle of the lane's TLAST handshake
    integer     t_first;               // cycle of the first beat of the call
    integer     errors = 0;

    // Send one packet of `beats` beats on lane k. For the activation lane the
    // first beat's low 4 bits carry the weight-lane mask.
    task automatic send(input integer k, input integer beats, input [3:0] m, input integer gap);
        integer b;
        reg [127:0] w;
        begin
            exp_x[k] = 0;
            exp_n[k] = beats;
            repeat ($urandom % 20) @(negedge clk);   // lanes start at different times
            // Inputs change on the falling edge and the checker samples on the
            // rising edge. TREADY only depends on the checker's registers, so it
            // is stable at the falling edge: if it is high there, the beat goes
            // through at the next rising edge.
            @(negedge clk);
            for (b = 0; b < beats; b = b + 1) begin
                w = {$urandom, $urandom, $urandom, $urandom};
                if (k == 4 && b == 0)
                    w[3:0] = m;
                exp_x[k] = exp_x[k] ^ w[127:64] ^ w[63:0];
                d[k] = w;
                l[k] = (b == beats - 1);
                v[k] = 1'b1;
                while (!r[k]) @(negedge clk);
                if (now < t_first)
                    t_first = now;
                if (b == beats - 1)
                    t_last[k] = now;
                @(negedge clk);                      // the handshake happened in between
                if (gap && ($urandom % 4 == 0)) begin
                    v[k] = 1'b0;
                    repeat (1 + $urandom % 3) @(negedge clk);
                end
            end
            v[k] = 1'b0;
            l[k] = 1'b0;
        end
    endtask

    // Take the 6-beat result packet and check it.
    task automatic receive(input integer call, input [3:0] m);
        integer b, k;
        reg [127:0] beat [0:5];
        reg [31:0] want_cyc, total;
        begin
            b = 0;
            while (b < 6) begin
                @(negedge clk);
                res_r = ($urandom % 3 != 0);
                if (res_v && res_r) begin
                    beat[b] = res;
                    if (res_l !== (b == 5)) begin
                        $display("call %0d: TLAST wrong on result beat %0d", call, b);
                        errors = errors + 1;
                    end
                    b = b + 1;
                end
            end
            @(negedge clk);
            res_r = 1'b0;

            total = 0;
            for (k = 0; k < 5; k = k + 1) begin
                if (k == 4 || m[k]) begin
                    want_cyc = t_last[k] - t_first + 1;
                    if (want_cyc > total) total = want_cyc;
                    if (beat[k + 1] !== {want_cyc, exp_n[k][31:0], exp_x[k]}) begin
                        $display("call %0d lane %0d: got %h, want %h", call, k, beat[k + 1],
                                 {want_cyc, exp_n[k][31:0], exp_x[k]});
                        errors = errors + 1;
                    end
                end else if (beat[k + 1] !== 128'd0) begin
                    $display("call %0d lane %0d (unused): got %h, want 0", call, k, beat[k + 1]);
                    errors = errors + 1;
                end
            end
            if (beat[0] !== {24'hC0FFEE, 4'd0, m, 32'd0, total, call[31:0]}) begin
                $display("call %0d header: got %h, want %h", call, beat[0],
                         {24'hC0FFEE, 4'd0, m, 32'd0, total, call[31:0]});
                errors = errors + 1;
            end
        end
    endtask

    integer c, k;
    reg [3:0] m;
    integer len [0:4];
    initial begin
        for (k = 0; k < 5; k = k + 1) d[k] = 0;
        repeat (5) @(posedge clk);
        rstn = 1;
        @(posedge clk);
        for (c = 0; c < CALLS; c = c + 1) begin
            m = 1 + ($urandom % 15);                 // 1..15, the driver never sends 0
            for (k = 0; k < 5; k = k + 1)
                len[k] = (c < 3) ? 1 : 1 + ($urandom % 64);   // first calls: 1-beat packets
            t_first = 32'h7fffffff;
            fork
                send(4, len[4], m, c & 1);
                if (m[0]) send(0, len[0], m, c & 1);
                if (m[1]) send(1, len[1], m, c & 1);
                if (m[2]) send(2, len[2], m, c & 1);
                if (m[3]) send(3, len[3], m, c & 1);
                receive(c, m);
            join
        end
        if (errors == 0)
            $display("PASS: %0d calls, every result word checked", CALLS);
        else
            $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #2000000 $display("FAIL: timeout"); $finish;
    end
endmodule
