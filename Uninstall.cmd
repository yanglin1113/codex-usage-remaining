@echo off
chcp 65001 >nul
title Usage Remaining Uninstaller
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Uninstall.ps1"
set "UNINSTALL_EXIT=%ERRORLEVEL%"
echo.
if not "%UNINSTALL_EXIT%"=="0" (
  echo Uninstallation failed. See the error above.
) else (
  echo Uninstallation completed successfully.
)
pause
exit /b %UNINSTALL_EXIT%
