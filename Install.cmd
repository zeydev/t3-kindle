@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0wizard.ps1" install
set "result=%errorlevel%"
pause
exit /b %result%
