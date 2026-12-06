@echo off
setlocal
cd /d "%SystemRoot%"
rem Run PowerShell in this console (no "start"): "start" + -WindowStyle Hidden fails on some PCs.
set "engine=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%~dp0launch.ps1" goto NOFILE
set "resume="
if "%~1"=="--resubmit" set "resume=-ResumeSubmission"
"%engine%" -NoLogo -NoProfile -Sta -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0launch.ps1" -Mode Start %resume%
exit /b

:NOFILE
"%engine%" -NoLogo -NoProfile -Sta -WindowStyle Hidden -Command "Add-Type -AssemblyName System.Windows.Forms; [void][Windows.Forms.MessageBox]::Show('ZIP をすべて展開し，プロ概論実技試験用システム_Windows フォルダの中から起動してください．', 'プロ概論実技試験用システム_Windows')"
exit /b 1
