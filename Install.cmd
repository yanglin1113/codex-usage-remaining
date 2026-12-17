@echo off
chcp 65001 >nul
title Usage Remaining Installer
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install.ps1"
set "INSTALL_EXIT=%ERRORLEVEL%"
echo.
if not "%INSTALL_EXIT%"=="0" (
  echo Installation failed. See the error above.
) else (
  echo Installation completed successfully.
)
pause
exit /b %INSTALL_EXIT%
