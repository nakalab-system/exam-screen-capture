#requires -Version 5.1
param([ValidateSet('Start','Submit')][string]$Mode = 'Start', [switch]$ResumeSubmission)

$ErrorActionPreference = 'Stop'
$systemName = '概論試験システム_Ver1.0'
$title = "$systemName ｜ 試験を始める"
if ($Mode -eq 'Submit') { $title = "$systemName ｜ 解答を提出する" }

# 1_start.bat / 2_submit.bat は PowerShell を非表示で起動するため，画面が出る前の失敗は見えない．
# 起動の始まり・終わり・失敗をすべて %TEMP%\CaptureSystem_launch.log に残す（「終了」の行がなければ強制終了）．
$script:LaunchLog = ''
$script:LaunchId = '------'
try {
    # ログの準備に失敗しても起動は止めない．制限モード（ConstrainedLanguage）でも使える書き方にする．
    $script:LaunchId = '{0:x6}' -f (Get-Random -Maximum 16777215)
    if ($env:TEMP) { $script:LaunchLog = "$env:TEMP\CaptureSystem_launch.log" }
} catch {}
function Write-LaunchLog {
    param([string]$Message)
    if (-not $script:LaunchLog) { return }
    try {
        $stamp = ''
        try { $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) }
        catch { $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss' }   # 制限モードで型が使えない場合
        $line = '[{0}] [launch#{1}/pid{2}] {3}' -f $stamp, $script:LaunchId, $PID, $Message
        Add-Content -LiteralPath $script:LaunchLog -Value $line -Encoding UTF8
    } catch {}
}
try {
    Write-LaunchLog ("開始 Mode=$Mode Resume=$ResumeSubmission / PS=$($PSVersionTable.PSVersion) / 64bit=$([Environment]::Is64BitProcess)" +
        " / Lang=$($ExecutionContext.SessionState.LanguageMode) / Apartment=$([Threading.Thread]::CurrentThread.GetApartmentState())" +
        " / ACP=$([Text.Encoding]::Default.CodePage) / OEMCP=$([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage) / ConsoleOutputCP=$(try { [Console]::OutputEncoding.CodePage } catch { '?' }) / OS=$([Environment]::OSVersion.VersionString)" +
        " / cwd=$((Get-Location).Path) / script=$PSScriptRoot / cmd=$([Environment]::CommandLine)")
} catch {
    Write-LaunchLog "開始（環境情報の取得に失敗: $($_.Exception.Message)）"
}

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Write-LaunchLog '制限モードのため終了'
    # A restricted shell cannot run the screen or perform capture.
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        [void][Windows.Forms.MessageBox]::Show('PowerShell が制限モードです．この画面を TA に見せてください．', $title)
    } catch {
        Write-LaunchLog "制限モードの通知を表示できません: $($_.Exception.Message)"
    }
    Write-LaunchLog '終了 code=1（制限モード）'
    exit 1
}

$opened = $false
$code = 0
try {
    Import-Module -Global (Join-Path $PSScriptRoot 'screen.psm1') -ErrorAction Stop
    Open-CaptureInterface -Title $title
    $opened = $true

    $required = @('start.ps1','capture.ps1','workflow.psm1')
    if ($Mode -eq 'Submit') { $required = @('submit.ps1','workflow.psm1') }
    foreach ($name in $required) {
        if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $name) -PathType Leaf)) {
            throw "$systemName に $name がありません．ZIP をすべて展開してから起動してください．"
        }
    }

    Set-Alias -Name Write-Host -Value Write-CaptureText -Scope Local
    $global:LASTEXITCODE = 0
    if ($Mode -eq 'Submit') {
        & (Join-Path $PSScriptRoot 'submit.ps1') | Out-Null
        if ($LASTEXITCODE -eq 5) {
            & (Join-Path $PSScriptRoot 'start.ps1') -ResumeSubmission | Out-Null
        }
    } else {
        & (Join-Path $PSScriptRoot 'start.ps1') -ResumeSubmission:$ResumeSubmission | Out-Null
    }
    $code = $LASTEXITCODE
    if ($code -in @(2,3,4)) { $code = 0 }
} catch {
    $code = 1
    $message = $_.Exception.Message
    Write-LaunchLog "エラー: $message / 画面表示済み=$opened / 場所: $($_.InvocationInfo.PositionMessage -replace '\s+', ' ') / $($_.ScriptStackTrace -replace '\s+', ' ')"
    try {
        if (-not $opened) { throw $message }
        Set-CaptureStage -Title "$systemName を続けられませんでした" -Description '手を挙げて TA を呼び，この画面を見せてください．画面は閉じないでください．' -Tone Error
        Write-CaptureCallout -Tone Error -Title 'TA に見せる内容' -Lines @($message)
        Wait-CaptureClose -KeepForTa
    } catch {
        Write-LaunchLog "画面にエラーを出せないためメッセージボックスで表示: $($_.Exception.Message)"
        Add-Type -AssemblyName System.Windows.Forms
        [void][Windows.Forms.MessageBox]::Show($message + [Environment]::NewLine + 'この画面を TA に見せてください．', $title)
    }
} finally {
    try {
        if (Get-Command Close-CaptureInterface -ErrorAction SilentlyContinue) { Close-CaptureInterface }
    } catch {
        Write-LaunchLog "画面の後始末に失敗: $($_.Exception.Message)"
    }
    Write-LaunchLog "終了 code=$code"
}

exit $code
