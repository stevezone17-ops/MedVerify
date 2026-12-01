@echo off
setlocal
REM MedVerify Primary Windows Application Launcher
REM Resolves script directory regardless of current working directory and supports spaces/parentheses.
set "SCRIPT_DIR=%~dp0"
if "%SCRIPT_DIR:~-1%"=="\" set "SCRIPT_DIR=%SCRIPT_DIR:~0,-1%"

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%\start.ps1" %*
set "EXIT_CODE=%ERRORLEVEL%"
if not "%EXIT_CODE%"=="0" (
    echo.
    echo [MedVerify] Startup failed with exit code %EXIT_CODE%. Check "%SCRIPT_DIR%\logs\startup.log" for details.
)
exit /b %EXIT_CODE%
