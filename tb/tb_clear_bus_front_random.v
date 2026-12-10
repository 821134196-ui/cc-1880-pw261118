// -----------------------------------------------------------------------------
// tb_clear_bus_front_random.v
//
// Supplementary randomized test for clear_bus_front. Same reference model as
// tb_clear_bus_front.v (the contract, not the scan), plus:
//   * random bases and lengths, including lengths > DEPTH (wrapping ranges),
//   * random front writes and reads on every cycle,
//   * one overlap round every few rounds,
//   * hard failure if a scan does not finish (settle timeout).
//
// Deterministic: fixed seed, so a failure is reproducible.
//
// Run: iverilog -g2012 -o sim/tb_random.vvp rtl/clear_bus_front.v tb/tb_clear_bus_front_random.v
//      vvp sim/tb_random.vvp
// -----------------------------------------------------------------------------

`timescale 1ns/1ps

module tb_clear_bus_front_random;

    localparam ADDR_W = 6;
    localparam DATA_W = 16;
    localparam LEN_W  = ADDR_W + 1;
    localparam DEPTH  = (1 << ADDR_W);

    reg              clk;
    reg              rst_n;
    reg              frd;
    reg  [ADDR_W-1:0] ra;
    reg              fwr;
    reg  [ADDR_W-1:0] wa;
    reg  [DATA_W-1:0] wd;
    reg  [1:0]       rv;
    reg  [ADDR_W-1:0] b0, b1;
    reg  [LEN_W-1:0] l0, l1;
    reg              frst;

    wire             rvalid;
    wire [DATA_W-1:0] rddata;
    wire             wack;
    wire [1:0]       ack;
    wire [1:0]       done;
    wire [1:0]       busy;

    clear_bus_front #(
        .ADDR_W(ADDR_W), .DATA_W(DATA_W), .TAG_W(8), .LEN_W(LEN_W)
    ) dut (
        .clk(clk), .rst_n(rst_n),
        .front_rd_en(frd), .front_rd_addr(ra),
        .front_rd_valid(rvalid), .front_rd_data(rddata),
        .front_wr_en(fwr), .front_wr_addr(wa), .front_wr_data(wd),
        .front_wr_ack(wack),
        .clear_req_valid(rv), .clear_req_base0(b0), .clear_req_base1(b1),
        .clear_req_len0(l0), .clear_req_len1(l1),
        .clear_req_ack(ack), .clear_done(done), .clear_busy(busy),
        .far_rst_n(frst)
    );

    initial clk = 1'b0;
    always #5 clk = ~clk;

    reg [DATA_W-1:0] m_mem [0:DEPTH-1];
    reg              m_rdy [0:DEPTH-1];
    reg              m_seen [0:1];
    reg              m_act  [0:1];
    reg [1:0]        m_ack;

    reg              exp_v;
    reg [DATA_W-1:0] exp_d;

    integer errs, chk, cyc, k, seed;

    function [DATA_W-1:0] m_read;
        input [ADDR_W-1:0] a;
        begin
            m_read = m_rdy[a] ? m_mem[a] : {DATA_W{1'b0}};
        end
    endfunction

    task m_zero;
        input [ADDR_W-1:0] b;
        input [LEN_W-1:0]  l;
        integer j;
        begin
            for (j = 0; j < l; j = j + 1) begin
                m_mem[(b + j) % DEPTH] = {DATA_W{1'b0}};
                m_rdy[(b + j) % DEPTH] = 1'b0;
            end
        end
    endtask

    task step;
        input               r;
        input [ADDR_W-1:0]  aa;
        input               w;
        input [ADDR_W-1:0]  aw;
        input [DATA_W-1:0]  dw;
        begin
            @(negedge clk);
            cyc = cyc + 1;
            frd = r; ra = aa; fwr = w; wa = aw; wd = dw;
            #1;

            m_ack[0] = rv[0] & frst & ~m_seen[0] & ~m_act[0];
            m_ack[1] = rv[1] & frst & ~m_seen[1] & ~m_act[1];

            if (w) begin
                m_mem[aw] = dw;
                m_rdy[aw] = 1'b1;
            end
            if (m_ack[0]) m_zero(b0, l0);
            if (m_ack[1]) m_zero(b1, l1);

            if (r) begin
                exp_v = 1'b1;
                exp_d = m_read(aa);
            end else begin
                exp_v = 1'b0;
                exp_d = {DATA_W{1'b0}};
            end

            chk = chk + 1;
            if (ack !== m_ack) begin
                $display("ERROR cyc=%0d: ack exp=%b got=%b", cyc, m_ack, ack);
                errs = errs + 1;
            end

            if (m_ack[0]) begin m_seen[0] = 1'b1; m_act[0] = 1'b1; end
            else if (!rv[0]) m_seen[0] = 1'b0;
            if (m_ack[1]) begin m_seen[1] = 1'b1; m_act[1] = 1'b1; end
            else if (!rv[1]) m_seen[1] = 1'b0;

            @(posedge clk);
            #1;
            chk = chk + 1;
            if (wack !== w) begin
                $display("ERROR cyc=%0d: wack=%b wr_en=%b", cyc, wack, w);
                errs = errs + 1;
            end
            chk = chk + 1;
            if (rvalid !== exp_v || (exp_v && rddata !== exp_d)) begin
                $display("ERROR cyc=%0d: read addr=%0d exp=(v%b,%h) got=(v%b,%h)",
                         cyc, aa, exp_v, exp_d, rvalid, rddata);
                errs = errs + 1;
            end
            if (done[0]) m_act[0] = 1'b0;
            if (done[1]) m_act[1] = 1'b0;
            chk = chk + 1;
            if (busy !== {m_act[1], m_act[0]}) begin
                $display("ERROR cyc=%0d: busy exp=%b got=%b", cyc,
                         {m_act[1], m_act[0]}, busy);
                errs = errs + 1;
            end
        end
    endtask

    // Keep traffic running until the engine is idle; fail on a stuck scan.
    task settle;
        integer n;
        begin
            n = 0;
            while ((busy != 2'b00) && (n < 400)) begin
                step(1'b1, $random(seed) % DEPTH, 1'b1,
                     $random(seed) % DEPTH, $random(seed));
                n = n + 1;
            end
            if (busy != 2'b00) begin
                $display("ERROR: scan did not finish (busy=%b)", busy);
                errs = errs + 1;
            end
        end
    endtask

    integer i;

    initial begin
        errs = 0; chk = 0; cyc = 0; seed = 32'h1234_5678;
        m_seen[0] = 0; m_seen[1] = 0; m_act[0] = 0; m_act[1] = 0;

        rst_n = 1'b0; frst = 1'b1;
        frd = 0; ra = 0; fwr = 0; wa = 0; wd = 0;
        rv = 0; b0 = 0; b1 = 0; l0 = 0; l1 = 0;

        for (i = 0; i < DEPTH; i = i + 1) begin
            m_mem[i] = {DATA_W{1'b0}};
            m_rdy[i] = 1'b1;
        end

        repeat (4) @(negedge clk);
        rst_n = 1'b1;
        @(negedge clk);

        // Fill through the front write port.
        for (i = 0; i < DEPTH; i = i + 1)
            step(1'b1, i[ADDR_W-1:0], 1'b1, i[ADDR_W-1:0], 16'h1000 + i);

        // Single-channel random rounds, then overlap rounds.
        for (i = 0; i < 40; i = i + 1) begin
            if (i % 3 == 2) begin
                b0 = $random(seed) % DEPTH;
                l0 = ($random(seed) % (2 * DEPTH)) + 1;       // may exceed DEPTH
                b1 = $random(seed) % DEPTH;
                l1 = ($random(seed) % (2 * DEPTH)) + 1;
                rv = 2'b11;
                step(1'b1, $random(seed) % DEPTH, 1'b1,
                     $random(seed) % DEPTH, $random(seed));
                rv = 2'b00;
            end else if (i % 2 == 0) begin
                b0 = $random(seed) % DEPTH;
                l0 = ($random(seed) % (2 * DEPTH)) + 1;
                rv = 2'b01;
                step(1'b1, $random(seed) % DEPTH, 1'b1,
                     $random(seed) % DEPTH, $random(seed));
                rv = 2'b00;
            end else begin
                b1 = $random(seed) % DEPTH;
                l1 = ($random(seed) % (2 * DEPTH)) + 1;
                rv = 2'b10;
                step(1'b1, $random(seed) % DEPTH, 1'b1,
                     $random(seed) % DEPTH, $random(seed));
                rv = 2'b00;
            end
            settle;
        end

        // Far-side reset in the middle of random rounds: committed ranges
        // must survive. Exercise it on an active range.
        b0 = $random(seed) % DEPTH;
        l0 = ($random(seed) % (2 * DEPTH)) + 1;
        rv = 2'b01;
        step(1'b1, $random(seed) % DEPTH, 1'b0, 0, 0);
        rv = 2'b00;
        for (i = 0; i < 3; i = i + 1)
            step(1'b1, $random(seed) % DEPTH, 1'b1, $random(seed) % DEPTH,
                 $random(seed));
        frst = 1'b0;
        for (i = 0; i < 5; i = i + 1)
            step(1'b1, $random(seed) % DEPTH, 1'b1, $random(seed) % DEPTH,
                 $random(seed));
        chk = chk + 1;
        if (ack !== 2'b00) begin
            $display("ERROR: ack asserted during far_rst_n");
            errs = errs + 1;
        end
        frst = 1'b1;
        settle;

        if (errs == 0) begin
            $display("RANDOM TEST PASSED: %0d checks, %0d cycles", chk, cyc);
            $finish;
        end else begin
            $display("RANDOM TEST FAILED: %0d errors out of %0d checks", errs, chk);
            $fatal(1, "RANDOM TEST FAILED");
        end
    end

    initial begin
        #2000000;
        $fatal(1, "RANDOM TEST FAILED: watchdog timeout");
    end

endmodule
