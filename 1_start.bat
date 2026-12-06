@echo off
rem ASCII only, no labels or goto: cmd.exe misreads .bat files that contain multibyte text
rem or labels when the file has LF-only line endings (e.g. after a GitHub download).
rem PowerShell runs in this console (no "start"): "start" + -WindowStyle Hidden fails on some PCs.
rem The missing-file message (Japanese) is passed as -EncodedCommand (Base64 of UTF-16LE).
setlocal DisableDelayedExpansion
set "ERRORLEVEL="
cd /d "%SystemRoot%"
set "engine=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "resume="
if "%~1"=="--resubmit" set "resume=-ResumeSubmission"
if not exist "%~dp0launch.ps1" "%engine%" -NoLogo -NoProfile -Sta -WindowStyle Hidden -EncodedCommand QQBkAGQALQBUAHkAcABlACAALQBBAHMAcwBlAG0AYgBsAHkATgBhAG0AZQAgAFMAeQBzAHQAZQBtAC4AVwBpAG4AZABvAHcAcwAuAEYAbwByAG0AcwA7ACAAWwB2AG8AaQBkAF0AWwBXAGkAbgBkAG8AdwBzAC4ARgBvAHIAbQBzAC4ATQBlAHMAcwBhAGcAZQBCAG8AeABdADoAOgBTAGgAbwB3ACgAJwBaAEkAUAAgAJIwWTB5MGYwVVyLlVcwDP/XMO0wgmnWip9bgGJmihOaKHW3MLkwxjDgMF8AVwBpAG4AZABvAHcAcwAgANUwqTDrMMAwbjAtTkswiTB3jdVSVzBmME8wYDBVMEQwDv8nACwAIAAnANcw7TCCadaKn1uAYmaKE5oodbcwuTDGMOAwXwBXAGkAbgBkAG8AdwBzACcAKQA=
if not exist "%~dp0launch.ps1" exit /b 1
"%engine%" -NoLogo -NoProfile -Sta -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0launch.ps1" -Mode Start %resume%
exit /b %errorlevel%
