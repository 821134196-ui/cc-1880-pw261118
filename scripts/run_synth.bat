@echo off
rem ---------------------------------------------------------------------------
rem run_synth.bat - Yosys synthesis + latch check on Windows
rem
rem Requires Yosys on PATH (OSS CAD Suite is the easiest way to get it).
rem Asserts that no latch cells exist in the generic netlist, then runs
rem synth and writes the statistics to synth\clear_bus_front.stat.
rem
rem Usage:  run_synth.bat
rem ---------------------------------------------------------------------------
setlocal
cd /d "%~dp0.."

where yosys >nul 2>nul
if errorlevel 1 (
    echo [ERROR] yosys not found on PATH.
    echo         Install OSS CAD Suite, then re-run.
    exit /b 1
)

if not exist synth mkdir synth

echo [synth] elaborating and asserting no latches...
yosys -p "read_verilog rtl/clear_bus_front.v; hierarchy -top clear_bus_front; proc; opt; check -assert; select -assert-none t:$dlatch t:$dlatchsr t:$_DLATCH_* t:$_DLATCHSR_*; synth -top clear_bus_front; check -assert; tee -o synth/clear_bus_front.stat stat"
if errorlevel 1 (
    echo [ERROR] synthesis or latch assertion failed.
    exit /b 1
)

echo [synth] done. Statistics in synth\clear_bus_front.stat
endlocal
