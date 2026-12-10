@echo off
rem ---------------------------------------------------------------------------
rem run_all.bat - simulation + synthesis in one shot (Windows)
rem ---------------------------------------------------------------------------
setlocal
cd /d "%~dp0.."

call scripts\run_sim.bat
if errorlevel 1 exit /b 1

call scripts\run_synth.bat
if errorlevel 1 exit /b 1

echo [all] simulation and synthesis passed.
endlocal
