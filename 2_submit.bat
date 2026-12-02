@echo off
setlocal
cd /d "%SystemRoot%"
title 提出

if not exist "%~dp0submit.ps1" goto NOFILE

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0submit.ps1"
set "RC=%ERRORLEVEL%"

if "%RC%"=="0" goto OK
if "%RC%"=="2" goto CANCEL
if "%RC%"=="3" goto OK
if "%RC%"=="9009" goto NOPS
goto FAIL

:OK
echo.
echo 何かキーを押すと，この画面を閉じます．
pause >nul
exit /b 0

:CANCEL
echo.
echo 何かキーを押すと，この画面を閉じます．（キャプチャは続いています）
pause >nul
exit /b 0

:NOFILE
echo.
echo ==================================================
echo  [提出できません] 必要なファイルが見つかりません．
echo   場所: "%~dp0"
echo   この画面を閉じずに，手を挙げて TA を呼んでください．
echo ==================================================
goto WAIT

:NOPS
echo.
echo ==================================================
echo  [提出できません] PowerShell を起動できませんでした．
echo   この画面を閉じずに，手を挙げて TA を呼んでください．
echo ==================================================
goto WAIT

:FAIL
echo.
echo ==================================================
echo  [提出が終わっていません] 終了コード %RC%
echo   上に出ている赤字・黄色の文字が原因です．
echo   この画面を閉じずに，手を挙げて TA を呼んでください．
echo   （TA用ログ） "%TEMP%\CaptureSystem_submit.log"
echo ==================================================
goto WAIT

:WAIT
pause >nul
exit /b 1
