@echo off
setlocal
REM MedVerify Safe Shutdown Script
set "SCRIPT_DIR=%~dp0"
if "%SCRIPT_DIR:~-1%"=="\" set "SCRIPT_DIR=%SCRIPT_DIR:~0,-1%"

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%\stop.ps1" %*
exit /b %ERRORLEVEL%
