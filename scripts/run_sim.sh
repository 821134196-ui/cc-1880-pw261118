#!/bin/sh
# ---------------------------------------------------------------------------
# run_sim.sh - self-checking simulations (Linux/macOS)
# Runs the structured and randomized testbenches.
# ---------------------------------------------------------------------------
set -e
cd "$(dirname "$0")/.."
mkdir -p sim
iverilog -g2012 -o sim/tb.vvp rtl/clear_bus_front.v tb/tb_clear_bus_front.v
vvp sim/tb.vvp
iverilog -g2012 -o sim/tb_random.vvp rtl/clear_bus_front.v tb/tb_clear_bus_front_random.v
vvp sim/tb_random.vvp
