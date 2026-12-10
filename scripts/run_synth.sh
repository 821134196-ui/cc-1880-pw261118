#!/bin/sh
# ---------------------------------------------------------------------------
# run_synth.sh - Yosys synthesis + latch assertion (Linux/macOS)
# ---------------------------------------------------------------------------
set -e
cd "$(dirname "$0")/.."
mkdir -p synth
yosys -p "read_verilog rtl/clear_bus_front.v; hierarchy -top clear_bus_front; proc; opt; check -assert; select -assert-none t:\$dlatch t:\$dlatchsr t:\$_DLATCH_* t:\$_DLATCHSR_*; synth -top clear_bus_front; check -assert; tee -o synth/clear_bus_front.stat stat"
