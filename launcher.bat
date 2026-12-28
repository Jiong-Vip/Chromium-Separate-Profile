@echo off
rem =====================================================================
rem  Chromium fingerprint launcher - entry point
rem  ASCII only in this file. All Chinese lives in src\fingerprint.ps1.
rem  Double-click  -> interactive create/launch flow
rem  --launch "NAME" -> start an existing profile directly (used by .lnk)
rem =====================================================================

chcp 65001 >nul
setlocal
cd /d "%~dp0"

set "PS=powershell.exe"
where pwsh >nul 2>nul
if not errorlevel 1 set "PS=pwsh.exe"

"%PS%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0src\fingerprint.ps1" -FromBatch %*

set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" (
  echo.
  echo [!] script exited with code %RC%
  pause
)
endlocal
