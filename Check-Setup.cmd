@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0wizard.ps1" check
set "result=%errorlevel%"
pause
exit /b %result%
