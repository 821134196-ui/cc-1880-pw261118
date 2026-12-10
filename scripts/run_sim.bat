@echo off
rem ---------------------------------------------------------------------------
rem run_sim.bat - self-checking simulations on Windows
rem
rem Requires Icarus Verilog (iverilog + vvp) on PATH.
rem   * OSS CAD Suite / YosysHQ: https://github.com/YosysHQ/oss-cad-suite-build
rem   * or https://bleyer.org/icarus/ (install the "iverilog" package)
rem
rem Runs the structured testbench and the randomized testbench.
rem Everything is written next to this script; source is not modified.
rem
rem Usage:  run_sim.bat
rem ---------------------------------------------------------------------------
setlocal
cd /d "%~dp0.."

where iverilog >nul 2>nul
if errorlevel 1 (
    echo [ERROR] iverilog not found on PATH.
    echo         Install Icarus Verilog or OSS CAD Suite, then re-run.
    exit /b 1
)

if not exist sim mkdir sim

echo [sim] compiling structured testbench...
iverilog -g2012 -o sim\tb.vvp rtl\clear_bus_front.v tb\tb_clear_bus_front.v
if errorlevel 1 (
    echo [ERROR] compilation failed.
    exit /b 1
)
echo [sim] running structured testbench...
vvp sim\tb.vvp
if errorlevel 1 (
    echo [ERROR] structured simulation failed.
    exit /b 1
)

echo [sim] compiling randomized testbench...
iverilog -g2012 -o sim\tb_random.vvp rtl\clear_bus_front.v tb\tb_clear_bus_front_random.v
if errorlevel 1 (
    echo [ERROR] compilation failed.
    exit /b 1
)
echo [sim] running randomized testbench...
vvp sim\tb_random.vvp
if errorlevel 1 (
    echo [ERROR] randomized simulation failed.
    exit /b 1
)

echo [sim] all simulations passed.
endlocal
