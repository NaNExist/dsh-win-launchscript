@echo off
setlocal
cd /d "%~dp0"

where pwsh >nul 2>nul
if not errorlevel 1 (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-dsh.ps1"
    goto :end
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-dsh.ps1"

:end
if errorlevel 1 (
    echo.
    echo Startup failed - see the error message above.
    pause
)
