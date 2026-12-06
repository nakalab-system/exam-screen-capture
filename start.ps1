#requires -Version 5.1
# =========================================================
# 画面キャプチャ システム起動（1_start.bat から呼ばれる）
#   版: 2026.12.06e
# =========================================================
param([switch]$ResumeSubmission)

$ErrorActionPreference = 'Stop'

# 解答ファイルの拡張子（表示用）．どの試験でも .py と .cpp の両方に対応する
$AnswerExtText = '.py / .cpp'

$script:ScriptVersion = '2026.12.06e'

if (-not (Get-Command Set-CaptureStage -ErrorAction SilentlyContinue)) {
    & (Join-Path $PSScriptRoot 'launch.ps1') -Mode Start -ResumeSubmission:$ResumeSubmission
    exit $LASTEXITCODE
}

# =========================================================
# 共通の小道具
# =========================================================
function Get-NowText {
    param([string]$Format)
    # 和暦などの地域設定に左右されないよう，常に西暦で整形する
    try {
        return (Get-Date).ToString(
            $Format,
            [System.Globalization.CultureInfo]::InvariantCulture
        )
    } catch {
        return (Get-Date -Format $Format)
    }
}

# 起動ログ（最初は TEMP，セッションフォルダが決まったらそちらにも書く）
$script:TempLog = Join-Path $env:TEMP 'CaptureSystem_start.log'
$script:SessionLog = ''
$script:Warnings = @()
# 同じログに複数回の起動が混ざっても追えるよう，1回の起動ごとに短い番号を付ける．
$script:RunId = 'start#' + [guid]::NewGuid().ToString('N').Substring(0, 6) + "/pid$PID"

function Write-Log {
    param([string]$Message)
    $line = '[{0}] [{1}] {2}' -f (Get-NowText 'yyyy-MM-dd HH:mm:ss'), $script:RunId, $Message
    foreach ($path in @($script:TempLog, $script:SessionLog)) {
        if (-not $path) { continue }
        try {
            Add-Content -LiteralPath $path -Value $line -Encoding UTF8
        } catch {}
    }
}

function Add-Warning {
    # 一部の機能が使えなかったことを記録して先に進む
    param([string]$Message)
    $script:Warnings += $Message
    Write-Log "WARN: $Message"
}

function ConvertTo-HalfWidth {
    # 全角英数字（IMEオンのまま入力）を半角にする
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Text.ToCharArray()) {
        $code = [int]$ch
        if ($code -ge 0xFF01 -and $code -le 0xFF5E) {
            [void]$sb.Append([char]($code - 0xFEE0))
        } elseif ($code -eq 0x3000) {
            [void]$sb.Append(' ')
        } else {
            [void]$sb.Append($ch)
        }
    }
    return $sb.ToString().Trim()
}

function Get-ExamAiApplications {
    param([object[]]$Processes = @(Get-Process -ErrorAction Stop))
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    foreach ($process in $Processes) {
        try {
            if ($process.SessionId -ne $session) { continue }
            $name = $process.ProcessName
            if ($name -match '^(ChatGPT|Claude|LM Studio|LMStudio|Jan|GPT4All|AnythingLLM|Msty|Ollama App)$') {
                $process
                continue
            }
            if ($name -notmatch '^(chrome|msedge|firefox|brave|opera|msedge_proxy|Copilot|Ollama)$') { continue }
            if ($process.MainWindowHandle -ne [IntPtr]::Zero -and
                $process.MainWindowTitle -match '^(ChatGPT|Claude|(?:Google )?Gemini|(?:Microsoft )?Copilot|Perplexity|DeepSeek|Ollama)(?:$|\s+[-–—|:]\s+)') {
                $process
            }
        } catch {
            # プロセス一覧を取得してからウィンドウが閉じられる場合がある．
        }
    }
}

function Get-StartupRadioStates {
    # Windows が報告する Wi-Fi と Bluetooth の無線状態を読む．
    $states = @{ 'Wi-Fi' = 'Unknown'; Bluetooth = 'Unknown' }
    if ($script:examRadioUnavailable) { return $states }
    try {
        if (-not $script:examRadioAsTask) {
            Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction Stop
            $null = [Windows.Devices.Radios.Radio, Windows.System.Devices, ContentType=WindowsRuntime]
            $operationType = [System.Collections.Generic.IReadOnlyList[Windows.Devices.Radios.Radio]]
            $openMethod = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
                $_.Name -eq 'AsTask' -and $_.IsGenericMethodDefinition -and
                $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
            } | Select-Object -First 1
            $script:examRadioAsTask = $openMethod.MakeGenericMethod($operationType)
        }
        if (-not $script:examRadioTask) {
            $operation = [Windows.Devices.Radios.Radio]::GetRadiosAsync()
            $script:examRadioTask = $script:examRadioAsTask.Invoke($null, @($operation))
        }
        if (-not $script:examRadioTask.Wait(1500)) { return $states }
        $radios = $script:examRadioTask.Result
        $script:examRadioTask = $null
        foreach ($pair in @{ 'Wi-Fi' = 'WiFi'; Bluetooth = 'Bluetooth' }.GetEnumerator()) {
            $matching = @($radios | Where-Object { $_.Kind -eq $pair.Value })
            if (@($matching | Where-Object { $_.State -eq 'On' }).Count) {
                $states[$pair.Key] = 'On'
            } elseif (-not @($matching | Where-Object { $_.State -eq 'Unknown' }).Count) {
                $states[$pair.Key] = 'Off'
            }
        }
    } catch {
        $script:examRadioUnavailable = $true
        Write-Log "無線の状態を自動確認できません: $($_.Exception.Message)"
    }
    return $states
}

function Write-Diagnostics {
    # TA が原因を調べるための情報（取れないものは飛ばす）
    $lines = @()
    try { $lines += "PowerShell         : $($PSVersionTable.PSVersion)" } catch {}
    try { $lines += "LanguageMode       : $($ExecutionContext.SessionState.LanguageMode)" } catch {}
    try {
        $pol = (Get-ExecutionPolicy -List | ForEach-Object { "$($_.Scope)=$($_.ExecutionPolicy)" }) -join ', '
        $lines += "ExecutionPolicy    : $pol"
    } catch {}
    try { $lines += "OS                 : $([Environment]::OSVersion.VersionString) / 64bit=$([Environment]::Is64BitOperatingSystem)" } catch {}
    try { $lines += "スクリプトの場所   : $PSScriptRoot" } catch {}
    try {
        $cul = Get-Culture
        $lines += "地域設定           : $($cul.Name) / 暦=$($cul.DateTimeFormat.Calendar.GetType().Name)"
    } catch {}
    try {
        $cfa = (Get-MpPreference -ErrorAction Stop).EnableControlledFolderAccess
        $lines += "フォルダーアクセス : $cfa （1=有効：デスクトップ等への書き込みが止められることがある）"
    } catch {}

    foreach ($l in $lines) {
        Write-CaptureDetail $l
        Write-Log "DIAG: $l"
    }
    Write-CaptureDetail "起動ログ　$script:TempLog"
    if ($script:SessionLog) {
        Write-CaptureDetail $script:SessionLog
    }
}

function Stop-WithError {
    # 原因を画面に出したまま終了する．
    #   既定      : TA を呼ぶ表示（赤）．-Hint は補足として学生にも見せる．
    #   -SelfFix  : 学生が自分で対処できる表示（橙）．-Hint は「やること」として見せる．
    #   -Detail は例外の文言やパスなど TA・教員向けの情報で，詳細欄とログにだけ出す．
    param(
        [string]$Title,
        [string[]]$Detail = @(),
        [string[]]$Hint = @(),
        [switch]$SelfFix,
        [string]$Guide = ''
    )
    if ($Guide -eq 'none') { $Guide = '' }      # エラーの画面では「エラーが出た場合」を案内する
    $kind = $(if ($SelfFix) { 'SELF' } else { 'TA' })
    Write-Log "FATAL[$kind]: $Title / 詳細: $(@($Detail | Where-Object { $_ }) -join ' / ') / 案内: $(@($Hint | Where-Object { $_ }) -join ' / ')"

    if ($SelfFix) {
        Set-CaptureStage -Title $Title -Description '次の手順で対処できます．うまくいかないときは，手を挙げて TA を呼んでください．' -Tone Warning -Action Self -Guide $Guide
        Write-CaptureCallout -Tone Warning -Title 'やること' -Lines $Hint
    } else {
        Set-CaptureStage -Title $Title -Description '手を挙げて TA を呼び，この画面を見せてください．画面は閉じずにそのままにしてください．' -Tone Error -Guide $Guide
        if (@($Hint | Where-Object { $_ }).Count) { Write-CaptureCallout -Tone Info -Title '補足' -Lines $Hint }
    }
    if ($script:Warnings.Count -gt 0) {
        Write-CaptureCallout -Tone Warning -Title 'ほかに出ていた注意' -Lines $script:Warnings
    }
    foreach ($d in $Detail) {
        if ($d) { Write-CaptureDetail "原因: $d" }
    }
    Write-Diagnostics
    if ($SelfFix) { Wait-CaptureClose } else { Wait-CaptureClose -KeepForTa }
    exit 1
}

function Test-LooksLikeAntivirus {
    param([string]$Text)
    return ($Text -match '(?i)virus|malicious|AMSI|ウイルス|悪意|ブロック|blocked|AppLocker|WDAC|アプリケーション制御|管理ポリシー|アクセスが拒否|Access.*denied')
}

# =========================================================
# パス判定（OneDrive などは使わない）
# =========================================================
function Normalize-Path {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return ''
    }

    try {
        return [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    } catch {
        return $Path.TrimEnd('\')
    }
}

function Test-SamePath {
    param([string]$A, [string]$B)
    $na = Normalize-Path $A
    $nb = Normalize-Path $B
    if (-not $na -or -not $nb) { return $false }
    return $na.Equals($nb, [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-IsOneDrivePath {
    param([string]$Path)

    $candidate = Normalize-Path $Path
    if (-not $candidate) { return $false }

    foreach ($od in @(
        $env:OneDrive,
        $env:OneDriveCommercial,
        $env:OneDriveConsumer
    )) {
        $root = Normalize-Path $od
        if (-not $root) { continue }

        if ($candidate.Equals(
            $root,
            [System.StringComparison]::OrdinalIgnoreCase
        )) {
            return $true
        }

        if ($candidate.StartsWith(
            $root + '\',
            [System.StringComparison]::OrdinalIgnoreCase
        )) {
            return $true
        }
    }

    return ($candidate -match '(?i)(^|\\)OneDrive(?:\s*-\s*[^\\]+)?(\\|$)')
}

function Test-SafeLocalPath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }

    if (-not [System.IO.Path]::IsPathRooted($Path)) {
        return $false
    }

    if ($Path.StartsWith('\\')) {
        return $false
    }

    if (Test-IsOneDrivePath $Path) {
        return $false
    }

    return $true
}

# =========================================================
# 解答用フォルダの候補
# =========================================================
function Get-DownloadsPath {
    $downloads = Join-Path $env:USERPROFILE 'Downloads'

    try {
        $reg = Get-ItemProperty -Path `
            'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' `
            -Name '{374DE290-123F-4565-9164-39C4925E467B}' `
            -ErrorAction Stop

        $registeredDownloads = [string]$reg.'{374DE290-123F-4565-9164-39C4925E467B}'

        if ($registeredDownloads) {
            $downloads = [Environment]::ExpandEnvironmentVariables(
                $registeredDownloads
            )
        }
    } catch {}

    return $downloads
}

function Get-CandidateAnswerRoots {
    $roots = @()

    $shellDesktop = [Environment]::GetFolderPath('Desktop')
    $shellDesktopIsOneDrive = Test-IsOneDrivePath $shellDesktop

    if (Test-SafeLocalPath $shellDesktop) {
        $roots += $shellDesktop
    }

    # DesktopがOneDriveに移動している場合は，
    # USERPROFILE\Desktopも使用しない．
    if (-not $shellDesktopIsOneDrive) {
        $trueDesktop = Join-Path $env:USERPROFILE 'Desktop'

        if (Test-SafeLocalPath $trueDesktop) {
            $roots += $trueDesktop
        }
    }

    $downloads = Get-DownloadsPath
    if (Test-SafeLocalPath $downloads) {
        $roots += $downloads
    }

    $roots += 'C:\ExamSystem'

    # 標準ユーザー権限でも利用しやすい最終候補
    $roots += (Join-Path $env:LOCALAPPDATA 'Microsoft\CaptureAnswers')

    $roots |
        Where-Object { Test-SafeLocalPath $_ } |
        Select-Object -Unique
}

function Get-PlaceLabel {
    # 解答用フォルダの場所を，1年生にもわかる一言にする
    param([string]$AnswerDir)

    $known = @()
    foreach ($d in @(
        [Environment]::GetFolderPath('Desktop'),
        (Join-Path $env:USERPROFILE 'Desktop')
    )) {
        $known += [pscustomobject]@{ Path = $d; Label = 'デスクトップ' }
    }
    $known += [pscustomobject]@{ Path = (Get-DownloadsPath); Label = 'ダウンロード' }
    $known += [pscustomobject]@{ Path = 'C:\ExamSystem'; Label = 'Cドライブの ExamSystem' }
    $known += [pscustomobject]@{
        Path  = (Join-Path $env:LOCALAPPDATA 'Microsoft\CaptureAnswers')
        Label = 'AppData の奥（開いたウィンドウを使う）'
    }

    $parent = Split-Path -Parent $AnswerDir
    foreach ($k in $known) {
        if (Test-SamePath $parent $k.Path) { return $k.Label }
    }

    $grand = Split-Path -Parent $parent
    $parentName = Split-Path -Leaf $parent
    foreach ($k in $known) {
        if (Test-SamePath $grand $k.Path) {
            return "$($k.Label)の「$parentName」の中"
        }
    }

    return "「$parentName」の中"
}

function Test-WritableFolder {
    param([string]$Path)

    if (-not (Test-SafeLocalPath $Path)) {
        return $false
    }

    $probe = Join-Path $Path (
        '.wtest_' + [guid]::NewGuid().ToString('N')
    )

    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
            New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop |
                Out-Null
        }

        [System.IO.File]::WriteAllText($probe, 'OK')
        return $true
    } catch {
        return $false
    } finally {
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
    }
}

# =========================================================
# 「学籍番号_今日の日付」フォルダを候補の場所から探す
#   候補の場所の直下と，その1つ下まで（移動された場合に備える）
# =========================================================
function Find-AnswerFolders {
    param(
        [string[]]$Roots,
        [string]$NamePattern
    )

    $result = @()
    foreach ($root in $Roots) {
        try {
            if (-not (Test-Path -LiteralPath $root -PathType Container)) {
                continue
            }
            $level1 = @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue)
            foreach ($d in $level1) {
                if ($d.Name -match $NamePattern) {
                    $result += $d.FullName
                    continue
                }
                try {
                    $level2 = @(Get-ChildItem -LiteralPath $d.FullName -Directory -Force -ErrorAction SilentlyContinue)
                    foreach ($d2 in $level2) {
                        if ($d2.Name -match $NamePattern) {
                            $result += $d2.FullName
                        }
                    }
                } catch {}
            }
        } catch {
            continue
        }
    }

    $result |
        Where-Object { Test-SafeLocalPath $_ } |
        Sort-Object -Unique
}

# =========================================================
# 以前作成された当日ZIPの検索
# =========================================================
function Find-ResumeZips {
    param(
        [string[]]$Roots,
        [string]$TodayStr
    )

    $dirs = @(Find-AnswerFolders -Roots $Roots -NamePattern "^([0-9]{8})_($TodayStr)$")

    foreach ($dirPath in $dirs) {
        $dirName = Split-Path -Leaf $dirPath
        $state = Get-CaptureWorkflow $dirName
        $receipt = $state.pending
        if (-not $receipt) { $receipt = $state.latest }
        if (-not $receipt) { continue }

        $zipPath = Find-VerifiedWorkflowZip -FolderName $dirName -AnswerDir $dirPath -Receipt $receipt
        if ($zipPath) {
            [pscustomobject]@{
                StudentId = $dirName.Substring(0, 8)
                ZipPath = $zipPath
                AnswerDir = $dirPath
                Updated = (Get-Item -LiteralPath $zipPath -ErrorAction Stop).LastWriteTime
            }
        }
    }
}

# =========================================================
# インターネット接続確認
# =========================================================
function Test-InternetConnectivity {
    try {
        if (-not [System.Net.NetworkInformation.NetworkInterface]::GetIsNetworkAvailable()) { return $false }
    } catch {
        Write-Log "ネットワークの基本状態を確認できません: $($_.Exception.Message)"
    }

    try {
        $profile = Get-NetConnectionProfile -ErrorAction Stop |
            Where-Object {
                $_.IPv4Connectivity -eq 'Internet' -or
                $_.IPv6Connectivity -eq 'Internet'
            }
        if ($profile) { return $true }
    } catch {}

    try {
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
            Sort-Object RouteMetric |
            Select-Object -First 1

        if ($route -and $route.NextHop) {
            $ping = New-Object System.Net.NetworkInformation.Ping
            try {
                $reply = $ping.Send($route.NextHop, 1000)
                if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                    return $true
                }
            } finally {
                $ping.Dispose()
            }
        }
    } catch {}

    return $false
}

# =========================================================
# キャプチャプロセス検索
# =========================================================
function Get-CaptureProcesses {
    param([string[]]$TargetPaths)

    Get-CimInstance -ClassName Win32_Process `
        -Filter "Name = 'powershell.exe'" `
        -ErrorAction Stop |
        Where-Object {
            $cmd = $_.CommandLine
            if (-not $cmd) { return $false }
            foreach ($t in $TargetPaths) {
                if ($t -and $cmd.IndexOf($t, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    return $true
                }
            }
            return $false
        }
}

function Read-StatusFile {
    param([string]$Path)
    $info = @{}
    try {
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            foreach ($line in @(Get-Content -LiteralPath $Path -Encoding UTF8)) {
                $idx = $line.IndexOf('=')
                if ($idx -gt 0) {
                    $info[$line.Substring(0, $idx)] = $line.Substring($idx + 1)
                }
            }
        }
    } catch {}
    return $info
}

function Send-LimitedModeApproval {
    param([IO.StreamWriter]$ApprovalPipe, [string]$SessionDir)

    $instruction = '手を挙げて TA を呼んでください．簡易モードで撮影できるかを TA が確認します．'
    while ($true) {
        $pin = Read-CaptureTaApproval -Title '簡易モードでの撮影には TA の承認が必要です' -Description $instruction -Back '起動をやめる' -RequireShortcut
        if ($null -eq $pin) { return $false }
        try {
            if ((Test-InternetConnectivity) -or (Test-CaptureWarningPending $SessionDir)) {
                $instruction = 'PC をオフラインにし，試験中の警告を確認してください．'
                continue
            }

            $buffer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($pin)
            try {
                # Only the parent holds this input stream. The PIN is never put in a file, argument or log.
                $ApprovalPipe.WriteLine([Runtime.InteropServices.Marshal]::PtrToStringBSTR($buffer))
                $ApprovalPipe.Flush()
            } finally {
                [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($buffer)
            }
            return $true
        } finally {
            $pin.Dispose()
        }
    }
}

function Wait-CaptureReady {
    param([Diagnostics.Process]$Process, [string]$StatusPath, [IO.StreamWriter]$ApprovalPipe)

    $startupTimer = [Diagnostics.Stopwatch]::StartNew()
    $approved = $false
    while ($true) {
        Assert-CaptureInterface
        $info = Read-StatusFile $StatusPath
        if ([string]$info.PID -ne [string]$Process.Id) { $info = @{} }
        if ($info.STATE -eq 'FATAL') { return $info }

        $Process.Refresh()
        if ($Process.HasExited) { return @{ STATE = 'EXITED'; EXITCODE = $Process.ExitCode } }
        if ($info.STATE -eq 'RUNNING' -and $info.MODE -in @('NORMAL','LIMITED')) { return $info }

        if ($info.STATE -eq 'NEEDS_TA' -and -not $approved) {
            if (-not $ApprovalPipe) { return @{ STATE = 'APPROVAL_UNAVAILABLE' } }
            if (-not (Send-LimitedModeApproval -ApprovalPipe $ApprovalPipe -SessionDir (Split-Path -Parent $StatusPath))) {
                return @{ STATE = 'CANCELLED' }
            }
            $approved = $true
            $startupTimer.Restart()
            Set-CaptureStage -Title '簡易モードで撮影を開始する' -Description '最初の画像を保存できるか確認しています．'
        }
        if ($startupTimer.Elapsed.TotalSeconds -ge 20) { return @{ STATE = 'UNVERIFIED' } }
        Start-Sleep -Milliseconds 500
    }
}

function Get-StartupReview {
    param([hashtable]$ConfirmedRadios)

    $radios = Get-StartupRadioStates
    $connected = Test-InternetConnectivity
    foreach ($rule in @(
        @{ Name = 'Wi-Fi'; Settings = 'ms-settings:network-wifi' }
        @{ Name = 'Bluetooth'; Settings = 'ms-settings:bluetooth' }
    )) {
        $name = $rule.Name
        $needsAction = $radios[$name] -eq 'On' -or ($name -eq 'Wi-Fi' -and $connected)
        if ($needsAction) {
            $ConfirmedRadios.Remove($name)
            $instruction = "タスクバー右下のクイック設定を開き，$name をオフにしてください．"
            if ($name -eq 'Wi-Fi') {
                $instruction = 'タスクバー右下のクイック設定で Wi-Fi をオフにし，ネット接続を切ってください．'
            }
            [pscustomobject]@{
                Title = "$name をオフにする"
                Instruction = $instruction
                Settings = $rule.Settings
                ConfirmRadio = ''
                Windows = @()
                Note = ''
            }
        } elseif ($radios[$name] -eq 'Unknown' -and -not $ConfirmedRadios.ContainsKey($name)) {
            [pscustomobject]@{
                Title = "$name の設定を確認する"
                Instruction = "「設定を開く」を押し，$name がオフであることを確認してください．"
                Settings = $rule.Settings
                ConfirmRadio = $name
                Windows = @()
                Note = ''
            }
        }
    }

    $processes = @(Get-Process -ErrorAction Stop)
    $aiIds = @(Get-ExamAiApplications -Processes $processes | ForEach-Object Id)
    Get-CaptureApplicationReview -Processes $processes -AiIds $aiIds
}

function Confirm-StartupConditions {
    $confirmedRadios = @{}
    $feedback = ''
    while ($true) {
        $items = @(Get-StartupReview -ConfirmedRadios $confirmedRadios)
        if ($items.Count -eq 0) { return $true }

        $answer = Read-CaptureReview -Items $items -Title '撮影を始める準備' -Cancel '起動をやめる' -Feedback $feedback
        if ($answer.Cancelled) { return $false }
        foreach ($radio in $answer.Checked) { $confirmedRadios[$radio] = $true }
        $feedback = $answer.Feedback
    }
}

function Confirm-StartupRecovery {
    param([string]$SaveDir, [bool]$AfterExit, [bool]$WarningPending)
    if ($afterExit -or $warningPending) {
        if (Get-LiveCaptureStatus $saveDir) {
            # 退出の目印があるのに撮影が動いている＝退出の処理中．再開の途中（exit.resuming だけ）なら TA の許可に進む．
            if ($afterExit -and (Test-Path -LiteralPath (Get-CaptureExitMarker (Split-Path -Leaf $saveDir)) -PathType Leaf)) {
                Stop-WithError -Title '退出の処理が進行中です．' -Hint @('撮影バーが消えてから TA と再度起動してください．')
            }
            if (Test-Path -LiteralPath (Join-Path $saveDir 'session.dat') -PathType Leaf) {
                Stop-WithError -Title '試験中の警告画面を確認してください．' -Hint @('開いている警告画面を TA 用 USB と PIN で解除してください．')
            }
        }
        $reason = '退出が確定しています．手を挙げて TA を呼んでください．'
        if ($afterExit -and (Get-CaptureExitReason (Split-Path -Leaf $saveDir)) -eq 'no_submission') {
            $reason = '未提出で試験を終了しています．再開するには TA の許可が必要です．手を挙げて TA を呼んでください．'
        }
        if ($warningPending) { $reason = '試験中の警告記録が残っています．手を挙げて TA を呼んでください．' }
        $pin = Read-CaptureTaApproval -Title '再開には TA の許可が必要です' -Description $reason -Back '起動をやめる' -RequireShortcut
        if ($null -eq $pin) { return $false }
        $pin.Dispose()
        if (Test-InternetConnectivity) {
            Stop-WithError -Title 'PC をオフラインにしてから再開してください．'
        }
    }
    return $true
}

function Wait-ForFolderOpen {
    param([int]$Seconds = 5)

    $id = Start-CapturePrompt -Text "約 $Seconds 秒後に解答用フォルダを開きます．" -Choices ([ordered]@{ open = '解答用フォルダを開く' }) -Primary 'open'
    if (Receive-CapturePrompt -Id $id -TimeoutMilliseconds ($Seconds * 1000)) { return 'Button' }
    [void](Close-CapturePrompt -Id $id)
    return 'Timeout'
}

function New-RecoveryAnswerFolder {
    param([string]$RecordedPath, [string[]]$Roots, [string]$FolderName)

    $candidates = @()
    if ((Test-SafeLocalPath $RecordedPath) -and (Split-Path -Leaf $RecordedPath) -eq $FolderName) {
        $candidates += $RecordedPath
    }
    $candidates += @($Roots | ForEach-Object { Join-Path $_ $FolderName })
    foreach ($path in ($candidates | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $path -ErrorAction Stop) -and (Test-WritableFolder $path)) { return $path }
    }
}

function Confirm-StartWithoutPreviousImages {
    param([string]$AnswerDir)

    Set-CaptureStage -Title '前回の撮影データを復元できません' -Description 'TA が，前回の提出 USB・回収済みデータ・ごみ箱に ZIP があるか確認してください．' -Tone Warning -Action TA -Guide '4-6'
    if ($AnswerDir) {
        Write-Host '新しく撮影を開始する場合も，現在の解答用フォルダを使用します．'
    } else {
        Write-Host '新しく撮影を開始すると，空の解答用フォルダを作ります．'
    }
    Write-Host 'ZIP が見つかったら，解答用フォルダに戻してから起動し直してください．'
    Write-Host '新しく始める場合は，この時点から撮影します．' -ForegroundColor Yellow
    return (Read-CaptureConfirmation -Text 'TA の確認' -Confirm '新しく撮影を始める' -Back '起動をやめる' -Caution)
}

# =========================================================
# ここから本処理
# =========================================================
$workflowLock = $null
try {
    Set-CaptureFlow -Name Start -Step 1
    Set-CaptureLogWriter -Writer { param($message) Write-Log $message }
    Import-Module (Join-Path $PSScriptRoot 'workflow.psm1') -ErrorAction Stop
    try {
        $workflowLock = Enter-CaptureWorkflow
    } catch {
        if ($_.Exception.Message -notlike '別の起動画面か提出画面が開いています*') { throw }
        Stop-WithError -SelfFix -Title '試験システムの画面がすでに開いています' -Guide '4-5' `
            -Detail @($_.Exception.Message) `
            -Hint @(
                'タスクバーにある「プロ概論実技試験用システム_Windows」の別の画面に切り替えて，そちらの操作を続けてください．',
                'この画面は「閉じる」で閉じてかまいません．',
                '別の画面が見つからないときは，手を挙げて TA を呼んでください．'
            )
    }
    Write-Log "===== start.ps1 $script:ScriptVersion 開始 (場所: $PSScriptRoot) ====="

    Set-CaptureStage -Title '試験を始める準備をしています' -Description 'Wi-Fi，Bluetooth，開いているアプリを確認しています．少し待ってください．'

    if (-not (Confirm-StartupConditions)) {
        Write-Log '起動前の確認で中止'
        exit 0
    }

    $baseDir = Join-Path $env:LOCALAPPDATA 'Microsoft\CaptureSystem'
    $todayStr = Get-NowText 'yyyy_MM_dd'

    $studentId = ''
    $saveDir = ''
    $answerDir = ''
    $pendingRestoreZip = ''
    $answerPathProblem = $false
    $answerMovedFrom = ''
    $recordedPath = ''
    $answerConflicts = @()
    $freshAfterExit = $false

    try {
        $cal = (Get-Culture).DateTimeFormat.Calendar.GetType().Name
        if ($cal -ne 'GregorianCalendar') {
            Write-Log "地域設定の暦が $cal のため，西暦に直して使用"
        }
    } catch {}

    $candidateRoots = @()
    try {
        $candidateRoots = @(Get-CandidateAnswerRoots)
    } catch {
        Add-Warning "保存先候補の取得に失敗しました（$($_.Exception.Message)）．"
        $candidateRoots = @('C:\ExamSystem', (Join-Path $env:LOCALAPPDATA 'Microsoft\CaptureAnswers'))
    }

    # -----------------------------------------------------
    # 当日のキャプチャデータを確認（過去日付のデータは削除しない）
    # -----------------------------------------------------
    $todaySessions = @()

    if (Test-Path -LiteralPath $baseDir -PathType Container) {
        $todaySessions = @(
            Get-ChildItem -LiteralPath $baseDir -Directory -Force `
                -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Name -match "^([0-9]{8})_($todayStr)$"
            }
        )
    }

    if ($todaySessions.Count -gt 1) {
        Stop-WithError -Title '本日の学籍番号フォルダが複数あります．' `
            -Detail @(($todaySessions | ForEach-Object { $_.Name }) -join ', ') `
            -Hint @('誤った学生のデータを使わないため，TA が確認します．')
    }

    if ($todaySessions.Count -eq 1) {
        $studentId = $todaySessions[0].Name.Substring(0, 8)
        $saveDir = $todaySessions[0].FullName

        Write-Host "本日の試験の記録が見つかりました．学籍番号 $studentId" -ForegroundColor Cyan

    }

    # -----------------------------------------------------
    # ローカルデータがなければ当日のZIPを検索（再提出後の再開）
    # -----------------------------------------------------
    if (-not $studentId) {
        Write-Host "[処理中] 当日の提出ZIPがないか確認しています..." -ForegroundColor Cyan

        $resumeCandidates = @()
        try {
            $resumeCandidates = @(
                Find-ResumeZips -Roots $candidateRoots -TodayStr $todayStr
            )
        } catch {
            Add-Warning "以前のZIPの検索に失敗しました（$($_.Exception.Message)）．"
        }

        if ($resumeCandidates.Count -gt 0) {
            $uniqueIds = @(
                $resumeCandidates |
                    Select-Object -ExpandProperty StudentId -Unique
            )

            if ($uniqueIds.Count -gt 1) {
                Stop-WithError -Title '複数の学籍番号のZIPが見つかりました．' `
                    -Detail @($uniqueIds -join ', ') `
                    -Hint @('誤復元を防ぐため，TA が確認します．')
            }

            $found = $resumeCandidates |
                Sort-Object Updated -Descending |
                Select-Object -First 1

            $studentId = $found.StudentId
            $pendingRestoreZip = $found.ZipPath
            $answerDir = $found.AnswerDir

            Write-Host "[検知] 学籍番号 $studentId の提出ZIPを発見しました．続きから再開します．" -ForegroundColor Green
        }
    }

    # -----------------------------------------------------
    # 学籍番号入力（全角で打っても半角に直す）
    # -----------------------------------------------------
    if (-not $studentId) {
        $inputError = ''
        while ($true) {
            Set-CaptureStage -Title '学籍番号を入力する' -Description '下の入力欄に本人の学籍番号（数字8桁）を入れて，「番号を確認する」を押してください．' -Step 2
            if ($inputError) { Write-CaptureCallout -Tone Error -Lines @($inputError) }
            $inputId = Read-CaptureText -Text '学籍番号（数字8桁．全角で入力しても大丈夫です）' -Continue '番号を確認する' -Back '起動をやめる'
            if ($null -eq $inputId) { exit 0 }
            $inputId = (ConvertTo-HalfWidth $inputId) -replace '\s', ''

            if ($inputId -notmatch '^[0-9]{8}$') {
                $inputError = '学籍番号は数字8桁です．もう一度入力してください．'
                continue
            }

            Set-CaptureStage -Title '学籍番号を確認する' -Description '1桁ずつ見比べて，本人の番号で間違いがないか確認してください．'
            Write-CaptureCallout -Tone Info -Title '入力した学籍番号' -Lines @($inputId) -Large
            if (Read-CaptureConfirmation -Text '表示された学籍番号で撮影を開始してよいですか？' -Confirm 'この番号で開始する' -Back '番号を入れ直す' -Positive) {
                $studentId = $inputId
                break
            }
            $inputError = ''
        }
    }
    Write-Log "学籍番号: $studentId"

    # -----------------------------------------------------
    # キャプチャ保存用フォルダ（ここが作れないと撮影できない）
    # -----------------------------------------------------
    if (-not $saveDir) {
        $saveDir = Join-Path $baseDir "${studentId}_${todayStr}"
    }

    $expectedFolderName = "${studentId}_${todayStr}"
    $exitMarker = Get-CaptureExitMarker $expectedFolderName
    # 退出が確定している，または TA の許可による再開が途中で止まっている（exit.resuming）．どちらも TA の許可が要る．
    $afterExit = Test-CaptureExitLocked $expectedFolderName
    $warningPending = Test-CaptureWarningPending $saveDir
    if (-not (Confirm-StartupRecovery -SaveDir $saveDir -AfterExit $afterExit -WarningPending $warningPending)) { exit 0 }

    try {
        if (-not (Test-Path -LiteralPath $saveDir -PathType Container)) {
            New-Item -ItemType Directory -Path $saveDir -Force -ErrorAction Stop | Out-Null
        }
    } catch {
        Stop-WithError -Title 'キャプチャ画像の保存用フォルダを作れません．' `
            -Detail @($_.Exception.Message, $saveDir) `
            -Hint @('セキュリティソフトが書き込みを止めている可能性があります．')
    }

    $script:SessionLog = Join-Path $saveDir 'start_log.txt'
    Write-Log "===== start.ps1 $script:ScriptVersion （セッション記録） ====="

    # -----------------------------------------------------
    # 解答用フォルダの決定
    # -----------------------------------------------------
    $answerPathFile = Join-Path $saveDir 'answer_dir.txt'
    $exactPattern = '^' + [regex]::Escape($expectedFolderName) + '$'

    try {
        # 再開時は前回の保存先を優先
        if (-not $answerDir -and
            (Test-Path -LiteralPath $answerPathFile -PathType Leaf)) {

            $recordedPath = ([string](
                Get-Content -LiteralPath $answerPathFile -Raw
            )).Trim()

            if ($recordedPath -and
                (Test-SafeLocalPath $recordedPath) -and
                ((Split-Path $recordedPath -Leaf) -eq $expectedFolderName) -and
                (Test-Path -LiteralPath $recordedPath -PathType Container) -and
                (Test-WritableFolder $recordedPath)) {

                $answerDir = $recordedPath
            } else {
                # 動かされていないか，候補の場所を探す
                $moved = @(
                    Find-AnswerFolders -Roots $candidateRoots -NamePattern $exactPattern |
                    Where-Object { -not (Test-SamePath $_ $recordedPath) }
                )

                if ($moved.Count -eq 1 -and (Test-WritableFolder $moved[0])) {
                    $answerDir = $moved[0]
                    $answerMovedFrom = $recordedPath
                    Write-Log "解答用フォルダの移動を検知: $recordedPath -> $answerDir"
                } else {
                    $answerPathProblem = $true
                    Write-Log "前回の解答用フォルダを利用できない: $recordedPath （候補 $($moved.Count) 件）"

                    $answerConflicts = @($moved)
                    if ($recordedPath -and (Test-Path -LiteralPath $recordedPath -ErrorAction Stop)) {
                        $answerConflicts += $recordedPath
                    }
                    if (-not $afterExit) {
                        Write-Host '[警告] 前回の解答用フォルダを確認できません．' -ForegroundColor Red
                        Write-Host $recordedPath -ForegroundColor Yellow
                        if ($moved.Count -gt 1) {
                            Write-Host '同じ名前のフォルダが複数あります．' -ForegroundColor Yellow
                            foreach ($m in $moved) { Write-Host $m -ForegroundColor Yellow }
                        }
                        Write-Host 'TA に解答用フォルダを確認してもらってください．' -ForegroundColor Yellow
                    }
                }
            }
        }

        # 既存の解答用フォルダを優先して探す
        if (-not $answerDir -and -not $answerPathProblem) {
            foreach ($root in $candidateRoots) {
                $candidate = Join-Path $root $expectedFolderName

                if (Test-Path -LiteralPath $candidate -PathType Container) {
                    if (Test-WritableFolder $candidate) {
                        $answerDir = $candidate
                    } else {
                        $answerPathProblem = $true
                        $answerConflicts += $candidate

                        Write-Host "[警告] 既存の解答用フォルダに書き込めません．" -ForegroundColor Red
                        Write-Host "-> $candidate" -ForegroundColor Yellow
                    }

                    break
                }
            }
        }

        # 退出済みの場合は，復元または TA の判断を待ってから新規作成する．
        if (-not $answerDir -and -not $answerPathProblem -and -not $afterExit) {
            foreach ($root in $candidateRoots) {
                $candidate = Join-Path $root $expectedFolderName

                if (Test-WritableFolder $candidate) {
                    $answerDir = $candidate
                    break
                } else {
                    Write-Log "作成できなかった候補: $candidate"
                }
            }
        }

        # ZIPから復元する場合も，提出先は元のフォルダを使用
        if ($answerDir -and -not (Test-WritableFolder $answerDir)) {
            Write-Host "[警告] 解答用フォルダに書き込めません．" -ForegroundColor Red
            Write-Log "書き込めない: $answerDir"
            $answerConflicts += $answerDir
            $answerDir = ''
        }
    } catch {
        Add-Warning "解答用フォルダの準備中にエラー（$($_.Exception.Message)）．"
        if ($afterExit) { Stop-WithError -Title '解答用フォルダを確認できません．' -Detail @($_.Exception.Message) }
        $answerDir = ''
    }

    if ($afterExit) {
        if (-not $answerDir -and $answerConflicts.Count -gt 0) {
            Stop-WithError -Title '使う解答用フォルダを確認してください．' -Detail $answerConflicts -Hint @('TA と，同名のフォルダが複数ないか，書き込める場所かを確認してください．')
        }
        $imagePattern = '^' + $studentId + '_[0-9]{3,}_[0-9]{6}\.jpg$'
        $imagesRemain = @(Get-ChildItem -LiteralPath $saveDir -File -Filter '*.jpg' -ErrorAction Stop |
            Where-Object { $_.Length -ge 4 -and $_.Name -match $imagePattern } |
            Select-Object -First 1).Count -gt 0
        if (-not $imagesRemain) {
            $state = Get-CaptureWorkflow $expectedFolderName
            $pendingRestoreZip = ''
            if ($state.latest) {
                $pendingRestoreZip = Find-VerifiedWorkflowZip -FolderName $expectedFolderName -AnswerDir $answerDir -Receipt $state.latest
            }
            if (-not $pendingRestoreZip) {
                if (-not (Confirm-StartWithoutPreviousImages -AnswerDir $answerDir)) { exit 0 }
                $freshAfterExit = $true
            }
        }
        if (-not $answerDir) {
            $answerDir = New-RecoveryAnswerFolder -RecordedPath $recordedPath -Roots $candidateRoots -FolderName $expectedFolderName
            if (-not $answerDir) {
                Stop-WithError -Title '解答用フォルダを作成できません．' -Hint @('TA と，書き込めるローカルの保存先を確認してください．')
            }
            Write-Log "TA の許可で解答用フォルダを再作成: $answerDir"
        }
        if ($freshAfterExit) {
            Write-Log 'TA が撮影データを復元できないことを確認．前回の画像を引き継がず新しく撮影を開始する．'
        }
    }

    $placeLabel = ''
    if ($answerDir) {
        $placeLabel = Get-PlaceLabel $answerDir
        try {
            Set-Content -LiteralPath $answerPathFile -Value $answerDir -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $saveDir 'answer_place.txt') -Value $placeLabel -Encoding UTF8
        } catch {
            Add-Warning "解答用フォルダの記録に失敗しました（$($_.Exception.Message)）．"
        }
        Write-Log "解答用フォルダ: $answerDir （$placeLabel）"
    }

    $examProof = Initialize-CaptureExam -ConfigPath (Join-Path $PSScriptRoot 'capture_exam.json') `
        -SessionDir $saveDir -Date $todayStr.Replace('_','-') -RestoringZip $pendingRestoreZip
    # 試験コードは撮影画像の下に試験ごとの印を入れ，試験後の検査で照合するためのもの．
    # 配布フォルダに capture_exam.json がないと印は入らない．試験は止めないが，正常とは扱わず TA に知らせて記録する．
    if ($examProof) {
        Write-Log "試験コード: $($examProof.challenge) / 試験日 $($examProof.exam_date) / exam_id $($examProof.exam_id)"
    } else {
        Write-Log 'WARN: 試験コード未設定（capture_exam.json がない）．撮影画像に試験コードの印が入らない'
        Add-Warning '試験コードが設定されていません（配布フォルダに capture_exam.json がありません）．撮影は続けられますが，撮影画像に試験コードの印が入りません．'
    }

    # ZIPから復元する．元ZIPの削除は撮影再開を確認してから行う．
    # -----------------------------------------------------
    $restoredCapture = $false
    if ($pendingRestoreZip) {
        Set-CaptureStage -Title '前回の撮影を復元しています' -Description '照合した ZIP から画像を戻しています．画面を閉じずに待ってください．' -Step 3

        $tempExtract = Join-Path $env:TEMP (
            'CaptureRestore_' + [guid]::NewGuid().ToString('N')
        )

        try {
            New-Item -ItemType Directory -Path $tempExtract -Force |
                Out-Null

            Expand-Archive -LiteralPath $pendingRestoreZip `
                -DestinationPath $tempExtract -Force -ErrorAction Stop

            $restoredImage = Get-ChildItem -LiteralPath $tempExtract -File -Recurse -Force |
                Where-Object { $_.Extension -in @('.jpg', '.jpeg') -and $_.Length -gt 0 } |
                Select-Object -First 1
            if (-not $restoredImage) { throw 'ZIP に撮影画像が見つかりません．' }

            Get-ChildItem -LiteralPath $tempExtract -Force |
                Where-Object { $_.Name -notin @('capture_pid.txt', 'capture_status.txt', 'answer_open_notice.flag', 'answer_open_notice.shown',
                    'capture_manifest.json', 'capture_exam_session.json', 'session.dat') } |
                ForEach-Object {
                    if ($_.Name -in @('network_warning.log', 'network_warning_ack.txt', 'exam_policy_warning.log') -and
                        (Test-Path -LiteralPath (Join-Path $saveDir $_.Name) -PathType Leaf)) { return }
                    Copy-Item -LiteralPath $_.FullName `
                        -Destination $saveDir `
                        -Recurse -Force -ErrorAction Stop
                }

            $restoredCapture = $true
            Write-Host '[復元] ZIP から撮影データを復元しました．' -ForegroundColor Green
            Write-Log "ZIP復元: $pendingRestoreZip"
        } catch {
            if ($afterExit -or $examProof) {
                Stop-WithError -Title 'ZIP から撮影データを復元できませんでした．' -Detail @($_.Exception.Message)
            }
            Add-Warning "ZIPからの復元に失敗しました（$($_.Exception.Message)）．元ZIPは削除していません．"
        } finally {
            Remove-Item -LiteralPath $tempExtract `
                -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # ZIPから復元した古い情報よりも，今回決定した保存先を優先
    try {
        Set-Content -LiteralPath (Join-Path $saveDir 'student_id.txt') `
            -Value $studentId -Encoding UTF8
    } catch {
        Stop-WithError -Title 'キャプチャ用の設定ファイルを書き込めません．' `
            -Detail @($_.Exception.Message) `
            -Hint @('セキュリティソフトが書き込みを止めている可能性があります．')
    }

    if ($answerDir) {
        try {
            Set-Content -LiteralPath $answerPathFile -Value $answerDir -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $saveDir 'answer_place.txt') -Value $placeLabel -Encoding UTF8
        } catch {}
    }
    if ($answerMovedFrom) {
        try {
            Add-Content -LiteralPath (Join-Path $saveDir 'answer_moved.log') `
                -Value "$(Get-NowText 'yyyy-MM-dd HH:mm:ss') start: $answerMovedFrom -> $answerDir" -Encoding UTF8
        } catch {}
    }

    # -----------------------------------------------------
    # キャプチャ本体の起動
    #   通常は AppData にコピーした system_core.ps1 を起動する．
    #   コピーできない PC では，このフォルダの capture.ps1 を直接起動する．
    # -----------------------------------------------------
    Set-CaptureStage -Title '撮影を開始しています' -Description '最初の画像を保存できるか確認しています．画面を閉じずに待ってください．' -Step 3
    $originCapturePath = Join-Path $PSScriptRoot 'capture.ps1'
    $secureCapturePath = Join-Path $baseDir 'system_core.ps1'
    if ($warningPending) {
        if ((Get-LiveCaptureStatus $saveDir) -and (Test-Path -LiteralPath (Join-Path $saveDir 'session.dat') -PathType Leaf)) {
            Stop-WithError -Title '開いている試験中の警告画面を解除してください．'
        }
        Confirm-CaptureWarningCleared $saveDir
        Write-Log 'TA の許可で試験中の警告を解除'
    }
    # 退出解除の前に再提出を記録し，撮影の起動途中で止まっても古い退出メニューへ戻らないようにする．
    if ($afterExit -or $ResumeSubmission -or $restoredCapture) {
        [void](Start-CaptureResubmission -FolderName $expectedFolderName -WithoutPreviousImages:$freshAfterExit)
        Write-Log '再提出に向けて再開'
    }
    $resumingNoSubmission = $false
    $resumeApprovalId = ''
    if ($afterExit) {
        # 順番：① TA の許可を記録 → ② 退出の目印を「再開中（exit.resuming）」に切り替え → ③ 撮影を起動
        #       → ④ 撮影が動いたことを確かめてから再開を記録し，exit.resuming を外す．
        # 途中で止まっても exit.confirmed か exit.resuming が残り，次の起動では新しい TA の許可が要る（許可は使い回さない）．
        $resumingNoSubmission = (Get-CaptureExitReason $expectedFolderName) -eq 'no_submission'
        $resumeApprovalId = [guid]::NewGuid().ToString('N')
        Write-Log "TA の許可: 再開 / 許可番号 $resumeApprovalId / 退出の種類 $(Get-CaptureExitReason $expectedFolderName)"
        if ($resumingNoSubmission) {
            try {
                Add-CaptureNoSubmissionEvent -FolderName $expectedFolderName -Event 'ta_approved_resume' -Data @{ approval_id = $resumeApprovalId }
            } catch {
                Stop-WithError -Title 'TA の許可を記録できませんでした' -Detail @($_.Exception.Message) `
                    -Hint @('試験は再開していません（退出の状態のままです）．TA が記録の場所を確認します．')
            }
        }
        try {
            [void](Enter-CaptureResume -FolderName $expectedFolderName -ApprovalId $resumeApprovalId)
        } catch {
            Stop-WithError -Title '再開の準備ができませんでした' -Detail @($_.Exception.Message) `
                -Hint @('試験は再開していません（退出の状態のままです）．TA がもう一度 1_start.bat から許可してください．')
        }
        Write-Log 'TA の許可で退出の目印を「再開中」に切り替え（撮影の再開を確かめるまで残す）'
    }

    $pidFile = Join-Path $saveDir 'capture_pid.txt'
    $scriptRecordFile = Join-Path $saveDir 'capture_script.txt'
    $statusFile = Join-Path $saveDir 'capture_status.txt'

    $approvalPipe = $null
    $running = @()
    try {
        $running = @(Get-CaptureProcesses -TargetPaths @($secureCapturePath, $originCapturePath))
    } catch {
        Add-Warning "起動中のキャプチャを確認できませんでした（$($_.Exception.Message)）．前回のプロセス番号で確認します．"
        # 代替：前回記録したプロセス番号がまだ動いていれば，それを使う
        try {
            if (Test-Path -LiteralPath $pidFile -PathType Leaf) {
                $oldPid = 0
                if ([int]::TryParse(([string](Get-Content -LiteralPath $pidFile -Raw)).Trim(), [ref]$oldPid) -and $oldPid -gt 0) {
                    $p = Get-Process -Id $oldPid -ErrorAction SilentlyContinue
                    if ($p -and $p.ProcessName -eq 'powershell') {
                        $running = @([pscustomobject]@{ ProcessId = $oldPid })
                    }
                }
            }
        } catch {}
    }

    if ($running.Count -gt 1) {
        Stop-WithError -Title 'キャプチャのプロセスが複数見つかりました．' `
            -Hint @('撮影データを確認できるよう，このまま TA を呼んでください．')
    }

    if ($running.Count -eq 1) {
        $captureProcess = Get-Process -Id $running[0].ProcessId -ErrorAction SilentlyContinue
        if (-not $captureProcess) {
            Stop-WithError -Title 'キャプチャのプロセスが終了しました．'
        }
        Write-Host '[確認] 起動済みのキャプチャの状態を確認しています...' -ForegroundColor Cyan
        try {
            Set-Content -LiteralPath $pidFile -Value $captureProcess.Id -Encoding ASCII
        } catch {}
        Write-Log "既存のキャプチャを確認: PID $($captureProcess.Id)"
    } else {
        if (-not (Test-Path -LiteralPath $originCapturePath -PathType Leaf)) {
            Stop-WithError -Title 'capture.ps1 が見つかりません．' `
                -Detail @($originCapturePath) `
                -Hint @('プロ概論実技試験用システム_Windows フォルダの中身がそろっているか確認してください．')
        }

        $launchPath = $secureCapturePath
        try {
            Copy-Item -LiteralPath $originCapturePath `
                -Destination $secureCapturePath `
                -Force -ErrorAction Stop
        } catch {
            if ($_.CategoryInfo.Category -in @('PermissionDenied', 'SecurityError') -or
                (Test-LooksLikeAntivirus $_.Exception.Message)) {
                Stop-WithError -Title 'キャプチャ本体を AppData に配置できませんでした．' `
                    -Detail @($_.Exception.Message) `
                    -Hint @('TA は学校の IT 管理担当にエラーと端末のセキュリティ設定を確認してください．')
            }
            Add-Warning "キャプチャ本体を AppData にコピーできなかったため，プロ概論実技試験用システム_Windows の capture.ps1 を直接使います（$($_.Exception.Message)）．"
            $launchPath = $originCapturePath
        }

        try {
            Set-Content -LiteralPath $scriptRecordFile -Value $launchPath -Encoding UTF8
        } catch {}
        Set-Content -LiteralPath $statusFile -Value 'STATE=STARTING' -Encoding UTF8

        Write-Host "[処理中] キャプチャを起動しています（数秒〜十数秒かかります）..." -ForegroundColor Cyan

        $psExe = Join-Path $PSHOME 'powershell.exe'
        $captureStartInfo = New-Object System.Diagnostics.ProcessStartInfo
        $captureStartInfo.FileName = $psExe
        $captureStartInfo.WorkingDirectory = $PSHOME
        $captureStartInfo.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $launchPath + '"'
        $captureStartInfo.UseShellExecute = $false
        $captureStartInfo.RedirectStandardInput = $true
        $captureStartInfo.CreateNoWindow = $true

        $captureProcess = $null
        try {
            $captureProcess = [System.Diagnostics.Process]::Start($captureStartInfo)
            if (-not $captureProcess) { throw '撮影用プロセスを起動できませんでした．' }
            $approvalPipe = $captureProcess.StandardInput
        } catch {
            Stop-WithError -Title 'キャプチャを起動できませんでした．' `
                -Detail @($_.Exception.Message) `
                -Hint @('セキュリティ設定による制限が疑われる場合，TA は学校の IT 管理担当に確認してください．')
        }

        try {
            Set-Content -LiteralPath $pidFile -Value $captureProcess.Id -Encoding ASCII
        } catch {}
        Write-Log "キャプチャ起動: PID $($captureProcess.Id) / $launchPath"
    }

    try {
        $statusInfo = Wait-CaptureReady -Process $captureProcess -StatusPath $statusFile -ApprovalPipe $approvalPipe
    } finally {
        if ($approvalPipe) { $approvalPipe.Dispose() }
    }
    switch ($statusInfo['STATE']) {
        'CANCELLED' { exit 0 }
        'APPROVAL_UNAVAILABLE' {
            Stop-WithError -Title '前回の撮影が承認待ちです．' -Hint @('以前の起動画面で操作を終えてください．見当たらない場合は TA が確認してください．')
        }
        'FATAL' {
            Stop-WithError -Title 'キャプチャ本体がエラーで止まりました．' `
                -Detail @([string]$statusInfo['ERROR'], "診断ログ： $(Join-Path $env:TEMP 'capture_debug.log')")
        }
        'EXITED' {
            Stop-WithError -Title 'キャプチャ本体が終了しました．' `
                -Detail @("終了コード： $($statusInfo['EXITCODE'])", "診断ログ： $(Join-Path $env:TEMP 'capture_debug.log')") `
                -Hint @('セキュリティ設定による制限が疑われる場合，TA は学校の IT 管理担当に確認してください．')
        }
        'UNVERIFIED' {
            Stop-WithError -Title '最初の撮影画像を保存したことを確認できませんでした．' `
                -Hint @('キャプチャのプロセスは動作中です．撮影状況を TA に確認してもらってください．')
        }
    }

    $captureMode = [string]$statusInfo['MODE']
    Write-Log "撮影を確認: PID $($captureProcess.Id) / MODE=$captureMode / $($statusInfo['WIN32'])"
    if ($resumeApprovalId) {
        # 撮影が動いたことを確かめた → 再開を記録し，同じ許可の「再開中」の目印を外す．
        if ($resumingNoSubmission) {
            try {
                Add-CaptureNoSubmissionEvent -FolderName $expectedFolderName -Event 'resumed_by_ta' -Data @{ capture_pid = $captureProcess.Id; approval_id = $resumeApprovalId }
            } catch {
                Add-Warning "未提出終了の記録に撮影の再開を書き込めませんでした（$($_.Exception.Message)）．"
            }
        }
        try {
            Complete-CaptureResume -FolderName $expectedFolderName -ApprovalId $resumeApprovalId
            Write-Log "TA の許可による再開が完了 / 許可番号 $resumeApprovalId"
        } catch {
            Add-Warning "再開の記録を完了できませんでした（$($_.Exception.Message)）．提出の前に TA が確認してください．"
        }
    }

    if ($answerDir -and $statusInfo['STATE'] -eq 'RUNNING') {
        try {
            $state = Get-CaptureWorkflow $expectedFolderName
            if ($state.resubmission) {
                if ($statusInfo['SNAPSHOT'] -ne 'ATOMIC') {
                    throw '再提出に必要な版の撮影が起動していることを確認できません．'
                }
                Remove-CaptureResubmissionZips -FolderName $expectedFolderName -AnswerDir $answerDir -State $state
            }
        } catch {
            Add-Warning "前回の提出状態の整理を完了できませんでした（$($_.Exception.Message)）．"
        }
    }

    try {
        attrib +h $baseDir | Out-Null
    } catch {}

    # -----------------------------------------------------
    # 最終案内
    # -----------------------------------------------------
    $readyTitle = '撮影を開始しました'
    if ($freshAfterExit) { $readyTitle = '新しく撮影を開始しました' }
    elseif ($restoredCapture -or $afterExit -or $ResumeSubmission) { $readyTitle = '撮影を再開しました' }

    if ($answerDir) {
        Set-CaptureStage -Title $readyTitle -Description '画面上部のバー（黒地に緑の文字）に，自分の学籍番号と撮影枚数が出ていることを確認してください．' -Tone Success -Step 4
        Write-CaptureCallout -Tone Success -Title '確認すること（画面上部のバー）' -Lines @(
            "[$studentId] 試験中: ○枚 (時刻) と表示されていれば撮影できています．",
            '枚数が増えないときや赤いバーになったときは，手を挙げて TA を呼んでください．'
        )
        $folderLines = @("$placeLabel の「$expectedFolderName」", '解答ファイルはこのフォルダの中に保存します．フォルダの場所と名前は変えないでください．')
        if ($answerMovedFrom) { $folderLines += '移動後の解答用フォルダが見つかったので，こちらを使います．' }
        Write-CaptureCallout -Tone Info -Title '解答用フォルダ（保存場所）' -Lines $folderLines
        Write-CaptureCallout -Tone Info -Title '提出するとき' -Lines @('解答を保存してエディタを閉じ，2_submit.bat を開きます（問題用紙「③ 提出・退室」）．')
        Write-CaptureDetail $answerDir
    } else {
        Set-CaptureStage -Title $readyTitle -Description '撮影は続いています．解答用フォルダを確認するため，手を挙げて TA を呼んでください．' -Tone Warning -Step 4 -Action TA -Guide '4-6'
    }
    if ($freshAfterExit) { Write-CaptureCallout -Tone Warning -Lines @('TA の許可を受け，この時点からの画像を撮影しています．') }
    if ($captureMode -eq 'LIMITED') { Write-CaptureCallout -Tone Warning -Lines @('簡易モードで撮影しています．TA は画面全体が写っていることを確認してください．') }
    if ($script:Warnings.Count -gt 0) { Write-CaptureCallout -Tone Warning -Title 'TA に伝えてほしい注意' -Lines $script:Warnings }

    Write-Log "起動完了 (警告 $($script:Warnings.Count) 件)"

    # 正常起動後にボタンまたは時間経過で解答用フォルダを開く．
    if ($answerDir) {
        $openReason = Wait-ForFolderOpen
        try {
            Write-Log "解答用フォルダを開く: $openReason / $answerDir"
            Open-CaptureAnswerFolder -Path $answerDir -SessionDir $saveDir
        } catch {
            Write-Log "解答用フォルダを開けませんでした: $($_.Exception.Message)"
            Write-CaptureCallout -Tone Warning -Title '解答用フォルダを自動で開けませんでした' -Lines @(
                "エクスプローラーで次のフォルダを開いてください：$answerDir",
                '見つからないときは，手を挙げて TA を呼んでください．'
            )
            Wait-CaptureClose
        }
    } else {
        Wait-CaptureClose
    }
    exit 0

} catch {
    $pos = ''
    try { $pos = $_.InvocationInfo.PositionMessage } catch {}
    $hint = @()
    if (Test-LooksLikeAntivirus "$($_.Exception.Message)") {
        $hint += 'セキュリティ設定による制限が疑われます．TA は学校の IT 管理担当に確認してください．'
    }
    Stop-WithError -Title '予期しないエラーが発生しました．' `
        -Detail @($_.Exception.Message, $pos) -Hint $hint
} finally {
    if ($workflowLock) { $workflowLock.Dispose() }
}
