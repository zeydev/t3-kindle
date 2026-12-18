@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0wizard.ps1" update
set "result=%errorlevel%"
pause
exit /b %result%
