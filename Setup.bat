@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0installer\Install-ADBRemote.ps1" -SourceDir "%~dp0." %*
if errorlevel 1 echo Installation failed.
echo.
if /i not "%ADBREMOTE_NOPAUSE%"=="1" pause
