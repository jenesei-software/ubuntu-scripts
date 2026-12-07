@echo off
chcp 65001 >nul
title Mistgate node setup
setlocal EnableExtensions

set "SCRIPT=%~dp0mistgate-node-setup.ps1"
if not exist "%SCRIPT%" (echo [ERROR] mistgate-node-setup.ps1 not found next to this file. & pause & exit /b 1)

where powershell.exe >nul 2>&1
if errorlevel 1 (echo [ERROR] Windows PowerShell 5.1 was not found. & pause & exit /b 1)

powershell.exe -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%SCRIPT%" %*
set "RC=%ERRORLEVEL%"

echo.
if "%RC%"=="0" echo [DONE] Node prepared. The env path and log are shown above.
if not "%RC%"=="0" echo [FAILED] Exit code %RC%. Read the log above.
echo.
pause
exit /b %RC%
