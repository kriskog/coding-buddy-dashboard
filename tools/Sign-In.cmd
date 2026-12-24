@echo off
rem Signs a browser in to the dashboard: double-click this file. It runs Open-Dashboard.ps1 in PowerShell 7
rem and keeps the window open when that fails, so the message can be read.
rem Windows looks for a command in the current folder first. Not here: a pwsh.cmd there could be anyone's.
setlocal
set "NoDefaultCurrentDirectoryInExePath=1"
where $PATH:pwsh >nul 2>nul
if errorlevel 1 (
  echo This needs PowerShell 7, and the pwsh command was not found.
  echo Install it with: winget install Microsoft.PowerShell
  pause
  exit /b 1
)
pwsh -NoProfile -File "%~dp0Open-Dashboard.ps1" %*
set "code=%errorlevel%"
if not "%code%"=="0" pause
exit /b %code%
