// -----------------------------------------------------------------------------
// clear_bus_front.v
//
// Front-side memory port with background regional clear (bulk zero) support.
//
// ---------------------------------------------------------------------------
// Near side (front end)
// ---------------------------------------------------------------------------
//   * One read per cycle, result registered and returned the next cycle.
//     Reads are never stalled by the clear engine.
//   * One write per cycle, acknowledged in the request cycle.
//   * Read-during-write to the same address is bypassed: the read returns the
//     incoming write data.
//
// ---------------------------------------------------------------------------
// Far side (clear engine)
// ---------------------------------------------------------------------------
//   * Two independent request channels (at most two clear ranges in flight).
//     A request is accepted when its valid is high, far_rst_n is high, the
//     channel is not busy, and the same valid assertion has not already been
//     accepted. Acceptance is acknowledged in the same cycle (clear_req_ack).
//     Hold valid until you see the ack; a held valid is never accepted twice.
//   * As soon as a request is accepted every address in [base, base+len) reads
//     as zero, whether or not the background scan has reached it yet.
//   * Ordering rule: if a front write and a clear request are accepted in the
//     same cycle, the write is ordered BEFORE the clear, so the address reads
//     zero afterwards.
//   * A write accepted after a clear request is always readable: the scan
//     skips any word whose per-word epoch tag is not older than the range
//     epoch.
//   * far_rst_n low blocks acceptance of new requests and holds
//     clear_req_ack at zero. It does not touch committed ranges, epochs,
//     scan state or front writes: ranges that were already accepted stay
//     effective and their scans keep running.
//   * clear_done[i] is a one-cycle pulse when the scan of channel i reaches the
//     end of its range. A new request may be accepted on that channel in the
//     same cycle the pulse is high; done then refers to the finished range and
//     the ack to the new one.
//
// ---------------------------------------------------------------------------
// Storage / bandwidth
// ---------------------------------------------------------------------------
//   * Exactly one data RAM array. It has one read port (front end) and two
//     write ports: the front write port and the clear-scan write port. There is
//     no duplicated data copy.
//   * Because front reads and front writes own dedicated ports, traffic that
//     does not overlap a cleared range keeps getting one read and one write
//     every cycle for the whole duration of a clear.
//   * Per-word epoch tags are metadata (not a second data copy). A word reads
//     as zero while it lies in an accepted range and its tag is older than that
//     range's accept epoch. Tags are reset to 0 by rst_n; epoch_reg starts at
//     0 and increments on every acceptance, so the first range always masks
//     the reset state.
//
// The epoch field is TAG_W bits wide, i.e. up to 2**TAG_W - 1 accepted
// requests between resets. Size it for the expected request rate.
//
// No latches: every combinational block assigns all of its outputs and is
// fully specified.
// -----------------------------------------------------------------------------

module clear_bus_front #(
    parameter ADDR_W = 6,
    parameter DATA_W = 16,
    parameter TAG_W  = 8,
    parameter LEN_W  = ADDR_W + 1
) (
    input  wire                 clk,
    input  wire                 rst_n,

    // Front-end read port: front_rd_data is valid one cycle after front_rd_en.
    input  wire                 front_rd_en,
    input  wire [ADDR_W-1:0]    front_rd_addr,
    output reg                  front_rd_valid,
    output reg  [DATA_W-1:0]    front_rd_data,

    // Front-end write port: always accepted, acknowledged in the same cycle.
    input  wire                 front_wr_en,
    input  wire [ADDR_W-1:0]    front_wr_addr,
    input  wire [DATA_W-1:0]    front_wr_data,
    output wire                 front_wr_ack,

    // Far-side clear requests (two channels).
    input  wire [1:0]           clear_req_valid,
    input  wire [ADDR_W-1:0]    clear_req_base0,
    input  wire [ADDR_W-1:0]    clear_req_base1,
    input  wire [LEN_W-1:0]     clear_req_len0,
    input  wire [LEN_W-1:0]     clear_req_len1,
    output wire [1:0]           clear_req_ack,
    output wire [1:0]           clear_done,
    output wire [1:0]           clear_busy,

    // Far-side reset: must not revoke ranges that are already accepted.
    input  wire                 far_rst_n
);

    localparam DEPTH = (1 << ADDR_W);

    // ------------------------------------------------------------------
    // Single data RAM (one array) and per-word write-epoch metadata.
    // ------------------------------------------------------------------
    reg [DATA_W-1:0] mem [0:DEPTH-1];   // no reset: written before use
    reg [TAG_W-1:0]  tag [0:DEPTH-1];   // reset to 0

    // Clear channel state.
    reg                  active0, active1;
    reg [ADDR_W-1:0]     base0, base1;
    reg [LEN_W-1:0]      len0, len1;
    reg [LEN_W-1:0]      cursor0, cursor1;
    reg [TAG_W-1:0]      epoch0, epoch1;
    reg                  seen0, seen1;      // de-bounce a level-held valid
    reg                  done0, done1;

    reg [TAG_W-1:0]      epoch_reg;         // current front-write epoch
    reg                  rr;                // scan round-robin priority

    // ------------------------------------------------------------------
    // Request acceptance
    // ------------------------------------------------------------------
    wire accept0 = clear_req_valid[0] & far_rst_n & ~seen0 & ~active0;
    wire accept1 = clear_req_valid[1] & far_rst_n & ~seen1 & ~active1;

    wire [TAG_W-1:0] epoch_plus1 = epoch_reg + {{(TAG_W-1){1'b0}}, 1'b1};
    wire [TAG_W-1:0] epoch_plus2 = epoch_reg + {{(TAG_W-2){1'b0}}, 2'd2};
    wire [TAG_W-1:0] epoch0_new  = epoch_plus1;
    wire [TAG_W-1:0] epoch1_new  = accept0 ? epoch_plus2 : epoch_plus1;

    assign front_wr_ack  = front_wr_en;
    assign clear_req_ack = {accept1, accept0};
    assign clear_done    = {done1, done0};
    assign clear_busy    = {active1, active0};

    // ------------------------------------------------------------------
    // Range test. The offset is computed modulo 2**ADDR_W (the scan
    // addresses wrap the same way), then zero-extended:
    //   a is in [b, b+l)  <=>  ((a-b) mod 2**ADDR_W) < l.
    // ------------------------------------------------------------------
    function automatic in_range;
        input [ADDR_W-1:0] a;
        input [ADDR_W-1:0] b;
        input [LEN_W-1:0]  l;
        reg   [ADDR_W-1:0] d;
        reg   [LEN_W-1:0]  off;
        begin
            d        = a - b;
            off      = {{(LEN_W-ADDR_W){1'b0}}, d};
            in_range = (off < l);
        end
    endfunction

    // ------------------------------------------------------------------
    // Scan engine (one address per cycle, shared by both channels).
    // ------------------------------------------------------------------
    wire [ADDR_W-1:0] scan_addr0 = base0 + cursor0[ADDR_W-1:0];
    wire [ADDR_W-1:0] scan_addr1 = base1 + cursor1[ADDR_W-1:0];

    wire elig0 = active0 & (cursor0 < len0);
    wire elig1 = active1 & (cursor1 < len1);

    wire grant0, grant1;
    assign grant0 = elig0 & (~elig1 | ~rr);
    assign grant1 = elig1 & (~elig0 |  rr);

    // A word whose tag is not older than the range epoch was written after the
    // range was accepted and must not be overwritten by the scan.
    wire skip0 = (tag[scan_addr0] >= epoch0);
    wire skip1 = (tag[scan_addr1] >= epoch1);

    wire               scan_wr   = (grant0 & ~skip0) | (grant1 & ~skip1);
    wire [ADDR_W-1:0]  scan_addr = grant0 ? scan_addr0 : scan_addr1;
    wire [TAG_W-1:0]   scan_tag  = grant0 ? epoch0 : epoch1;

    wire [LEN_W-1:0]   cursor0_next = cursor0 + {{(LEN_W-1){1'b0}}, 1'b1};
    wire [LEN_W-1:0]   cursor1_next = cursor1 + {{(LEN_W-1){1'b0}}, 1'b1};

    // ------------------------------------------------------------------
    // Front read masking.
    //
    // A read issued in cycle T returns zero if its address lies in a range
    // that is effective at edge T, including a range accepted in T.
    //
    // For ranges that are already effective, a same-cycle front write to the
    // read address is newer than every accepted epoch, so it is never masked;
    // it is handled by the write bypass below.
    //
    // For ranges accepted in T, the same-cycle write is ordered BEFORE the
    // clear, so the clear still wins and the read returns zero.
    // ------------------------------------------------------------------
    reg               rd_mask;
    wire              wr_hits_rd = front_wr_en && (front_wr_addr == front_rd_addr);

    always @(*) begin
        rd_mask = 1'b0;
        if (active0 && ~wr_hits_rd && in_range(front_rd_addr, base0, len0) &&
            (tag[front_rd_addr] < epoch0))
            rd_mask = 1'b1;
        if (active1 && ~wr_hits_rd && in_range(front_rd_addr, base1, len1) &&
            (tag[front_rd_addr] < epoch1))
            rd_mask = 1'b1;
        if (accept0 && in_range(front_rd_addr, clear_req_base0, clear_req_len0))
            rd_mask = 1'b1;
        if (accept1 && in_range(front_rd_addr, clear_req_base1, clear_req_len1))
            rd_mask = 1'b1;
    end

    // ------------------------------------------------------------------
    // The single data RAM:
    //   - read port dedicated to the front end (registered output),
    //   - scan write port,
    //   - front write port (takes priority on an address collision).
    // Every statement is unconditional-ish inside one clocked block, so this
    // maps to registers/RAM with write enables, never to latches.
    // ------------------------------------------------------------------
    always @(posedge clk) begin
        if (scan_wr)
            mem[scan_addr] <= {DATA_W{1'b0}};
        if (front_wr_en)
            mem[front_wr_addr] <= front_wr_data;

        front_rd_valid <= front_rd_en;
        if (front_rd_en) begin
            if (rd_mask)
                front_rd_data <= {DATA_W{1'b0}};
            else if (front_wr_en && (front_wr_addr == front_rd_addr))
                front_rd_data <= front_wr_data;
            else
                front_rd_data <= mem[front_rd_addr];
        end
    end

    // ------------------------------------------------------------------
    // Epoch tags. Same priority as the data RAM: front write wins.
    // ------------------------------------------------------------------
    integer ti;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (ti = 0; ti < DEPTH; ti = ti + 1)
                tag[ti] <= {TAG_W{1'b0}};
        end else begin
            if (scan_wr)
                tag[scan_addr] <= scan_tag;
            if (front_wr_en)
                tag[front_wr_addr] <= epoch_reg;
        end
    end

    // ------------------------------------------------------------------
    // Control / status.
    // ------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active0   <= 1'b0;
            active1   <= 1'b0;
            base0     <= {ADDR_W{1'b0}};
            base1     <= {ADDR_W{1'b0}};
            len0      <= {LEN_W{1'b0}};
            len1      <= {LEN_W{1'b0}};
            cursor0   <= {LEN_W{1'b0}};
            cursor1   <= {LEN_W{1'b0}};
            epoch0    <= {TAG_W{1'b0}};
            epoch1    <= {TAG_W{1'b0}};
            epoch_reg <= {TAG_W{1'b0}};
            seen0     <= 1'b0;
            seen1     <= 1'b0;
            done0     <= 1'b0;
            done1     <= 1'b0;
            rr        <= 1'b0;
        end else begin
            done0 <= 1'b0;
            done1 <= 1'b0;

            if (accept0 || accept1)
                epoch_reg <= epoch_reg + {{(TAG_W-2){1'b0}}, accept1, accept0};

            // Round-robin flips when both channels want the scan slot.
            if (elig0 && elig1)
                rr <= ~rr;

            // Channel 0
            if (accept0) begin
                active0 <= 1'b1;
                base0   <= clear_req_base0;
                len0    <= clear_req_len0;
                cursor0 <= {LEN_W{1'b0}};
                epoch0  <= epoch0_new;
            end else if (active0) begin
                if (len0 == {LEN_W{1'b0}}) begin
                    active0 <= 1'b0;
                    done0   <= 1'b1;
                end else if (grant0) begin
                    cursor0 <= cursor0_next;
                    if (cursor0_next == len0) begin
                        active0 <= 1'b0;
                        done0   <= 1'b1;
                    end
                end
            end

            // Channel 1
            if (accept1) begin
                active1 <= 1'b1;
                base1   <= clear_req_base1;
                len1    <= clear_req_len1;
                cursor1 <= {LEN_W{1'b0}};
                epoch1  <= epoch1_new;
            end else if (active1) begin
                if (len1 == {LEN_W{1'b0}}) begin
                    active1 <= 1'b0;
                    done1   <= 1'b1;
                end else if (grant1) begin
                    cursor1 <= cursor1_next;
                    if (cursor1_next == len1) begin
                        active1 <= 1'b0;
                        done1   <= 1'b1;
                    end
                end
            end

            // Request handshake de-bounce: a held valid is accepted once.
            // far_rst_n is not allowed to disturb committed state, and it is
            // deliberately not used here either, so resetting the far side
            // while a handled valid is still high cannot cause a re-accept.
            if (accept0)
                seen0 <= 1'b1;
            else if (!clear_req_valid[0])
                seen0 <= 1'b0;

            if (accept1)
                seen1 <= 1'b1;
            else if (!clear_req_valid[1])
                seen1 <= 1'b0;
        end
    end

endmodule
