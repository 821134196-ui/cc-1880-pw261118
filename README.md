# Front-Side Memory Port with Regional Bulk Clear

A synthesizable front-end memory interface with a far-side bulk-clear (zero)
engine. The near side issues one read and one write per cycle; the far side
issues one or two clear requests covering address ranges. The engine zeroes the
region in the background while the front end keeps running at full rate.

## Deliverables

```
rtl/clear_bus_front.v              synthesizable RTL (single module, no latches)
tb/tb_clear_bus_front.v            self-checking structured testbench
tb/tb_clear_bus_front_random.v     deterministic randomized testbench
scripts/run_sim.bat                Windows: compile + run both simulations
scripts/run_synth.bat              Windows: Yosys synth + hard latch assertion
scripts/run_all.bat                Windows: both of the above
scripts/run_sim.sh                 Linux/macOS equivalent
scripts/run_synth.sh               Linux/macOS equivalent
```

## Interface

```
clear_bus_front #(ADDR_W, DATA_W, TAG_W, LEN_W)

  clk, rst_n                          global clock / active-low reset

  front_rd_en, front_rd_addr          read request, accepted every cycle
  front_rd_valid, front_rd_data       result, valid one cycle later
  front_wr_en, front_wr_addr/data     write request, accepted every cycle
  front_wr_ack                        write acknowledged in the request cycle

  clear_req_valid[1:0]                far-side request valid, per channel
  clear_req_base0/1, clear_req_len0/1 request range [base, base+len)
  clear_req_ack[1:0]                  accepted this cycle (one pulse)
  clear_done[1:0]                     one-cycle pulse when the scan finishes
  clear_busy[1:0]                     scan in progress
  far_rst_n                           far-side reset, does not revoke ranges
```

Defaults: `ADDR_W=6` (64 words), `DATA_W=16`, `LEN_W=7`, `TAG_W=8`.
`LEN_W` must be `ADDR_W+1`; ranges may wrap the address space.

## Semantics

1. **Immediate visibility.** Once a request is accepted (acknowledged by
   `clear_req_ack[i]` in that cycle), every address in the range reads zero,
   whether or not the background scan has reached it yet.
2. **Write ordering.** If a front write is accepted in the same cycle as a
   clear request, the write is ordered **before** the clear, so the address
   reads zero afterwards. A write accepted in any *later* cycle survives the
   scan and reads back its data.
3. **Throughput.** Front reads and writes never stall for the clear engine.
   Non-overlapping traffic gets one read and one write every cycle. The scan
   uses a spare write port on the same data array, so this holds for the whole
   clear.
4. **Storage.** There is exactly one data RAM. The per-word epoch tags are
   metadata, not a duplicate data copy. The scan skips any word whose tag is
   newer than the range's accept epoch.
5. **Two channels.** Up to two overlapping ranges are in flight at once. They
   share one scan slot in round-robin; each address is still retired once per
   cycle, so the combined scan takes the same number of cycles as the larger
   range.
6. **Far-side reset.** `far_rst_n` low blocks new request acceptance and
   suppresses `clear_req_ack`. It does **not** revoke already-accepted ranges,
   stop their scans, clear the epoch tags, or lose front writes. A request held
   through a reset is accepted exactly once after release; a level-held valid is
   never accepted twice.
7. **Request handshake.** Assert `clear_req_valid[i]` with base/len stable and
   hold it until `clear_req_ack[i]` is seen. A new request on that channel is
   accepted only after the channel is idle and the valid has been deasserted
   since the previous accept.

### Ordering proof point

Cycle T has `front_wr_en` to address A and the clear request accepted in T:

* The write is committed to the single RAM at edge T.
* The clear's effective epoch is stamped at edge T; A's tag becomes the
  *pre-accept* epoch because the same-cycle write captures the old `epoch_reg`.
* At edge T the read mask for A is computed from the *accepting* request, so a
  read issued in T returns zero. A read issued in T+1 also returns zero (tag
  older than range epoch). Read T+2, if a later write occurred, returns that
  write.

A write in cycle T+1 to A stamps A with the new epoch, which is not older than
the range epoch, so the read mask no longer hides it, and the scan's skip test
leaves it alone.

## Verification

The testbench reference model deliberately does **not** simulate the scan. It
stores, per address, the last front-written value and whether that value
supersedes the last accepted range. On each accepted request it zeroes the
whole range in the model immediately. Every cycle it compares the DUT's
registered read result, `front_wr_ack`, `clear_req_ack` and `clear_busy` against
the model. A scan that overwrites a later write therefore appears as a read
mismatch, and a range that only becomes visible after the scan passes appears as
a read mismatch on the first read after acceptance.

The RAM is initialised **through the front write port** — no external memory
initialisation attachment is read.

Covered scenarios:

| Phase | Content |
|-------|---------|
| P1 | Fill all 64 words through the front write port; read back a sample. |
| P2 | Two overlapping ranges 8..23 and 16..31. Valid held for several cycles: exactly one accept per channel. Same-cycle write+read inside the range → 0 (write-then-clear); outside → written value. |
| P3 | Write the junction address 20 *after* acceptance, *before* either scan reaches it. It must survive both scans. Also a same-cycle write+read inside an already-active range at an unscanned address → written value. |
| P4 | Background traffic, one read + one write every cycle on the disjoint tail 40..63, runs until both scans report `clear_done`. |
| P5 | Post-scan reads: junction write intact, untouched range words zero, post-scan write readable. |
| P6 | `far_rst_n` asserted mid-scan: committed range 32..39 stays zero; no acceptance while low; a write during reset survives the resumed scan; the interrupted scan still finishes; a request held through reset is accepted exactly once after release. |
| P7 | Both channels accepted in the same cycle; two disjoint ranges finish. |
| P8 | Back-to-back overlapping ranges 4..15 and 12..23; a write to the overlap address 14 before either scan reaches it survives both scans. |
| P9 | Wrapping range base 60 len 8 (60..63 + 0..3). Immediate visibility checked at address 3 before the scan gets there; a write at 1 survives. |
| P10 | Request held while its channel is busy, accepted on the `clear_done` edge of the previous range. |

The testbench also checks `front_wr_ack` and `front_rd_valid` on every cycle, so
the no-stall / one-read-one-write-per-cycle claim is verified for the entire
run, not just at sampled points. `clear_busy`, `clear_done` and `clear_req_ack`
are checked against the protocol model every cycle as well.

`tb_clear_bus_front_random.v` runs the same contract model (fixed seed, fully
reproducible) with random bases, random lengths up to `2*DEPTH` (wrapping
ranges), random reads and writes on every cycle, and random overlap rounds, then
asserts the engine drains (a stuck scan fails).

Mutation checks were used to confirm the testbenches are sensitive. All of the
following are detected by the structured testbench:

* disabling the scan skip test (the scan clobbers a later front write);
* disabling the immediate range masking (a clear is only visible once the scan
  passes — violates the accept-time visibility rule);
* masking a same-cycle front write inside an already-active range (the write is
  hidden by the clear);
* non-wrapping range subtraction (wrapping ranges mis-compare);
* `far_rst_n` revoking an already-accepted range.

## Windows commands

Install **OSS CAD Suite** (contains Yosys and Icarus Verilog) or Icarus Verilog
plus Yosys, and add them to `PATH`. Then from the project root:

```bat
scripts\run_sim.bat      :: iverilog -g2012 ... ; vvp ...  (structured + random)
scripts\run_synth.bat    :: Yosys synth + assert-no-latch
scripts\run_all.bat      :: both
```

`run_synth.bat` fails the build if any `$dlatch` / `$dlatchsr` / `$_DLATCH_*`
cell exists and runs `check -assert` after elaboration and after `synth`.

Both testbenches end with `$fatal(1, ...)` on failure, so `vvp` returns a
nonzero exit code and the `.bat`/`.sh` wrappers stop with an error. (Icarus
returns 0 for `$finish` even after printing "TEST FAILED", so the wrappers would
otherwise miss a failure.)

## Verification status on this machine

| Item | Tool | Result |
|------|------|--------|
| Structured simulation | Icarus Verilog 11.0 | **PASS** — 894 checks, 210 cycles |
| Randomized simulation | Icarus Verilog 11.0 | **PASS** — 14569 checks, 3642 cycles |
| Synthesis | Yosys 0.23 | **PASS** — 0 problems, no latch cells |
| Latch assertion | Yosys `select -assert-none` | PASS — no latch cells present |
| Verilator lint | Verilator | Not installed — not run |
| Real synthesis to a device | vendor tool | Not available — generic `synth` only |
| Windows `.bat` execution | cmd.exe | Authored, not executed here (Linux host) |

No tool was installed and no Docker/WSL was used; the Windows scripts are
provided as the requested deliverable and the same commands were validated on
the Linux host.

## Notes and limits

* `TAG_W` limits the number of accepted requests between resets to
  `2**TAG_W - 1` (default 255). Size it for the expected request rate.
* "Done" means the scan has visited the range. Because a front write after
  acceptance is intentionally *not* cleared, a word may hold a front-written
  value after `clear_done`; that is the required ordering semantics, not a
  failure.
* The design assumes one clock domain. `far_rst_n` gates acceptance
  combinationally but is not an asynchronous reset input of any flop; it must be
  synchronised to `clk` by the system if it originates in another domain. Being
  level-sensitive, it also cannot corrupt committed state between edges.
* `rst_n` resets the tag array (metadata). The data RAM itself has no reset and
  must be written before it is read; the testbench fills it through the front
  write port.
