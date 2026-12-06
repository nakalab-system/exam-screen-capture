#requires -Version 5.1
param([ValidateSet('Start','Submit')][string]$Mode = 'Start', [switch]$ResumeSubmission)

$ErrorActionPreference = 'Stop'
$systemName = 'プロ概論実技試験用システム_Windows'
$title = "$systemName ｜ 試験を始める"
if ($Mode -eq 'Submit') { $title = "$systemName ｜ 解答を提出する" }

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    # A restricted shell cannot run the screen or perform capture.
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        [void][Windows.Forms.MessageBox]::Show('PowerShell が制限モードです．この画面を TA に見せてください．', $title)
    } catch {
        Write-Error 'PowerShell が制限モードです．TA に確認してください．'
    }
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
    try {
        if (-not $opened) { throw $message }
        Set-CaptureStage -Title "$systemName を続けられませんでした" -Description '手を挙げて TA を呼び，この画面を見せてください．画面は閉じないでください．' -Tone Error
        Write-CaptureCallout -Tone Error -Title 'TA に見せる内容' -Lines @($message)
        Wait-CaptureClose -KeepForTa
    } catch {
        Add-Type -AssemblyName System.Windows.Forms
        [void][Windows.Forms.MessageBox]::Show($message + [Environment]::NewLine + 'この画面を TA に見せてください．', $title)
    }
} finally {
    if (Get-Command Close-CaptureInterface -ErrorAction SilentlyContinue) { Close-CaptureInterface }
}

exit $code
