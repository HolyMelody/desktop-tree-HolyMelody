@echo off
setlocal
chcp 65001 >nul

rem ============================================================
rem  Install / REINSTALL entry for the no-UAC elevation channel.
rem  Real file lives here; the desktop item is only a shortcut.
rem  Double-clicking it again = reinstall: it re-copies the runner
rem  and every script in scripts\jobs, then re-tightens the ACL.
rem ============================================================

set "SETUP=%~dp0..\scripts\setup-elevated-task.ps1"
if not exist "%SETUP%" (
  echo Missing: %SETUP%
  echo Run this file from the skill folder: desktop\设置管理员任务.cmd
  pause
  exit /b 1
)

fltmc >nul 2>&1
if errorlevel 1 (
  echo Requesting administrator rights, one time only...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs" >nul 2>&1
  exit /b
)

rem Use the system PowerShell: its path is stable, unlike any sandbox copy.
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"

"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%SETUP%"

echo.
pause