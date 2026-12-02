@echo off
setlocal
cd /d "%SystemRoot%"
title 画面キャプチャ 起動

if not exist "%~dp0start.ps1" goto NOFILE
if not exist "%~dp0capture.ps1" goto NOFILE

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start.ps1"
set "RC=%ERRORLEVEL%"

if "%RC%"=="0" goto OK
if "%RC%"=="9009" goto NOPS
goto FAIL

:OK
exit /b 0

:NOFILE
echo.
echo ==================================================
echo  [起動できません] 必要なファイルが見つかりません．
echo   場所: "%~dp0"
echo   ZIP の中から直接ダブルクリックしていませんか？
echo   CaptureWindows フォルダごとデスクトップにコピーしてから，
echo   コピーした方の 1_start.bat を実行してください．
echo ==================================================
goto WAIT

:NOPS
echo.
echo ==================================================
echo  [起動できません] PowerShell を起動できませんでした．
echo   この画面を閉じずに，手を挙げて TA を呼んでください．
echo ==================================================
goto WAIT

:FAIL
echo.
echo ==================================================
echo  [起動に失敗しました] 終了コード %RC%
echo   上に出ている赤字・黄色の文字が原因です．
echo   何も出ていない場合は，ウイルス対策ソフトに
echo   止められた可能性があります．
echo   この画面を閉じずに，手を挙げて TA を呼んでください．
echo   （TA用ログ） "%TEMP%\CaptureSystem_start.log"
echo ==================================================
goto WAIT

:WAIT
pause >nul
exit /b 1
