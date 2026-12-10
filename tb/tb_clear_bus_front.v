// -----------------------------------------------------------------------------
// tb_clear_bus_front.v
//
// Self-checking testbench for clear_bus_front.
//
// The reference model does NOT model the background scan at all. It encodes
// the externally visible contract directly:
//   * a front write is readable on the next cycle,
//   * the instant a clear request is accepted, every address in its range
//     reads zero, even if the scan has not reached it yet,
//   * a front write accepted in the same cycle as a clear request is ordered
//     before the clear, so the address still reads zero,
//   * a write accepted after a clear request stays readable.
// Read data is expected to be 0 for every word inside an accepted range that
// has not been written since, regardless of scan progress. A scan that
// clobbers a later write therefore shows up as a read mismatch.
//
// The testbench initialises the small RAM through the front write port; it
// does not read any external memory-initialisation file.
//
// Scenarios:
//   P1  Fill the RAM through the front write port.
//   P2  Accept two overlapping ranges (8..23 and 16..31) with the request
//       valid held for several cycles: exactly one ack per channel. A write
//       in the accept cycle (inside the range and outside it) is ordered
//       before/after the clear accordingly.
//   P3  Write the junction address 20 after acceptance but before either scan
//       reaches it; it must survive the scans.
//   P4  Background traffic on a disjoint tail segment [40..63] runs for the
//       whole clear with one read and one write every cycle until both scans
//       report done.
//   P5  Post-scan reads and a post-scan write.
//   P6  Mid-scan far_rst_n: the committed range stays zero, no request is
//       accepted during reset, the interrupted scan completes after release,
//       and a request held during reset is accepted exactly once after it.
//   P7  Both channels accepted in the same cycle.
//
// Run:
//   iverilog -g2012 -o sim/tb.vvp rtl/clear_bus_front.v tb/tb_clear_bus_front.v
//   vvp sim/tb.vvp
// -----------------------------------------------------------------------------

`timescale 1ns/1ps

module tb_clear_bus_front;

    localparam ADDR_W = 6;
    localparam DATA_W = 16;
    localparam LEN_W  = ADDR_W + 1;
    localparam DEPTH  = (1 << ADDR_W);

    reg                 clk;
    reg                 rst_n;

    reg                 front_rd_en;
    reg  [ADDR_W-1:0]   front_rd_addr;
    wire                front_rd_valid;
    wire [DATA_W-1:0]   front_rd_data;

    reg                 front_wr_en;
    reg  [ADDR_W-1:0]   front_wr_addr;
    reg  [DATA_W-1:0]   front_wr_data;
    wire                front_wr_ack;

    reg  [1:0]          clear_req_valid;
    reg  [ADDR_W-1:0]   clear_req_base0;
    reg  [ADDR_W-1:0]   clear_req_base1;
    reg  [LEN_W-1:0]    clear_req_len0;
    reg  [LEN_W-1:0]    clear_req_len1;
    wire [1:0]          clear_req_ack;
    wire [1:0]          clear_done;
    wire [1:0]          clear_busy;

    reg                 far_rst_n;

    // ------------------------------------------------------------------
    // Reference model
    // ------------------------------------------------------------------
    reg [DATA_W-1:0] m_mem [0:DEPTH-1];   // last value written by the front
    reg              m_rdy [0:DEPTH-1];   // 1: reads m_mem, 0: reads zero

    reg              m_act  [0:1];
    reg              m_seen [0:1];
    reg  [1:0]       m_ack_expected;
    reg  [7:0]       m_accepts [0:1];     // accepted request count

    reg              exp_v;
    reg [DATA_W-1:0] exp_d;

    integer          done_pulses [0:1];
    integer          checks;
    integer          errors;
    integer          cycle;
    integer          bg_cyc;
    integer          d0_before, d1_before;

    // ------------------------------------------------------------------
    // DUT
    // ------------------------------------------------------------------
    clear_bus_front #(
        .ADDR_W (ADDR_W),
        .DATA_W (DATA_W),
        .TAG_W  (8),
        .LEN_W  (LEN_W)
    ) dut (
        .clk            (clk),
        .rst_n          (rst_n),
        .front_rd_en    (front_rd_en),
        .front_rd_addr  (front_rd_addr),
        .front_rd_valid (front_rd_valid),
        .front_rd_data  (front_rd_data),
        .front_wr_en    (front_wr_en),
        .front_wr_addr  (front_wr_addr),
        .front_wr_data  (front_wr_data),
        .front_wr_ack   (front_wr_ack),
        .clear_req_valid(clear_req_valid),
        .clear_req_base0(clear_req_base0),
        .clear_req_base1(clear_req_base1),
        .clear_req_len0 (clear_req_len0),
        .clear_req_len1 (clear_req_len1),
        .clear_req_ack  (clear_req_ack),
        .clear_done     (clear_done),
        .clear_busy     (clear_busy),
        .far_rst_n      (far_rst_n)
    );

    initial clk = 1'b0;
    always #5 clk = ~clk;

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------
    task fail;
        input [8*96-1:0] msg;
        begin
            $display("ERROR at cycle %0d: %0s", cycle, msg);
            $display("        rd en=%b addr=%0d exp=(v%b,%h) got=(v%b,%h)",
                     front_rd_en, front_rd_addr,
                     exp_v, exp_d, front_rd_valid, front_rd_data);
            $display("        wr en=%b addr=%0d data=%h ack=%b req=%b far_rst_n=%b",
                     front_wr_en, front_wr_addr, front_wr_data,
                     front_wr_ack, clear_req_valid, far_rst_n);
            errors = errors + 1;
            if (errors >= 10) begin
                $display("TEST FAILED (%0d errors, aborted)", errors);
                $fatal(1, "TEST FAILED");
            end
        end
    endtask

    task model_zero_range;
        input [ADDR_W-1:0] b;
        input [LEN_W-1:0]  l;
        integer k;
        integer idx;
        begin
            for (k = 0; k < l; k = k + 1) begin
                idx = (b + k) % DEPTH;
                m_mem[idx] = {DATA_W{1'b0}};
                m_rdy[idx] = 1'b0;
            end
        end
    endtask

    function [DATA_W-1:0] model_read;
        input [ADDR_W-1:0] a;
        begin
            model_read = m_rdy[a] ? m_mem[a] : {DATA_W{1'b0}};
        end
    endfunction

    // One clock cycle.
    task do_cycle;
        input               rd_en;
        input [ADDR_W-1:0]  rd_a;
        input               wr_en;
        input [ADDR_W-1:0]  wr_a;
        input [DATA_W-1:0]  wr_d;
        begin
            @(negedge clk);
            cycle = cycle + 1;

            front_rd_en   = rd_en;
            front_rd_addr = rd_a;
            front_wr_en   = wr_en;
            front_wr_addr = wr_a;
            front_wr_data = wr_d;
            #1;

            // Expected acceptance from the protocol, not from the DUT.
            m_ack_expected[0] = clear_req_valid[0] & far_rst_n &
                                ~m_seen[0] & ~m_act[0];
            m_ack_expected[1] = clear_req_valid[1] & far_rst_n &
                                ~m_seen[1] & ~m_act[1];

            // Contract order: the front write is ordered before the clear.
            if (wr_en) begin
                m_mem[wr_a] = wr_d;
                m_rdy[wr_a] = 1'b1;
            end
            if (m_ack_expected[0])
                model_zero_range(clear_req_base0, clear_req_len0);
            if (m_ack_expected[1])
                model_zero_range(clear_req_base1, clear_req_len1);

            if (rd_en) begin
                exp_v = 1'b1;
                exp_d = model_read(rd_a);
            end else begin
                exp_v = 1'b0;
                exp_d = {DATA_W{1'b0}};
            end

            // Ack must match the protocol expectation in this cycle.
            checks = checks + 1;
            if (clear_req_ack !== m_ack_expected) begin
                $display("ERROR at cycle %0d: ack exp=%b got=%b (req=%b far_rst_n=%b busy=%b)",
                         cycle, m_ack_expected, clear_req_ack,
                         clear_req_valid, far_rst_n, clear_busy);
                errors = errors + 1;
            end

            // Update expected handshake bookkeeping.
            if (m_ack_expected[0]) begin
                m_seen[0] = 1'b1;
                m_act[0]  = 1'b1;
                m_accepts[0] = m_accepts[0] + 1;
            end else if (!clear_req_valid[0]) begin
                m_seen[0] = 1'b0;
            end
            if (m_ack_expected[1]) begin
                m_seen[1] = 1'b1;
                m_act[1]  = 1'b1;
                m_accepts[1] = m_accepts[1] + 1;
            end else if (!clear_req_valid[1]) begin
                m_seen[1] = 1'b0;
            end

            @(posedge clk);
            #1;

            checks = checks + 1;
            if (front_wr_ack !== front_wr_en)
                fail("front_wr_ack must follow front_wr_en");

            checks = checks + 1;
            if (front_rd_valid !== exp_v)
                fail("read valid mismatch");
            else if (exp_v && (front_rd_data !== exp_d))
                fail("read data mismatch");

            // A done pulse ends the expected active state.
            if (clear_done[0]) begin
                done_pulses[0] = done_pulses[0] + 1;
                m_act[0] = 1'b0;
            end
            if (clear_done[1]) begin
                done_pulses[1] = done_pulses[1] + 1;
                m_act[1] = 1'b0;
            end

            checks = checks + 1;
            if (clear_busy !== {m_act[1], m_act[0]}) begin
                $display("ERROR at cycle %0d: busy exp=%b got=%b (done=%b)",
                         cycle, {m_act[1], m_act[0]}, clear_busy, clear_done);
                errors = errors + 1;
            end
        end
    endtask

    // Background traffic on the disjoint tail segment [40..63]:
    // one read and one write every cycle, never stalling.
    task bg;
        input integer n;
        integer k;
        reg [ADDR_W-1:0] ra;
        reg [ADDR_W-1:0] wa;
        begin
            for (k = 0; k < n; k = k + 1) begin
                ra = 40 + (bg_cyc % 24);
                wa = 40 + ((bg_cyc + 11) % 24);
                do_cycle(1'b1, ra, 1'b1, wa,
                         16'hB000 + bg_cyc[15:0]);
                bg_cyc = bg_cyc + 1;
            end
        end
    endtask

    // Same, but confined to 40..47 so ranges placed in 48..59 stay untouched.
    task bg_narrow;
        input integer n;
        integer k;
        reg [ADDR_W-1:0] ra;
        reg [ADDR_W-1:0] wa;
        begin
            for (k = 0; k < n; k = k + 1) begin
                ra = 40 + (bg_cyc % 8);
                wa = 40 + ((bg_cyc + 3) % 8);
                do_cycle(1'b1, ra, 1'b1, wa,
                         16'hC000 + bg_cyc[15:0]);
                bg_cyc = bg_cyc + 1;
            end
        end
    endtask

    // Run background traffic until the clear engine is idle.
    task bg_until_idle;
        input integer max_cycles;
        integer k;
        begin
            k = 0;
            while ((clear_busy != 2'b00) && (k < max_cycles)) begin
                bg(1);
                k = k + 1;
            end
        end
    endtask

    // Run background traffic until both done counters reach the given
    // absolute values (done_pulses is monotonic, never reset).
    task bg_until_counts;
        input integer n0;
        input integer n1;
        input integer max_cycles;
        integer k;
        begin
            k = 0;
            while (((done_pulses[0] < n0) || (done_pulses[1] < n1)) &&
                   (k < max_cycles)) begin
                bg(1);
                k = k + 1;
            end
            if (k >= max_cycles) begin
                $display("ERROR: timeout waiting for clear_done (pulses=%0d,%0d want>=%0d,%0d)",
                         done_pulses[0], done_pulses[1], n0, n1);
                errors = errors + 1;
            end
        end
    endtask

    // Same, scanning-only narrow background segment 40..47.
    task bg_narrow_until_counts;
        input integer n0;
        input integer n1;
        input integer max_cycles;
        integer k;
        begin
            k = 0;
            while (((done_pulses[0] < n0) || (done_pulses[1] < n1)) &&
                   (k < max_cycles)) begin
                bg_narrow(1);
                k = k + 1;
            end
            if (k >= max_cycles) begin
                $display("ERROR: timeout waiting for clear_done (narrow)");
                errors = errors + 1;
            end
        end
    endtask

    // Read one address and compare against an explicit value (the model has
    // already been checked inside do_cycle; this is a second, readable check).
    task expect_read;
        input [ADDR_W-1:0]  a;
        input [DATA_W-1:0]  want;
        begin
            do_cycle(1'b1, a, 1'b0, a, {DATA_W{1'b0}});
            checks = checks + 1;
            if (front_rd_data !== want) begin
                $display("ERROR at cycle %0d: read addr %0d expected %h got %h",
                         cycle, a, want, front_rd_data);
                errors = errors + 1;
            end
        end
    endtask

    integer i;

    // ------------------------------------------------------------------
    // Stimulus
    // ------------------------------------------------------------------
    initial begin
        $dumpfile("sim/tb_clear_bus_front.vcd");
        $dumpvars(0, tb_clear_bus_front);

        checks = 0; errors = 0; cycle = 0; bg_cyc = 0;
        done_pulses[0] = 0; done_pulses[1] = 0;
        m_act[0] = 0; m_act[1] = 0;
        m_seen[0] = 0; m_seen[1] = 0;
        m_accepts[0] = 0; m_accepts[1] = 0;
        m_ack_expected = 2'b00;

        rst_n           = 1'b0;
        far_rst_n       = 1'b1;
        front_rd_en     = 1'b0;
        front_rd_addr   = {ADDR_W{1'b0}};
        front_wr_en     = 1'b0;
        front_wr_addr   = {ADDR_W{1'b0}};
        front_wr_data   = {DATA_W{1'b0}};
        clear_req_valid = 2'b00;
        clear_req_base0 = {ADDR_W{1'b0}};
        clear_req_base1 = {ADDR_W{1'b0}};
        clear_req_len0  = {LEN_W{1'b0}};
        clear_req_len1  = {LEN_W{1'b0}};

        repeat (5) begin
            @(negedge clk);
            cycle = cycle + 1;
        end
        @(negedge clk);
        rst_n = 1'b1;
        @(posedge clk); #1;

        // --------------------------------------------------------------
        // P1: RAM init via the front write port.
        // --------------------------------------------------------------
        $display("[%0t] P1: RAM init via front write port", $time);
        for (i = 0; i < DEPTH; i = i + 1)
            do_cycle(1'b0, {ADDR_W{1'b0}}, 1'b1, i[ADDR_W-1:0],
                     16'hA000 + i[15:0]);
        expect_read(6'd0,  16'hA000);
        expect_read(6'd8,  16'hA008);
        expect_read(6'd20, 16'hA014);
        expect_read(6'd63, 16'hA03F);

        // --------------------------------------------------------------
        // P2: two overlapping ranges, valid held high.
        // --------------------------------------------------------------
        $display("[%0t] P2: overlapping ranges 8..23 and 16..31", $time);
        clear_req_base0 = 6'd8;
        clear_req_len0  = 7'd16;
        clear_req_base1 = 6'd16;
        clear_req_len1  = 7'd16;

        // Accept ch0.  Same-cycle write+read to 10 (inside the new range):
        // write ordered first, clear wins -> 0.
        clear_req_valid = 2'b01;
        do_cycle(1'b1, 6'd10, 1'b1, 6'd10, 16'hDEAD);
        checks = checks + 1;
        if (front_rd_data !== 16'h0000) begin
            $display("ERROR: same-cycle write+clear read %h, expected 0", front_rd_data);
            errors = errors + 1;
        end
        // Same-cycle write+read outside the range -> written value.
        do_cycle(1'b1, 6'd45, 1'b1, 6'd45, 16'hC0DE);
        checks = checks + 1;
        if (front_rd_data !== 16'hC0DE) begin
            $display("ERROR: same-cycle outside write read %h, expected C0DE",
                     front_rd_data);
            errors = errors + 1;
        end
        // Hold valid three more cycles: no second ack.
        bg(3);
        clear_req_valid[0] = 1'b0;
        checks = checks + 1;
        if (m_accepts[0] != 1) begin
            $display("ERROR: ch0 accepted %0d times, expected 1", m_accepts[0]);
            errors = errors + 1;
        end

        // Accept ch1 while ch0 is still scanning. Same-cycle write+read to
        // the overlap address 20 -> 0.
        bg(2);
        clear_req_valid[1] = 1'b1;
        do_cycle(1'b1, 6'd20, 1'b1, 6'd20, 16'hBEEF);
        checks = checks + 1;
        if (front_rd_data !== 16'h0000) begin
            $display("ERROR: ch1 accept-cycle write+clear read %h, expected 0",
                     front_rd_data);
            errors = errors + 1;
        end
        bg(2);
        clear_req_valid[1] = 1'b0;
        checks = checks + 1;
        if (m_accepts[1] != 1) begin
            $display("ERROR: ch1 accepted %0d times, expected 1", m_accepts[1]);
            errors = errors + 1;
        end

        // --------------------------------------------------------------
        // P3: write the junction address before the scan gets there.
        // --------------------------------------------------------------
        $display("[%0t] P3: pre-scan write W1=1111 to addr 20", $time);
        // Both ranges start at or below 20, so "cursor offset < 4" on ch1
        // and "< 12" on ch0 means address 20 has not been scan-written yet.
        @(negedge clk);
        checks = checks + 1;
        if ((dut.cursor1[2:0] >= 3'd4) && dut.active1) begin
            $display("ERROR: ch1 scan already reached addr 20 before W1 (cursor=%0d)",
                     dut.cursor1);
            errors = errors + 1;
        end
        checks = checks + 1;
        if ((dut.cursor0 >= 7'd12) && dut.active0) begin
            $display("ERROR: ch0 scan already reached addr 20 before W1 (cursor=%0d)",
                     dut.cursor0);
            errors = errors + 1;
        end
        @(posedge clk); #1;
        do_cycle(1'b1, 6'd20, 1'b1, 6'd20, 16'h1111);
        checks = checks + 1;
        if (front_rd_data !== 16'h1111) begin
            $display("ERROR: immediate read of W1 got %h", front_rd_data);
            errors = errors + 1;
        end

        // Same-cycle write+read inside an already-active range must bypass
        // and return the written data (the write is newer than the range).
        do_cycle(1'b1, 6'd30, 1'b1, 6'd30, 16'h5A5A);
        checks = checks + 1;
        if (front_rd_data !== 16'h5A5A) begin
            $display("ERROR: same-cycle write inside active range read %h, expected 5A5A",
                     front_rd_data);
            errors = errors + 1;
        end

        // --------------------------------------------------------------
        // P4: background throughput until both scans finish.
        // --------------------------------------------------------------
        $display("[%0t] P4: background traffic until both scans done", $time);
        bg_until_counts(1, 1, 200);
        checks = checks + 1;
        if ((done_pulses[0] != 1) || (done_pulses[1] != 1)) begin
            $display("ERROR: expected one done per channel, got %0d,%0d",
                     done_pulses[0], done_pulses[1]);
            errors = errors + 1;
        end
        checks = checks + 1;
        if (clear_busy !== 2'b00) begin
            $display("ERROR: channels still busy after done");
            errors = errors + 1;
        end

        // --------------------------------------------------------------
        // P5: post-scan checks.
        // --------------------------------------------------------------
        $display("[%0t] P5: post-scan reads", $time);
        expect_read(6'd20, 16'h1111);   // scan must not clobber W1
        expect_read(6'd9,  16'h0000);   // scanned and never rewritten
        expect_read(6'd30, 16'h5A5A);   // written inside the active range
        expect_read(6'd12, 16'h0000);   // range 0 only, never rewritten
        expect_read(6'd24, 16'h0000);   // range 1 only, never rewritten
        do_cycle(1'b1, 6'd20, 1'b1, 6'd20, 16'h2222);
        checks = checks + 1;
        if (front_rd_data !== 16'h2222) begin
            $display("ERROR: read of post-scan write got %h", front_rd_data);
            errors = errors + 1;
        end
        bg(4);
        expect_read(6'd20, 16'h2222);

        // --------------------------------------------------------------
        // P6: mid-scan far_rst_n.
        // --------------------------------------------------------------
        $display("[%0t] P6: mid-scan far_rst_n", $time);
        clear_req_base0 = 6'd32;
        clear_req_len0  = 7'd8;    // 32..39, disjoint from bg 40..63
        clear_req_base1 = 6'd0;
        clear_req_len1  = 7'd8;    // 0..7, held during reset

        clear_req_valid = 2'b01;
        do_cycle(1'b1, 6'd34, 1'b0, 6'd34, 16'h0000);
        checks = checks + 1;
        if (front_rd_data !== 16'h0000) begin
            $display("ERROR: range 32..39 not zero on accept");
            errors = errors + 1;
        end
        clear_req_valid[0] = 1'b0;
        bg(2);

        // Snapshot completion counters so we can prove nothing finished
        // during the reset window (counters are monotonic across phases).
        d0_before = done_pulses[0];
        d1_before = done_pulses[1];
        // Assert far-side reset mid-scan; hold a new request on channel 1.
        clear_req_valid[1] = 1'b1;
        far_rst_n = 1'b0;
        bg(4);
        checks = checks + 1;
        if (clear_req_ack !== 2'b00) begin
            $display("ERROR: request accepted while far_rst_n low");
            errors = errors + 1;
        end
        checks = checks + 1;
        if (clear_busy[1]) begin
            $display("ERROR: channel 1 became busy during far-side reset");
            errors = errors + 1;
        end
        checks = checks + 1;
        if ((done_pulses[0] != d0_before) || (done_pulses[1] != d1_before)) begin
            $display("ERROR: a scan finished while far_rst_n was low (done delta=%0d,%0d)",
                     done_pulses[0] - d0_before, done_pulses[1] - d1_before);
            errors = errors + 1;
        end
        checks = checks + 1;
        if (clear_busy[0] !== 1'b1) begin
            $display("ERROR: far_rst_n low stopped the committed scan (busy=%b)",
                     clear_busy);
            errors = errors + 1;
        end
        // Already-accepted range stays zero during reset.
        expect_read(6'd32, 16'h0000);
        expect_read(6'd39, 16'h0000);

        // A front write during far-side reset is a normal front-side write:
        // it must be readable and must survive the interrupted scan when it
        // resumes. Address 36 has not been scanned yet (cursor is small).
        do_cycle(1'b1, 6'd36, 1'b1, 6'd36, 16'h4444);
        checks = checks + 1;
        if (front_rd_data !== 16'h4444) begin
            $display("ERROR: write during far reset not readable, got %h",
                     front_rd_data);
            errors = errors + 1;
        end

        // Release far-side reset. The held request is accepted exactly once
        // and the interrupted scan keeps running.
        far_rst_n = 1'b1;
        checks = checks + 1;
        if (m_accepts[1] != 1) begin
            $display("ERROR: ch1 accepted %0d times before reset release", m_accepts[1]);
            errors = errors + 1;
        end
        // Run one background cycle so the acceptance edge is sampled.
        bg(1);
        checks = checks + 1;
        if (m_accepts[1] != 2) begin
            $display("ERROR: held request accepted %0d times total, expected 2",
                     m_accepts[1]);
            errors = errors + 1;
        end
        clear_req_valid[1] = 1'b0;

        // The reset must not have cancelled the ch0 scan.
        bg_until_counts(2, 2, 100);
        checks = checks + 1;
        if (done_pulses[0] != 2 || done_pulses[1] != 2) begin
            $display("ERROR: post-reset scans did not finish (done=%0d,%0d)",
                     done_pulses[0], done_pulses[1]);
            errors = errors + 1;
        end
        expect_read(6'd32, 16'h0000);
        expect_read(6'd35, 16'h0000);
        expect_read(6'd36, 16'h4444);   // written during far reset, survived scan
        expect_read(6'd0,  16'h0000);
        expect_read(6'd7,  16'h0000);
        expect_read(6'd20, 16'h2222);   // untouched by later clears

        // Re-writing a cleared word must survive (range no longer active).
        do_cycle(1'b1, 6'd33, 1'b1, 6'd33, 16'h3333);
        checks = checks + 1;
        if (front_rd_data !== 16'h3333) begin
            $display("ERROR: write after clear not readable");
            errors = errors + 1;
        end
        expect_read(6'd33, 16'h3333);

        // --------------------------------------------------------------
        // P7: both channels accepted in the same cycle.
        // The narrow background segment 40..47 keeps 48..59 untouched.
        // --------------------------------------------------------------
        $display("[%0t] P7: simultaneous accept on both channels", $time);
        clear_req_base0 = 6'd48;
        clear_req_len0  = 7'd4;    // 48..51
        clear_req_base1 = 6'd56;
        clear_req_len1  = 7'd4;    // 56..59
        clear_req_valid = 2'b11;
        bg_narrow(1);
        clear_req_valid = 2'b00;
        checks = checks + 1;
        if (m_accepts[0] != 3 || m_accepts[1] != 3) begin
            $display("ERROR: simultaneous accept counts %0d,%0d expected 3,3",
                     m_accepts[0], m_accepts[1]);
            errors = errors + 1;
        end
        checks = checks + 1;
        if (clear_busy !== 2'b11) begin
            $display("ERROR: both channels should be busy, saw %b", clear_busy);
            errors = errors + 1;
        end
        bg_narrow(2);
        expect_read(6'd48, 16'h0000);
        expect_read(6'd51, 16'h0000);
        expect_read(6'd56, 16'h0000);
        bg_narrow_until_counts(3, 3, 50);
        checks = checks + 1;
        if (done_pulses[0] != 3 || done_pulses[1] != 3) begin
            $display("ERROR: simultaneous ranges did not finish (done=%0d,%0d)",
                     done_pulses[0], done_pulses[1]);
            errors = errors + 1;
        end
        expect_read(6'd48, 16'h0000);
        expect_read(6'd59, 16'h0000);

        // --------------------------------------------------------------
        // P8: three overlapping ranges submitted back to back, one at a time.
        //     Range 0 is accepted first and scans 4..15; range 1 is accepted
        //     while range 0 is mid-scan (disjoint and below it), so both
        //     rounds round-robin; then range 2 overlaps the junction.
        // --------------------------------------------------------------
        $display("[%0t] P8: overlapping back-to-back ranges", $time);
        clear_req_base0 = 6'd4;
        clear_req_len0  = 7'd12;   // 4..15
        clear_req_valid = 2'b01;
        bg_narrow(1);
        clear_req_valid[0] = 1'b0;
        clear_req_base1 = 6'd12;
        clear_req_len1  = 7'd12;   // 12..23, overlaps 12..15
        clear_req_valid[1] = 1'b1;
        bg_narrow(1);
        clear_req_valid[1] = 1'b0;

        // Write address 14 (in the overlap) while both scans are mid-flight
        // but before either reaches it (cursors are small).
        do_cycle(1'b1, 6'd14, 1'b1, 6'd14, 16'h6C6C);
        checks = checks + 1;
        if (front_rd_data !== 16'h6C6C) begin
            $display("ERROR: overlap write during clear read %h, expected 6C6C",
                     front_rd_data);
            errors = errors + 1;
        end

        bg_narrow_until_counts(4, 4, 100);
        checks = checks + 1;
        if (done_pulses[0] != 4 || done_pulses[1] != 4) begin
            $display("ERROR: back-to-back ranges did not finish (done=%0d,%0d)",
                     done_pulses[0], done_pulses[1]);
            errors = errors + 1;
        end
        // The write inside the overlap must have survived both scans.
        expect_read(6'd14, 16'h6C6C);
        expect_read(6'd4,  16'h0000);
        expect_read(6'd23, 16'h0000);
        expect_read(6'd11, 16'h0000);

        // --------------------------------------------------------------
        // P9: wrapping range 60..63 + 0..3 (base+len crosses the top).
        // --------------------------------------------------------------
        $display("[%0t] P9: wrapping range base 60 len 8", $time);
        // Put known nonzero data into the wrapped tail 0..3 (cleared earlier)
        // so the immediate-visibility check is meaningful.
        for (i = 0; i < 4; i = i + 1)
            do_cycle(1'b0, {ADDR_W{1'b0}}, 1'b1, i[ADDR_W-1:0], 16'hE0E0 + i);
        expect_read(6'd3, 16'hE0E3);
        clear_req_base0 = 6'd60;
        clear_req_len0  = 7'd8;
        clear_req_valid = 2'b01;
        bg_narrow(1);                       // leave valid high across a cycle
        clear_req_valid[0] = 1'b0;
        checks = checks + 1;
        if (m_accepts[0] != 5) begin
            $display("ERROR: wrapping request accepted %0d times, expected 5",
                     m_accepts[0]);
            errors = errors + 1;
        end
        // Immediate visibility at both ends of the wrap. Address 3 is the
        // last word of the range and is scanned only at cursor 7, so it is
        // still untouched when read here: the mask alone must hide it.
        checks = checks + 1;
        if (dut.cursor0 >= 7'd7) begin
            $display("ERROR: scan already reached addr 3 before the wrap read (cursor=%0d)",
                     dut.cursor0);
            errors = errors + 1;
        end
        expect_read(6'd3,  16'h0000);
        expect_read(6'd60, 16'h0000);
        expect_read(6'd2,  16'h0000);
        // Write below the wrap before the scan reaches it.
        do_cycle(1'b1, 6'd1, 1'b1, 6'd1, 16'h7777);
        checks = checks + 1;
        if (front_rd_data !== 16'h7777) begin
            $display("ERROR: write inside wrapping range read %h", front_rd_data);
            errors = errors + 1;
        end
        bg_narrow_until_counts(5, 4, 60);
        checks = checks + 1;
        if (done_pulses[0] != 5) begin
            $display("ERROR: wrapping range did not finish (done=%0d)", done_pulses[0]);
            errors = errors + 1;
        end
        expect_read(6'd1,  16'h7777);   // survived the scan
        expect_read(6'd60, 16'h0000);
        expect_read(6'd63, 16'h0000);
        expect_read(6'd0,  16'h0000);
        expect_read(6'd3,  16'h0000);

        // --------------------------------------------------------------
        // P10: request for a busy channel, held across the done edge, is
        //      accepted in the same cycle the old scan finishes.
        // --------------------------------------------------------------
        $display("[%0t] P10: pending request on a busy channel", $time);
        clear_req_base0 = 6'd40;
        clear_req_len0  = 7'd2;    // 40,41 - ch0 busy for two grants
        clear_req_valid = 2'b01;
        bg_narrow(1);
        checks = checks + 1;
        if (m_accepts[0] != 6) begin
            $display("ERROR: P10 first range accepted %0d times, expected 6", m_accepts[0]);
            errors = errors + 1;
        end
        clear_req_valid[0] = 1'b0;
        bg_narrow(1);                   // one clock edge with valid low: distinct request
        // Present the next request while ch0 is still busy.
        clear_req_base0 = 6'd42;
        clear_req_len0  = 7'd2;    // 42,43
        clear_req_valid[0] = 1'b1;
        bg_narrow(3);
        // It must be accepted exactly once; the old range must have finished.
        checks = checks + 1;
        if (m_accepts[0] != 7) begin
            $display("ERROR: pending request accepted %0d times total, expected 7",
                     m_accepts[0]);
            errors = errors + 1;
        end
        checks = checks + 1;
        if (done_pulses[0] != 6) begin
            $display("ERROR: P10 expected 6 ch0 completions, got %0d", done_pulses[0]);
            errors = errors + 1;
        end
        clear_req_valid[0] = 1'b0;
        bg_narrow_until_counts(7, 4, 40);
        checks = checks + 1;
        if (done_pulses[0] != 7) begin
            $display("ERROR: P10 second range did not finish (done=%0d)", done_pulses[0]);
            errors = errors + 1;
        end
        expect_read(6'd42, 16'h0000);
        expect_read(6'd43, 16'h0000);
        // Addresses 40..41 belong to the background stream; the model has
        // been checking them every cycle and they were rewritten after the
        // clear, so only the second range is checked here.

        // --------------------------------------------------------------
        // Summary
        // --------------------------------------------------------------
        if (errors == 0) begin
            $display("TEST PASSED: %0d checks, %0d cycles", checks, cycle);
            $finish;
        end else begin
            $display("TEST FAILED: %0d errors out of %0d checks", errors, checks);
            $fatal(1, "TEST FAILED");
        end
    end

    initial begin
        #200000;
        $fatal(1, "TEST FAILED: watchdog timeout");
    end

endmodule
