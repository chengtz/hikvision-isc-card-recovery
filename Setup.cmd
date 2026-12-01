@echo off
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0Setup.ps1" %*
set "setup_result=%errorlevel%"
if not "%setup_result%"=="0" echo Setup returned error %setup_result%.
pause
exit /b %setup_result%
