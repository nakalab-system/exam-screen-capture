#requires -Version 5.1
# =========================================================
# 提出（2_submit.bat から呼ばれる）
#   版: 2026.12.06e
#   1. 提出前チェック（ここではまだキャプチャを止めない）
#      回収システム (ExamSystem の checker/main.py・signature.py・usb_watcher.py) で
#      「再提出」になる項目を先に調べ，直せるものはその場で直す
#   2. 提出用 ZIP を解答用フォルダへ
#   3. USB メモリへのコピー（自動コピー＋検証／自分でドラッグ）
# =========================================================
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------
# 解答ファイルの拡張子．どの試験でも .py と .cpp の両方に対応する
# ---------------------------------------------------------
$AnswerExts = @('.py', '.cpp')
$KnownCodeExts = @('.py', '.cpp', '.c', '.cc', '.cxx', '.java', '.js', '.rb')

# 回収側 config.yaml と同じ値（変えたときはここも合わせる）
$SignatureIdLabels    = @('学籍番号')
$SignatureNameLabels  = @('氏名')
$SignaturePlaceholders = @('XX238XXX', '2X238XXX', 'XXXX', 'ＸＸＸＸ', '〇〇', '○○')
$StarterNamePrefix     = '^(?:XX238XXX|2X238XXX)'
$MaxSubmissionMB      = 1000
$MaxSubmissionFiles   = 2000

$script:ScriptVersion = '2026.12.06e'

if (-not (Get-Command Set-CaptureStage -ErrorAction SilentlyContinue)) {
    & (Join-Path $PSScriptRoot 'launch.ps1') -Mode Submit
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

function Format-Time {
    param([datetime]$Time)
    return $Time.ToString('HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
}

$script:TempLog = Join-Path $env:TEMP 'CaptureSystem_submit.log'
# 学生ごとの提出ログ（提出状態 workflow.json と同じ場所）．TEMP が消されても教員が追えるようにする．
# 提出 ZIP には入れない（試験後の検証は ZIP 内の項目を決まった名前に限っているため）．
$script:SessionLog = ''
$script:RunId = 'submit#' + [guid]::NewGuid().ToString('N').Substring(0, 6) + "/pid$PID"
$script:CaptureStopped = $false
$script:CaptureStateKnown = $false   # 撮影の状態を確かめたあとだけ，エラー画面に撮影の状態を出す
$script:ExitUnconfirmed = $false     # 退出確定後に撮影の終了を確認できなかった
$script:ZipCreatedNote = @()         # 直前に作った提出用 ZIP の案内（USB 待ちの画面に出す）
$script:UsbResultView = $null        # USB 提出の結果画面（確認から戻ったときに出し直す）
$script:ZipCreatedDetail = ''        # ZIP 作成直後の撮影の状態（TA 向けの詳細欄に出す）
$script:LastCaptureStateDetail = ''
$script:ActiveSessionDir = ''
$script:FixBackupDir = ''            # 自動修正の前の解答を残す場所（学生別の記録フォルダ）
$script:SubmissionHistoryRoot = Join-Path $env:LOCALAPPDATA 'Microsoft\CaptureSystemSubmissionHistory'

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

function ConvertTo-HalfWidth {
    # 全角英数字・記号（IMEオンのまま入力）を半角にする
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

function Get-ExamBluetoothState {
    # Bluetooth を無効化する操作は行わず，Windows が報告する無線の状態を読む．
    if ($script:examRadioUnavailable) { return 'Unknown' }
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
        if (-not $script:examRadioTask.Wait(500)) { return 'Unknown' }
        $radios = $script:examRadioTask.Result
        $script:examRadioTask = $null
        $bluetooth = @($radios | Where-Object { $_.Kind -eq 'Bluetooth' })
        if (@($bluetooth | Where-Object { $_.State -eq 'On' }).Count) { return 'On' }
        if (@($bluetooth | Where-Object { $_.State -eq 'Unknown' }).Count) { return 'Unknown' }
        return 'Off'
    } catch {
        $script:examRadioUnavailable = $true
        return 'Unknown'
    }
}

function Wait-ForEditorsToClose {
    $waited = $false
    $feedback = ''
    while ($true) {
        $bluetooth = Get-ExamBluetoothState
        if ($bluetooth -eq 'On') { $script:submitBluetoothConfirmed = $false }
        $items = @(if ($bluetooth -eq 'On') {
            [pscustomobject]@{
                Title = 'Bluetooth をオフにする'
                Instruction = 'タスクバー右下のクイック設定で Bluetooth をオフにしてください．'
                Settings = 'ms-settings:bluetooth'; ConfirmRadio = ''; Note = ''; Windows = @()
            }
        } elseif ($bluetooth -eq 'Unknown' -and -not $script:submitBluetoothConfirmed) {
            [pscustomobject]@{
                Title = 'Bluetooth の設定を確認する'
                Instruction = '「設定を開く」を押し，Bluetooth がオフであることを確認してください．'
                Settings = 'ms-settings:bluetooth'; ConfirmRadio = 'Bluetooth'; Note = ''; Windows = @()
            }
        })
        $processes = @(Get-Process -ErrorAction Stop)
        $aiIds = @(Get-ExamAiApplications -Processes $processes | ForEach-Object Id)
        $items += @(Get-CaptureApplicationReview -Processes $processes -AiIds $aiIds)
        if ($items.Count -eq 0) { return $waited }

        $waited = $true
        $reply = Read-CaptureReview -Items $items -Title '提出の準備' -Cancel '提出をやめる' -Feedback $feedback -CanRetainSubmission:([bool]$script:ActiveWorkflow.latest)
        if ($reply.RetainSubmission) {
            Exit-KeepingSubmission
            continue
        }
        if ($reply.Cancelled) {
            Write-Log '提出前の確認で中止'
            Set-CaptureStage -Title '提出を中止しました' -Description 'まだ提出していません．準備ができたら，もう一度 2_submit.bat を開いてください．' -Guide '4-1'
            Write-CaptureStateCallout
            Wait-CaptureClose
            if ($script:CaptureStopped) { exit 3 }
            exit 2
        }
        if ($reply.Checked -contains 'Bluetooth') {
            $script:submitBluetoothConfirmed = $true
            Write-Log '学生が Bluetooth のオフを確認'
        }
        $feedback = $reply.Feedback
    }
}

function Write-SubmissionAttempt {
    param([string]$FolderName)
    $historyDir = Join-Path $script:SubmissionHistoryRoot $FolderName
    try {
        $completed = 0
        if (Test-Path -LiteralPath $historyDir -PathType Container -ErrorAction Stop) {
            $completed = @(Get-ChildItem -LiteralPath $historyDir -Filter '*.zip.ok' -File -Force -ErrorAction Stop).Count
        }
        $attempt = $completed + 1
        if ($attempt -ge 2) {
            Write-CaptureCallout -Tone Warning -Title "この PC では $attempt 回目の提出（再提出）です" -Lines @('2 回目以降は 1 回につき 5% 減点されます．採点するのは最後の提出です．')
        } else {
            Write-CaptureCallout -Tone Info -Lines @('この PC では 1 回目の提出です（2 回目以降は 1 回につき 5% 減点．最後の提出を採点します）．')
        }
    } catch {
        Write-Log "提出回数の確認に失敗: $($_.Exception.Message)"
        Write-CaptureCallout -Tone Warning -Lines @('この PC の提出回数を確認できませんでした．')
    }
}

function Save-SubmissionReceipt {
    param([string]$FolderName, [string]$ZipName)
    $historyDir = Join-Path $script:SubmissionHistoryRoot $FolderName
    $receipt = Join-Path $historyDir "$ZipName.ok"
    try {
        [void](New-Item -Path $historyDir -ItemType Directory -Force -ErrorAction Stop)
        # ZIP ごとに 1 ファイルだけ作る．USB コピーのやり直しは重複して数えない．
        $stream = [System.IO.File]::Open($receipt, [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
        $stream.Dispose()
        return $true
    } catch {
        # 画面への表示は呼び出し側で，USB の結果と一緒に出す．
        Write-Log "提出回数の記録に失敗: $receipt / $($_.Exception.Message)"
        return $false
    }
}

function Assert-CaptureReadyForSubmission {
    param([string]$SaveDir, [switch]$PassStatus)
    $live = Get-LiveCaptureStatus $SaveDir
    if (-not $live -or $live.STATE -ne 'RUNNING' -or $live.SNAPSHOT -ne 'ATOMIC') {
        $script:CaptureStopped = -not $live
        if ($live) {
            # 撮影のプロセスはあるが，撮影中（RUNNING）でないか，この版の提出に必要な撮影ではない．学生には直せない．
            # 撮影が続いているとは言い切れないので，撮影の状態の表示は出さない．
            $script:CaptureStateKnown = $false
            Stop-WithError -Title '撮影の状態を確認できません' `
                -Detail @("STATE=$($live.STATE) / MODE=$($live.MODE) / SNAPSHOT=$($live.SNAPSHOT) / VERSION=$($live.VERSION)") `
                -Hint @('撮影の画面（上部のバー）はそのままにしてください．TA が撮影の状態と版を確認します．')
        }
        # 状態ファイルやプロセスを確認できない．1_start.bat は動作中の撮影があればそれを引き継ぐので，開き直しても安全．
        $script:CaptureStateKnown = $false
        Stop-WithError -SelfFix -Guide '4-5' -Title '撮影が動いていることを確認できません' `
            -Detail @('撮影の状態ファイルが見つからないか，記録されたプロセスが終了しています．') `
            -Hint @(
                'この画面を閉じて，1_start.bat を開いてください．撮影が止まっていれば再開し，動いていればそのまま引き継ぎます（前の撮影画像は残っています）．',
                '画面上部のバーで撮影枚数が増えることを確かめてから，もう一度 2_submit.bat を開いてください．'
            )
    }
    if ($PassStatus) { return $live }
}

function Get-CaptureStateLine {
    # いまの撮影の状態を確かめて，学生向けの1行にする．状態は詳細欄とログにも残す．
    param([string]$SaveDir, [switch]$StoppedByTa, [string]$Context)
    # 状態を読めなくても，ZIP の結果の案内は止めない．
    $live = $null
    $readFailed = $false
    try { $live = Get-LiveCaptureStatus $SaveDir } catch { $readFailed = $true; Write-Log "撮影の状態を確認できません: $($_.Exception.Message)" }
    $state = $(if ($readFailed) { '状態を読めない' } elseif ($live) { "STATE=$($live.STATE)" } else { 'プロセスを確認できない' })
    $script:LastCaptureStateDetail = "撮影の状態（$Context）: $state"
    Write-Log "${Context}の撮影の状態: $state"
    Write-CaptureDetail $script:LastCaptureStateDetail
    if ($live -and $live.STATE -eq 'RUNNING') {
        if ($StoppedByTa) { return '撮影はまだ続いています（TA が確認します）．' }
        return '撮影は続いています．'
    }
    if (-not $live -and -not $readFailed -and $StoppedByTa) { return '撮影は止まっています（TA の承認で止めました）．' }
    return '撮影が動いていることを確認できません（手を挙げて TA を呼んでください）．'
}

function Write-CaptureStateCallout {
    # 画面を出すその時点の撮影の状態を確かめて伝える．前に調べた結果は使わない．
    #   撮影中（RUNNING）→ 緑「撮影は続いています」  プロセスなし → 橙「確認できません」
    #   プロセスはあるが撮影中でない・セッションが未確定（画面の二重起動など）→ 何も言わない
    #   -OnlyProblems : 撮影中のときは何も出さない（ふだんの画面を散らかさない）
    param([switch]$OnlyProblems)
    $live = $null
    $known = $false
    if ($script:ActiveSessionDir) {
        try {
            $live = Get-LiveCaptureStatus $script:ActiveSessionDir
        } catch {
            # 状態を読めないときは「確認できない」として扱い，案内を出す．
            Write-Log "撮影の状態を確認できません: $($_.Exception.Message)"
            $live = $null
        }
        $known = $true
    } elseif ($script:CaptureStateKnown -and $script:CaptureStopped) {
        $known = $true   # 今日の撮影の記録そのものがない
    }
    if (-not $known) { return }
    $state = $(if ($live) { "STATE=$($live.STATE)" } else { 'プロセスを確認できない' })
    if ($live -and $live.STATE -eq 'RUNNING') {
        if ($OnlyProblems) { return }
        Write-CaptureDetail "撮影の状態: $state"
        Write-CaptureCallout -Tone Success -Title '撮影は続いています' -Lines @('撮影したデータは消していません．')
        return
    }
    Write-CaptureDetail "撮影の状態: $state"
    Write-Log "画面表示時の撮影の状態: $state"
    if ($OnlyProblems) {
        Write-CaptureCallout -Tone Warning -Title '撮影が動いていることを確認できません' -Lines @(
            'これまでに撮影したデータは消していません．',
            '画面上部のバーで撮影枚数が増えているか確かめ，増えていなければ手を挙げて TA を呼んでください．'
        )
    } elseif (-not $live) {
        Write-CaptureCallout -Tone Warning -Title '撮影が動いていることを確認できません' -Lines @('これまでに撮影したデータは消していません．')
    }
}

function Stop-WithError {
    # 原因を画面に出したまま終了する．
    #   既定      : TA を呼ぶ表示（赤）．-Hint は補足として学生にも見せる．
    #   -SelfFix  : 学生が自分で対処できる表示（橙）．-Hint は「やること」として見せる．
    #   -Items    : 学生が直す項目の一覧（提出前に直す項目など）．
    #   -Detail   : 例外の文言やパスなど TA・教員向けの情報で，詳細欄とログにだけ出す．
    param(
        [string]$Title,
        [string[]]$Detail = @(),
        [string[]]$Hint = @(),
        [string[]]$Items = @(),
        [switch]$SelfFix,
        [string]$Guide = ''
    )
    if ($Guide -eq 'none') { $Guide = '' }      # エラーの画面では「エラーが出た場合」を案内する
    $kind = $(if ($SelfFix) { 'SELF' } else { 'TA' })
    Write-Log ("FATAL[$kind]: $Title / 項目: $(@($Items | Where-Object { $_ }) -join ' / ')" +
        " / 詳細: $(@($Detail | Where-Object { $_ }) -join ' / ') / 案内: $(@($Hint | Where-Object { $_ }) -join ' / ')")

    if ($SelfFix) {
        Set-CaptureStage -Title $Title -Description '次の手順で対処できます．うまくいかないときは，手を挙げて TA を呼んでください．' -Tone Warning -Action Self -Guide $Guide
    } else {
        Set-CaptureStage -Title $Title -Description '手を挙げて TA を呼び，この画面を見せてください．画面は閉じずにそのままにしてください．' -Tone Error -Guide $Guide
    }
    Write-CaptureStateCallout
    if (@($Items | Where-Object { $_ }).Count) { Write-CaptureCallout -Tone Error -Title '直す必要がある項目' -Lines @($Items | ForEach-Object { "・$_" }) }
    if (@($Hint | Where-Object { $_ }).Count) {
        if ($SelfFix) {
            Write-CaptureCallout -Tone Warning -Title 'やること' -Lines $Hint
        } else {
            Write-CaptureCallout -Tone Info -Title '補足' -Lines $Hint
        }
    }
    foreach ($d in $Detail) {
        if ($d) { Write-CaptureDetail "原因: $d" }
    }
    Write-CaptureDetail "提出ログ　$script:TempLog"
    if ($script:SessionLog) { Write-CaptureDetail "提出ログ（学生別）　$script:SessionLog" }
    if ($SelfFix) { Wait-CaptureClose } else { Wait-CaptureClose -KeepForTa }
    exit 1
}

# =========================================================
# パス判定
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

function Test-IsUnderPath {
    param([string]$Path, [string]$Root)
    $np = Normalize-Path $Path
    $nr = Normalize-Path $Root
    if (-not $np -or -not $nr) { return $false }
    return $np.StartsWith($nr + '\', [System.StringComparison]::OrdinalIgnoreCase)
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

    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (-not [System.IO.Path]::IsPathRooted($Path)) { return $false }
    if ($Path.StartsWith('\\')) { return $false }
    if (Test-IsOneDrivePath $Path) { return $false }
    return $true
}

function Get-DownloadsPath {
    $downloads = Join-Path $env:USERPROFILE 'Downloads'
    try {
        $reg = Get-ItemProperty -Path `
            'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' `
            -Name '{374DE290-123F-4565-9164-39C4925E467B}' `
            -ErrorAction Stop
        $registeredDownloads = [string]$reg.'{374DE290-123F-4565-9164-39C4925E467B}'
        if ($registeredDownloads) {
            $downloads = [Environment]::ExpandEnvironmentVariables($registeredDownloads)
        }
    } catch {}
    return $downloads
}

function Get-CandidateAnswerRoots {
    $roots = @()

    $shellDesktop = [Environment]::GetFolderPath('Desktop')
    $shellDesktopIsOneDrive = Test-IsOneDrivePath $shellDesktop

    if (Test-SafeLocalPath $shellDesktop) { $roots += $shellDesktop }
    if (-not $shellDesktopIsOneDrive) {
        $trueDesktop = Join-Path $env:USERPROFILE 'Desktop'
        if (Test-SafeLocalPath $trueDesktop) { $roots += $trueDesktop }
    }

    $downloads = Get-DownloadsPath
    if (Test-SafeLocalPath $downloads) { $roots += $downloads }

    $roots += 'C:\ExamSystem'
    $roots += (Join-Path $env:LOCALAPPDATA 'Microsoft\CaptureAnswers')

    $roots |
        Where-Object { Test-SafeLocalPath $_ } |
        Select-Object -Unique
}

function Get-PlaceLabel {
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
        Label = 'AppData の奥'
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

function Find-AnswerFolders {
    # 候補の場所の直下と，その1つ下まで探す
    param(
        [string[]]$Roots,
        [string]$NamePattern
    )

    $result = @()
    foreach ($root in $Roots) {
        try {
            if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
            $level1 = @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue)
            foreach ($d in $level1) {
                if ($d.Name -match $NamePattern) {
                    $result += $d.FullName
                    continue
                }
                try {
                    $level2 = @(Get-ChildItem -LiteralPath $d.FullName -Directory -Force -ErrorAction SilentlyContinue)
                    foreach ($d2 in $level2) {
                        if ($d2.Name -match $NamePattern) { $result += $d2.FullName }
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

function Get-AnswerDirProblem {
    # 解答用フォルダとして使えるか．使えなければ理由を返す
    param(
        [string]$Path,
        [string]$ExpectedName,
        [string]$BaseDir
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return '記録が空です' }
    if (-not [System.IO.Path]::IsPathRooted($Path)) { return '場所の記録が不正です' }
    if ($Path.StartsWith('\\')) { return 'ネットワーク上の場所は使えません' }
    if (Test-IsOneDrivePath $Path) { return 'OneDrive の中は使えません' }
    if ((Split-Path $Path -Leaf) -ne $ExpectedName) { return "フォルダ名が $ExpectedName ではありません" }
    if (Test-IsUnderPath $Path $BaseDir) { return 'キャプチャ用の場所の中です' }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return 'MISSING' }
    return ''
}

# =========================================================
# キャプチャプロセス
# =========================================================
function Test-CommandLineMatches {
    param([string]$CommandLine, [string[]]$TargetPaths)
    if (-not $CommandLine) { return $false }
    foreach ($t in $TargetPaths) {
        if ($t -and $CommandLine.IndexOf($t, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
            return $true
        }
    }
    return $false
}

function Get-CaptureProcesses {
    param([string[]]$TargetPaths)

    Get-CimInstance -ClassName Win32_Process `
        -Filter "Name = 'powershell.exe'" `
        -ErrorAction Stop |
        Where-Object { Test-CommandLineMatches $_.CommandLine $TargetPaths }
}

function Stop-CaptureProcess {
    param(
        [string[]]$TargetPaths,
        [string]$SessionDir
    )

    $pidFile = Join-Path $SessionDir 'capture_pid.txt'
    $captureProcessId = 0
    if (Test-Path -LiteralPath $pidFile -PathType Leaf) {
        $rawId = ([string](Get-Content -LiteralPath $pidFile -Raw)).Trim()
        [void][int]::TryParse($rawId, [ref]$captureProcessId)
    }

    $running = @()
    $cimOk = $true
    try {
        $running = @(Get-CaptureProcesses -TargetPaths $TargetPaths)
    } catch {
        $cimOk = $false
        Write-Log "CIM 不可: $($_.Exception.Message)"
    }

    if ($cimOk) {
        # start.ps1が記録したPIDも照合する
        if ($captureProcessId -gt 0) {
            $recordedProcess = $null
            try {
                $recordedProcess = Get-CimInstance `
                    -ClassName Win32_Process `
                    -Filter "ProcessId = $captureProcessId" `
                    -ErrorAction Stop
            } catch {}

            if ($recordedProcess -and
                (Test-CommandLineMatches $recordedProcess.CommandLine $TargetPaths) -and
                -not @($running | Where-Object { $_.ProcessId -eq $captureProcessId }).Count) {
                $running += $recordedProcess
            }
        }

        foreach ($process in $running) {
            Write-Host "[処理中] キャプチャを停止しています..." -ForegroundColor Cyan

            $result = Invoke-CimMethod `
                -InputObject $process `
                -MethodName Terminate `
                -ErrorAction Stop

            if ($result.ReturnValue -ne 0) {
                throw "キャプチャの停止に失敗しました．PID: $($process.ProcessId)"
            }
            $script:CaptureStopped = $true
        }

        # 停止を確認してから圧縮する
        for ($i = 0; $i -lt 20; $i++) {
            $remaining = @(Get-CaptureProcesses -TargetPaths $TargetPaths)
            if ($remaining.Count -eq 0) {
                $script:CaptureStopped = $true
                return
            }
            Start-Sleep -Milliseconds 250
        }
        throw 'キャプチャプロセスが終了したことを確認できません．'
    }

    # 代替：記録したプロセス番号で止める（CIM が使えない PC 向け）
    Write-Host '[注意] 簡易モードでキャプチャを停止します．' -ForegroundColor Yellow
    if ($captureProcessId -gt 0) {
        $p = Get-Process -Id $captureProcessId -ErrorAction SilentlyContinue
        if ($p -and $p.ProcessName -eq 'powershell') {
            Write-Host "[処理中] キャプチャを停止しています..." -ForegroundColor Cyan
            Stop-Process -Id $captureProcessId -Force -ErrorAction Stop
            try { [void]$p.WaitForExit(5000) } catch {}
            if (-not $p.HasExited) {
                throw 'キャプチャプロセスが終了したことを確認できません．'
            }
        }
    }
    $script:CaptureStopped = $true
}

function Read-SubmissionTaAction {
    param([System.Collections.IDictionary]$Choices)

    $pin = Read-CaptureTaApproval -Title 'TA 用の操作を開く' -Description 'TA 用 USB を挿し，PIN を入力してください．' -Back '提出画面に戻る'
    if ($null -eq $pin) { return }
    $pin.Dispose()
    Write-Log 'TA 用の操作を認証'
    Set-CaptureStage -Title 'TA 用の操作' -Description '必要な操作を選んでください．' -Tone Warning -Guide 'none'
    $choicesWithBack = [ordered]@{ back = '提出画面に戻る' }
    foreach ($choice in $Choices.GetEnumerator()) { $choicesWithBack[$choice.Key] = $choice.Value }
    return (Read-CaptureChoice -Text '' -Choices $choicesWithBack)
}

# =========================================================
# ZIPの内容を検査
# =========================================================
function Test-ZipArchive {
    param([string]$ZipPath)

    $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)

    try {
        $entries = @(
            $archive.Entries |
            Where-Object { $_.Name }
        )

        if ($entries.Count -eq 0) {
            return $false
        }

        $images = @(
            $entries |
            Where-Object {
                $_.FullName -match '(?i)\.(jpg|jpeg)$'
            }
        )

        return ($images.Count -gt 0)
    } finally {
        $archive.Dispose()
    }
}

# =========================================================
# 回収システムと同じ判定（ExamSystem の checker / _system）
# =========================================================
function Test-IsOsJunk {
    # _system/os_junk.py と同じ：OS が勝手に作るものは無いものとして扱う
    param([string]$Name, [bool]$IsDir)
    $n = $Name.ToLowerInvariant()
    if ($n.StartsWith('._')) { return $true }
    if (-not $IsDir -and @('.ds_store', '.volumeicon.icns', 'thumbs.db', 'desktop.ini') -contains $n) { return $true }
    if ($IsDir -and @('.spotlight-v100', '.trashes', '.fseventsd', '.temporaryitems', '__macosx') -contains $n) { return $true }
    return $false
}

function Test-IsAnswerExt {
    param([string]$Extension)
    if (-not $Extension) { return $false }
    return ($AnswerExts -contains $Extension.ToLowerInvariant())
}

function Get-AnswerFiles {
    # 解答用フォルダ直下の解答ファイル（回収側が「コード」として数えるもの）
    param([string]$Dir)
    @(Get-ChildItem -LiteralPath $Dir -File -Force -ErrorAction SilentlyContinue |
        Where-Object { (Test-IsAnswerExt $_.Extension) -and -not (Test-IsOsJunk $_.Name $false) } |
        Sort-Object Name)
}

function Get-AnswerFileHash {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
}

function Save-FixArchive {
    # 自動修正で外した解答を，学生別の記録フォルダへ移して残す．
    # 同じドライブなら移動，別のドライブならコピーして中身を照合してから元を消す（照合が合わなければ元を残して失敗）．
    #   -ExpectedSha256 : 残すはずの中身．記録フォルダに入った中身が違えば（直前に保存が入った），
    #                     中身は記録フォルダに残したうえで失敗し，TA の確認に回す．
    param([string]$Source, [string]$Label, [string]$Extension, [string]$ExpectedSha256 = '')
    [void](New-Item -Path $script:FixBackupDir -ItemType Directory -Force -ErrorAction Stop)
    $target = Join-Path $script:FixBackupDir ('{0}_{1}{2}' -f (Get-Date).ToString('HHmmss'), $Label, $Extension)
    $marker = Join-Path $script:FixBackupDir 'needs_ta_review.txt'
    $markerLine = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $target"
    if ([IO.Path]::GetPathRoot($Source) -ieq [IO.Path]::GetPathRoot($target)) {
        # 移したあとで失敗しても開き直しで進めないよう，移す前に TA 確認の目印を置き，照合できたら外す．
        # 目印を置けなければ移さない（控えは解答用フォルダに残り，TA の確認に回る）．
        Add-Content -LiteralPath $marker -Value $markerLine -Encoding UTF8 -ErrorAction Stop
        [IO.File]::Move($Source, $target)
        # ここから先で失敗したら，控えは記録フォルダにある．その場所を TA に渡せるようにしておく．
        $script:AnswerBackupKept = $target
        $archivedHash = Get-AnswerFileHash $target
        if (-not $ExpectedSha256 -or $archivedHash -eq $ExpectedSha256) {
            # 照合できた → この控えの目印だけを外す（ほかの控えの目印は残す）．
            $rest = @(Get-Content -LiteralPath $marker -Encoding UTF8 -ErrorAction Stop | Where-Object { $_ -ne $markerLine })
            if ($rest.Count) { Set-Content -LiteralPath $marker -Value $rest -Encoding UTF8 -ErrorAction Stop }
            else { Remove-Item -LiteralPath $marker -Force -ErrorAction Stop }
        }
    } else {
        # 写して照合するあいだ，元の控えをほかから書き込み・改名できないように開いておく．
        # すでに書き込み中のハンドルがあれば開けずに失敗し，控えは解答用フォルダに残る．
        # （PowerShell の変数名は大文字小文字を区別しないので，引数 $Source と別の名前にする．）
        $sourceStream = [IO.File]::Open($Source, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        try {
            $copyStream = [IO.File]::Open($target, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try { $sourceStream.CopyTo($copyStream); $copyStream.Flush($true) } finally { $copyStream.Dispose() }
            $sourceStream.Position = 0
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $archivedHash = [BitConverter]::ToString($sha.ComputeHash($sourceStream)).Replace('-', '') } finally { $sha.Dispose() }
            if ($archivedHash -ne (Get-AnswerFileHash $target)) {
                throw '控えを記録フォルダへ正しく写せませんでした．'
            }
            if ($ExpectedSha256 -and $archivedHash -ne $ExpectedSha256) {
                throw '控えの中身が修正前の解答と一致しません．'   # 元の控えは解答用フォルダに残る
            }
        } finally {
            $sourceStream.Dispose()
        }
        [IO.File]::Delete($Source)
    }
    Write-Log "自動修正で外した解答を記録フォルダに残しました: $target"
    if ($ExpectedSha256 -and $archivedHash -ne $ExpectedSha256) {
        # 同じドライブで移したあとに分かった場合．中身は記録フォルダにあり，目印も残したままなので，
        # 提出画面を開き直しても TA が確認するまで進めない．
        $script:AnswerBackupKept = $target
        throw '記録フォルダに残した控えの中身が，修正前の解答と一致しません．'
    }
    $script:AnswerBackupKept = ''
    return $target
}

function Save-AnswerFileSafely {
    # 解答ファイルを書き換えるときは，同じフォルダの一時ファイルに書いてから置き換える．
    # 一時ファイルへの書き込みが失敗しても，元の解答は空や書きかけにならない．
    # 一時ファイルは .incoming_*.partial（提出前の確認・USB コピーの対象外）にする．
    #   -CreateOnly     : 新しく作るファイル．同じ名前のファイルが現れていたら上書きせず失敗する．
    #   -ExpectedSha256 : 修正案を作ったときの中身．その後に学生が保存していたら置き換えずに失敗する．
    param([string]$Path, [string]$Text, [Text.Encoding]$Encoding, [switch]$CreateOnly, [string]$ExpectedSha256 = '')
    $dir = [IO.Path]::GetDirectoryName($Path)
    $name = [IO.Path]::GetFileName($Path)
    $token = [guid]::NewGuid().ToString('N')
    $temp = Join-Path $dir ".incoming_$token.partial"
    $backup = Join-Path $dir ".incoming_$token.bak"        # 置き換えで外した，元の解答
    $displaced = Join-Path $dir ".incoming_$token.undo"    # 元に戻すときに外した内容
    $script:AnswerBackupKept = ''
    $keepBackup = $false
    $keepDisplaced = $false
    try {
        if (-not $CreateOnly) {
            # 外した解答を残す場所を，書き換える前に用意する．用意できなければ既存の解答は書き換えない（自分で直してもらう）．
            $ready = $false
            if ($script:FixBackupDir) {
                try {
                    [void](New-Item -Path $script:FixBackupDir -ItemType Directory -Force -ErrorAction Stop)
                    # フォルダがあるだけでなく，中にファイルを作れることも書き換えの前に確かめる．
                    $probe = Join-Path $script:FixBackupDir ".wtest_$token"
                    [IO.File]::WriteAllText($probe, 'OK')
                    [IO.File]::Delete($probe)
                    $ready = $true
                } catch {
                    Write-Log "記録フォルダを用意できません: $script:FixBackupDir / $($_.Exception.Message)"
                }
            }
            if (-not $ready) { throw '修正前の解答を残す場所を用意できないため，自動修正はしません．' }
        }
        [IO.File]::WriteAllText($temp, $Text, $Encoding)
        if ($CreateOnly) {
            [IO.File]::Move($temp, $Path)   # 置き換え先があれば IOException
            return
        }
        if (-not [IO.File]::Exists($Path)) { throw "$name が見つかりません．" }
        if ($ExpectedSha256 -and (Get-AnswerFileHash $Path) -ne $ExpectedSha256) {
            throw "$name は修正案を作ったあとに変更されています．"
        }
        $fixHash = Get-AnswerFileHash $temp
        # 置き換えで外した元の中身は，照合が終わるまで控えとして消さない（置き換えが途中で失敗した場合も）．
        $keepBackup = $true
        [IO.File]::Replace($temp, $Path, $backup)
        if ($ExpectedSha256 -and (Get-AnswerFileHash $backup) -ne $ExpectedSha256) {
            # 照合のあとに保存が割り込んでいた → 学生が保存した内容に戻す．
            $keepDisplaced = $true
            [IO.File]::Replace($backup, $Path, $displaced)
            $keepBackup = $false          # 控えは元の場所に戻った
            # 外した修正後の版も消さずに記録フォルダへ残す．修正案そのものでなければ（さらに保存が入った）解答用フォルダに残して TA へ．
            if ((Get-AnswerFileHash $displaced) -eq $fixHash) {
                [void](Save-FixArchive -Source $displaced -Label "$($token.Substring(0, 8))_undone" -Extension ([IO.Path]::GetExtension($Path)) -ExpectedSha256 $fixHash)
                $keepDisplaced = $false
            }
            throw "$name は修正案を作ったあとに変更されていたため，保存された内容に戻しました．"
        }
        # 照合済みの控えも消さず，学生別の記録フォルダへ移して残す（古いハンドルからの保存が控え側に入っても失わない）．
        # 移す直前にもう一度照合し，変わっていれば解答用フォルダに残して TA の確認に回す．
        if ($ExpectedSha256 -and (Get-AnswerFileHash $backup) -ne $ExpectedSha256) {
            throw "$name は修正中に変更された可能性があります．"
        }
        [void](Save-FixArchive -Source $backup -Label "$($token.Substring(0, 8))_before" -Extension ([IO.Path]::GetExtension($Path)) -ExpectedSha256 $ExpectedSha256)
        $keepBackup = $false
    } finally {
        # 後始末の失敗で元の原因を隠さない．確かめられなかった控えは消さずに残す．
        $leftovers = @($temp)
        if (-not $keepBackup) { $leftovers += $backup }
        if (-not $keepDisplaced) { $leftovers += $displaced }
        foreach ($leftover in $leftovers) {
            try {
                if ([IO.File]::Exists($leftover)) { [IO.File]::Delete($leftover) }
            } catch {
                Write-Log "一時ファイルを削除できません: $leftover / $($_.Exception.Message)"
            }
        }
        foreach ($kept in @($(if ($keepBackup) { $backup }), $(if ($keepDisplaced) { $displaced }))) {
            if ($kept -and [IO.File]::Exists($kept)) {
                $script:AnswerBackupKept = $kept
                Write-Log "解答の控えを残しました（TA が確認）: $kept / 対象 $Path"
            }
        }
    }
}

function Write-TextFileLike {
    # 元と同じ文字コード（BOM の有無も）・改行で書き戻す
    param([string]$Path, [string]$Text, $Info, [string]$ExpectedSha256 = '')
    if ($Info.Kind -eq 'utf8') {
        $enc = New-Object System.Text.UTF8Encoding($Info.Bom)
    } else {
        $enc = [System.Text.Encoding]::GetEncoding(932)
    }
    Save-AnswerFileSafely -Path $Path -Text $Text -Encoding $enc -ExpectedSha256 $ExpectedSha256
}

function Read-SourceText {
    param([string]$Path)
    return (Read-CaptureSourceFile -Path $Path).Text
}

$script:SigLineRegex = [regex]'^[\s*#/]*(?<label>[^：:\n]{1,24}?)\s*[：:](?<value>.*)$'
# 回収側と同様に，次の見出しで値を区切る．数字だけの見出し（例 12:30）は区切りにしない．
$script:SigNextLabelRegex = [regex]'(?:^|\s+)(?=[^\s：:]{0,11}[^\d\s：:])(?<label>[^\s：:]{1,12}?)[\s_＿]*[：:]'

function Get-SignatureFields {
    param([string]$Header)

    foreach ($line in [regex]::Matches($Header, '[^\r\n]+')) {
        $first = $script:SigLineRegex.Match($line.Value)
        if (-not $first.Success) { continue }

        $label = $first.Groups['label'].Value
        $rest = $first.Groups['value'].Value
        $offset = $line.Index + $first.Groups['value'].Index
        while ($true) {
            $next = $script:SigNextLabelRegex.Match($rest)
            $raw = $rest
            if ($next.Success) { $raw = $rest.Substring(0, $next.Index) }

            $value = $raw.Trim().Trim('*').Trim()
            $start = $raw.Length
            if ($value) { $start = $raw.IndexOf($value, [StringComparison]::Ordinal) }
            [pscustomobject]@{
                Label = ConvertTo-SigLabel $label
                Value = $value
                Start = $offset + $start
                Length = $value.Length
                NeedsSeparator = $next.Success -and $next.Index -eq 0 -and
                    -not [char]::IsWhiteSpace($next.Value[0])
            }

            if (-not $next.Success) { break }
            $label = $next.Groups['label'].Value
            $skip = $next.Index + $next.Length
            $offset += $skip
            $rest = $rest.Substring($skip)
        }
    }
}

function Get-EditableSignatureFields {
    param([string]$Text, [bool]$IsPython)

    # 読み取りと同じヘッダー範囲を使い，コメントの閉じ記号より後のコードは編集しない．
    foreach ($part in Get-SourceHeaderParts -Text $Text -IsPython $IsPython) {
        foreach ($field in Get-SignatureFields -Header $part.Text) {
            $field.Start += $part.Start
            $field
        }
    }
}

# 署名（ヘッダー）の項目．並び順・見出しの書き方は配布テンプレートと同じ
#   PY : """ ～ """    CPP : /****** ～ ******/
$HeaderFields = @(
    [pscustomobject]@{ Key = 'subject'; Label = '科目名＿'; Match = @('科目名') }
    [pscustomobject]@{ Key = 'exam';    Label = '試験名＿'; Match = @('試験名') }
    [pscustomobject]@{ Key = 'date';    Label = '提出日＿'; Match = @('提出日') }
    [pscustomobject]@{ Key = 'id';      Label = '学籍番号'; Match = $SignatureIdLabels }
    [pscustomobject]@{ Key = 'name';    Label = '＿氏名＿'; Match = $SignatureNameLabels }
    [pscustomobject]@{ Key = 'problem'; Label = '問題番号'; Match = @('問題番号') }
)

function Get-ProblemNoFromName {
    # 学籍番号_月日_問題番号.拡張子 の問題番号（読めなければ 0）
    param([string]$FileName)
    if ($FileName -match '^[0-9]{8}_[0-9]{4}_([0-9]{2})\.[A-Za-z]+$') { return [int]$Matches[1] }
    return 0
}

function Get-TodayHeaderDate {
    # テンプレートの「20XX年 X月 X日」と同じ形（西暦）
    $d = Get-Date
    return ('{0}年 {1}月 {2}日' -f $d.Year, $d.Month, $d.Day)
}

function ConvertFrom-SignatureDate {
    param([string]$Value, [int]$ReferenceYear)

    $dateText = (ConvertTo-Nfkc $Value) -replace '\s', ''
    $patterns = @(
        '(?<year>\d{4})年(?<month>\d{1,2})月(?<day>\d{1,2})日?'
        '(?<year>\d{4})[/\-.](?<month>\d{1,2})[/\-.](?<day>\d{1,2})'
        '(?<year>\d{4})(?<month>\d{2})(?<day>\d{2})'
        '(?<month>\d{1,2})月(?<day>\d{1,2})日?'
        '(?<month>\d{1,2})/(?<day>\d{1,2})'
    )
    foreach ($pattern in $patterns) {
        $m = [regex]::Match($dateText, $pattern)
        if (-not $m.Success) { continue }
        try {
            $year = $ReferenceYear
            if ($m.Groups['year'].Success) { $year = [int]$m.Groups['year'].Value }
            return [datetime]::new($year, [int]$m.Groups['month'].Value, [int]$m.Groups['day'].Value)
        } catch {
            return $null
        }
    }
    return $null
}

function Get-HeaderReport {
    # 1 ファイル分の署名を調べる
    param([string]$Path, [string]$StudentId)

    $text = Read-SourceText $Path
    $isPy = ([System.IO.Path]::GetExtension($Path).ToLowerInvariant() -eq '.py')
    $head = Get-SourceHeader -Text $text -IsPython $isPy
    $sidV  = Find-SignatureValue -Header $head -Labels $SignatureIdLabels
    $nameV = Find-SignatureValue -Header $head -Labels $SignatureNameLabels
    $dateV = Find-SignatureValue -Header $head -Labels @('提出日')
    $probV = Find-SignatureValue -Header $head -Labels @('問題番号')
    $no = Get-ProblemNoFromName (Split-Path -Leaf $Path)

    $r = [pscustomobject]@{
        IdMismatch = ''; HasIncompleteId = $false; NeedId = $false; NeedName = $false; NeedDate = $false; NeedProblem = $false
        ProblemNo = $no; Items = @(); IsNg = $false
    }

    # 署名欄に英数字が混在した番号があれば，配布時の仮番号を除いて修正を求める．
    $sidKey = (ConvertTo-Nfkc $sidV) -replace '[\s\-‐－ー_]', ''
    $sidToken = [regex]::Match($sidKey, '^[A-Za-z0-9]+').Value
    $r.HasIncompleteId = $sidToken -match '[A-Z]' -and $sidToken -match '[0-9]' -and
        $sidKey -notin $SignaturePlaceholders
    if ($r.HasIncompleteId) {
        $r.NeedId = $true
        $r.IsNg = $true
        $r.Items += "学籍番号「$($sidV.Trim())」に英字が残っています．数字8桁の $StudentId に直してください．"
    } elseif ($null -eq $sidV -or (Test-SignaturePlaceholder $sidV)) {
        $r.NeedId = $true
        $r.Items += '学籍番号が未記入（XX のまま）'
    } else {
        $digits = Get-SignatureIdDigits $sidV
        if ($digits -ne $StudentId) {
            $r.IdMismatch = $sidV
            $r.NeedId = $true
            $r.IsNg = $true
            $r.Items += "学籍番号が $($sidV.Trim())（$StudentId のはず）"
        }
    }
    if ($null -eq $nameV -or (Test-SignaturePlaceholder $nameV)) {
        $r.NeedName = $true
        $r.Items += '氏名が未記入（ＸＸＸＸ のまま）'
    }

    # 年を省いた形式は当年として読む．回収側と同じ日付表記を認める．
    $dateN = ((ConvertTo-Nfkc $dateV) -replace '\s', '').ToUpperInvariant()
    if ($null -eq $dateV -or (Test-SignaturePlaceholder $dateV) -or
        $dateN -notmatch '\d' -or $dateN -match '[XＸ〇○×?？YMD]') {
        $r.NeedDate = $true
        $r.Items += '提出日が未記入（20XX年 X月 X日 のまま）'
    } else {
        $today = Get-Date
        $date = ConvertFrom-SignatureDate -Value $dateV -ReferenceYear $today.Year
        if ($null -eq $date) {
            $r.NeedDate = $true
            $r.Items += "提出日「$($dateV.Trim())」が読み取れません"
        } elseif ($date -ne $today.Date) {
            $r.NeedDate = $true
            $r.Items += "提出日が「$($dateV.Trim())」（今日は $(Get-TodayHeaderDate)）"
        }
    }
    return $r
}

function Get-HeaderDefaults {
    # 同じ解答用フォルダのほかの解答ファイルから，科目名・試験名を借りる（署名を丸ごと足すとき用）
    param([string]$AnswerDir)
    $d = @{ subject = ''; exam = '' }
    foreach ($f in @(Get-AnswerFiles $AnswerDir)) {
        try {
            $text = Read-SourceText $f.FullName
            $head = Get-SourceHeader -Text $text -IsPython ($f.Extension -ieq '.py')
            foreach ($k in @('subject', 'exam')) {
                if ($d[$k]) { continue }
                $labels = @(($HeaderFields | Where-Object { $_.Key -eq $k }).Match)
                $v = Find-SignatureValue -Header $head -Labels $labels
                if ($v -and -not (Test-SignaturePlaceholder $v)) { $d[$k] = $v.Trim() }
            }
        } catch {}
    }
    return $d
}

function Get-HeaderFixPlan {
    # 署名を直す案．戻り値: 修正後の本文・変更の説明・文字コード情報
    param([string]$Path, [string]$StudentId, $Report, [string]$Name, $Defaults)

    $info = Read-CaptureSourceFile -Path $Path
    $text = $info.Text
    $isPy = ([System.IO.Path]::GetExtension($Path).ToLowerInvariant() -eq '.py')
    $changes = @()

    $problemText = ''
    if ($Report.ProblemNo -gt 0) { $problemText = "問$($Report.ProblemNo)" }

    $want = @{}
    if ($Report.NeedId) { $want['id'] = $StudentId }
    if ($Report.NeedName -and $Name) { $want['name'] = $Name }
    if ($Report.NeedDate) { $want['date'] = Get-TodayHeaderDate }
    if ($Report.NeedProblem -and $problemText) { $want['problem'] = $problemText }

    $labels = @($HeaderFields | ForEach-Object { $_.Match } | ForEach-Object { ConvertTo-SigLabel $_ })
    $fields = @(Get-EditableSignatureFields -Text $text -IsPython $isPy | Where-Object { $_.Label -in $labels })
    if ($fields.Count -eq 0) {
        # 署名がまったく無い → テンプレートと同じ形で先頭に足す
        $vals = @{
            subject = $Defaults['subject']; exam = $Defaults['exam']; date = (Get-TodayHeaderDate)
            id = $StudentId; name = $Name; problem = $problemText
        }
        $block = @()
        if ($isPy) { $block += '"""' } else { $block += '/*********************************************************' }
        foreach ($hf in $HeaderFields) { $block += "$($hf.Label)：$($vals[$hf.Key])" }
        if ($isPy) { $block += '"""' } else { $block += '**********************************************************/' }

        $at = 0
        if ($isPy) {
            $initialLines = [regex]::Matches($text, '[^\r\n]*(?:\r?\n|$)') | Select-Object -First 2
            foreach ($line in $initialLines) {
                if ($line.Value -notmatch '^#!|^[ \t\f]*#.*?coding[:=]') { break }
                $at += $line.Length
            }
        }
        $prefix = ($block -join $info.Newline) + $info.Newline
        if ($at -gt 0 -and $text[$at - 1] -ne "`n") { $prefix = $info.Newline + $prefix }
        $text = $text.Insert($at, $prefix)
        $changes += '  先頭に署名を追加:'
        foreach ($b in $block) { $changes += "      $b" }
        return [pscustomobject]@{ Text = $text; Changes = $changes; Info = $info }
    }

    foreach ($hf in $HeaderFields) {
        if (-not $want.ContainsKey($hf.Key)) { continue }
        $value = $want[$hf.Key]
        $targets = @($hf.Match | ForEach-Object { ConvertTo-SigLabel $_ })
        $found = $fields | Where-Object { $_.Label -in $targets } | Select-Object -First 1
        if ($found) {
            if ($found.Value -ceq $value) { continue }
            $replacement = $value
            if ($found.NeedsSeparator) { $replacement += ' ' }
            $text = $text.Remove($found.Start, $found.Length).Insert($found.Start, $replacement)
            $changes += "  変更前: $($hf.Label)：$($found.Value)"
            $changes += "  変更後: $($hf.Label)：$value"
        } else {
            # 項目が無いときは既存の署名の中に足し，閉じ記号やその後のコードを残す．
            $anchor = $fields[-1]
            $addition = " $($hf.Label)：$value"
            if ($anchor.NeedsSeparator) { $addition += ' ' }
            $text = $text.Insert($anchor.Start + $anchor.Length, $addition)
            $changes += "  追加: $($hf.Label)：$value"
        }
        $fields = @(Get-EditableSignatureFields -Text $text -IsPython $isPy | Where-Object { $_.Label -in $labels })
    }
    return [pscustomobject]@{ Text = $text; Changes = $changes; Info = $info }
}

function ConvertTo-Nfkc {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return $Text.Normalize([System.Text.NormalizationForm]::FormKC)
}

function ConvertTo-SigLabel {
    param([string]$Text)
    return ((ConvertTo-Nfkc $Text) -replace '[\s_＿*・]', '')
}

function Get-SourceHeaderParts {
    # 元の位置を保持したまま，Python の先頭コメント・docstring または C++ の先頭コメントを取る．
    param([string]$Text, [bool]$IsPython)

    if ($IsPython) {
        $leadingLine = [regex]'\G[^\S\r\n]*(?:#+(?<comment>[^\r\n]*)\r?(?:\n|$)|\r?\n)'
        $at = 0
        while ($at -lt $Text.Length) {
            $m = $leadingLine.Match($Text, $at)
            if (-not $m.Success) { break }
            $comment = $m.Groups['comment']
            if ($comment.Success) {
                [pscustomobject]@{ Text = $comment.Value; Start = $comment.Index }
            }
            $at += $m.Length
        }
        $docstring = [regex]'\G\s*[rRuU]?("""|'''''')(?<body>[\s\S]*?)\1'
        $m = $docstring.Match($Text, $at)
        if ($m.Success) {
            $body = $m.Groups['body']
            [pscustomobject]@{ Text = $body.Value; Start = $body.Index }
        }
        return
    }

    $firstLines = [regex]::Match($Text, '\A(?:[^\n]*\n){39}[^\r\n]*')
    $head = $Text
    if ($firstLines.Success) { $head = $firstLines.Value }
    $i = 0
    $length = $head.Length
    while ($i -lt $length) {
        if ([char]::IsWhiteSpace($head[$i])) {
            $i++
        } elseif ($head.Substring($i).StartsWith('/*')) {
            $start = $i + 2
            $end = $head.IndexOf('*/', $start)
            if ($end -lt 0) { $end = $length }
            [pscustomobject]@{ Text = $head.Substring($start, $end - $start); Start = $start }
            $i = $end + 2
        } elseif ($head.Substring($i).StartsWith('//')) {
            $start = $i + 2
            $end = $head.IndexOf("`n", $start)
            if ($end -lt 0) { $end = $length }
            [pscustomobject]@{ Text = $head.Substring($start, $end - $start); Start = $start }
            $i = $end
        } else {
            break
        }
    }
}

function Get-SourceHeader {
    param([string]$Text, [bool]$IsPython)

    $parts = @(Get-SourceHeaderParts -Text $Text -IsPython $IsPython | ForEach-Object { $_.Text })
    return ($parts -join "`n")
}

function Find-SignatureValue {
    # signature.py の fields() と _find()
    param([string]$Header, [string[]]$Labels)

    $fields = @{}
    foreach ($field in Get-SignatureFields -Header $Header) {
        if ($field.Label -and -not $fields.ContainsKey($field.Label)) {
            $fields[$field.Label] = $field.Value
        }
    }
    foreach ($lb in $Labels) {
        $key = ConvertTo-SigLabel $lb
        if ($fields.ContainsKey($key)) { return $fields[$key] }
    }
    # 「：」を消してしまった行（「＿氏名＿ 山田」など）
    foreach ($ln in ($Header -split "`n")) {
        $t = (ConvertTo-Nfkc $ln).Trim().Trim([char[]]'*#/').Trim()
        $key = $t -replace '[\s_＿*・]', ''
        foreach ($lb in $Labels) {
            $nl = ConvertTo-SigLabel $lb
            if ($nl -and $key.StartsWith($nl)) {
                $idx = 0; $k = 0
                while ($k -lt $nl.Length -and $idx -lt $t.Length) {
                    if ([string]$t[$idx] -notmatch '[\s_＿*・]') { $k++ }
                    $idx++
                }
                $rest = $t.Substring($idx).Trim([char[]]' _　').Trim()
                $next = $script:SigNextLabelRegex.Match($rest)
                if ($next.Success) { $rest = $rest.Substring(0, $next.Index) }
                return $rest.Trim()
            }
        }
    }
    return $null
}

function Test-SignaturePlaceholder {
    param([string]$Value)
    $v = ((ConvertTo-Nfkc $Value) -replace '\s', '').ToUpperInvariant()
    if (-not $v) { return $true }
    foreach ($p in $SignaturePlaceholders) {
        if ($v -eq ((ConvertTo-Nfkc $p) -replace '\s', '').ToUpperInvariant()) { return $true }
    }
    return ($v -cmatch '^(?:[X0-9]*X[X0-9]*|[〇○×XＸ]+|[_＿\-ー?？.・…]*)$')
}

function Get-SignatureIdDigits {
    param([string]$Value)

    # 空白やハイフンで区切った番号はつなぎ，別の数字が続いていても最初の数字列だけを使う．
    $normalized = (ConvertTo-Nfkc $Value) -replace '[\s\-‐－ー_]', ''
    return [regex]::Match($normalized, '\d+').Value
}

function Get-SignatureProblems {
    # 戻り値: @{ Missing; IdBad（学籍番号が無い・初期値）; NameBad（氏名が無い・初期値）; IdMismatch = 書かれていた学籍番号 or '' }
    param([string]$Path, [string]$StudentId)
    $result = @{ Missing = $false; IdBad = $false; NameBad = $false; IdMismatch = '' }
    $text = Read-SourceText $Path
    $isPy = ([System.IO.Path]::GetExtension($Path).ToLowerInvariant() -eq '.py')
    $head = Get-SourceHeader -Text $text -IsPython $isPy
    $sidV = Find-SignatureValue -Header $head -Labels $SignatureIdLabels
    $nameV = Find-SignatureValue -Header $head -Labels $SignatureNameLabels
    $result.IdBad = ($null -eq $sidV -or (Test-SignaturePlaceholder $sidV))
    $result.NameBad = ($null -eq $nameV -or (Test-SignaturePlaceholder $nameV))
    if ($result.IdBad -or $result.NameBad) {
        $result.Missing = $true
    }
    if ($null -ne $sidV -and -not (Test-SignaturePlaceholder $sidV)) {
        $digits = Get-SignatureIdDigits $sidV
        if ($digits -ne $StudentId) { $result.IdMismatch = $sidV }
    }
    return $result
}

function Get-ProposedName {
    # 解答ファイル名を「学籍番号_月日_問題番号.拡張子」に直した名前を考える
    # 戻り値: 修正後の名前・理由・問題番号を確認するか・コピー名か・学籍番号に英字が混ざっているか．
    param([System.IO.FileInfo]$File, [string]$StudentId, [string]$MonthDay)

    $ext = $File.Extension.ToLowerInvariant()
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($File.Name)
    $reasons = @()
    $isCopy = $false

    $s = ConvertTo-HalfWidth $stem
    if ($s -ne $stem) { $reasons += '全角の文字' }
    $before = $s
    $s = $s -replace '\s*-\s*(コピー|Copy)(\s*\(\d+\))?$', ''
    $s = $s -replace '\s*\(\d+\)$', ''
    if ($s -ne $before) { $isCopy = $true; $reasons += 'コピーでできた名前' }
    $s2 = $s -replace '[\s\-‐ー－・.]+', '_'
    if ($s2 -ne $s) { $reasons += '区切りが _ ではない' }
    $s = $s2

    $nameId = [regex]::Match($s, '^[0-9A-Za-z]{8}(?=[_0-9]|$)').Value
    $hasIncompleteId = $nameId -match '[A-Z]' -and $nameId -match '[0-9]'
    $sid = ''; $date = ''; $num = ''
    if ($s -match '^([0-9X]{5}X{3})_*([0-9]{4}|MMDD)?_*([0-9]{1,2})$' -or
        ($hasIncompleteId -and $s -match '^([0-9A-Z]{8})_*([0-9]{4}|MMDD)?_*([0-9]{1,2})$')) {
        $sid = $Matches[1]
        $num = $Matches[3]
        $reason = "学籍番号「$sid」に英字が残っています"
        if ($sid -in $SignaturePlaceholders) { $reason = "配布されたときの名前（$sid）のまま" }
        $proposed = '{0}_{1}_{2:D2}{3}' -f $StudentId, $MonthDay, [int]$num, $ext
        return @{ Name = $proposed; Reasons = @($reason); NeedNumber = $false; IsCopy = $isCopy; HasIncompleteId = $hasIncompleteId }
    }
    if ($s -match '^([0-9]{8})_*([0-9]{4})_*([0-9]{1,2})$') {
        $sid = $Matches[1]; $date = $Matches[2]; $num = $Matches[3]
    } elseif ($s -match '^([0-9]{8})_*([0-9]{1,2})$') {
        $sid = $Matches[1]; $num = $Matches[2]
        $reasons += '月日がない'
    } else {
        return @{ Name = ''; Reasons = @('学籍番号_月日_問題番号 の形ではない'); NeedNumber = $true; IsCopy = $isCopy; HasIncompleteId = $hasIncompleteId }
    }

    if ($sid -ne $StudentId) { $reasons += "学籍番号が違う（$sid）" }
    if ($date -and $date -ne $MonthDay) { $reasons += "月日が違う（$date）" }
    if ($num.Length -eq 1) { $reasons += '問題番号が1桁' }
    if ($reasons.Count -eq 0) { $reasons += '_ の位置が違う' }

    $proposed = '{0}_{1}_{2:D2}{3}' -f $StudentId, $MonthDay, [int]$num, $ext
    return @{ Name = $proposed; Reasons = $reasons; NeedNumber = $false; IsCopy = $isCopy; HasIncompleteId = $false }
}

function Get-SubmissionCheck {
    # 回収側の検査に先立ち，提出できる形かどうかを調べる．
    # NG は提出前に修正が必要．WARN は署名の未記入など，確認を促す注意．
    param(
        [string]$AnswerDir,
        [string]$StudentId,
        [string]$MonthDay,
        [string]$SaveDir,
        [switch]$Deep,         # 中身の確認（黄色）もする．USB の確認では使わない
        [switch]$AllowTaOverride,
        [switch]$AllowEvidenceOnly
    )

    $issues = New-Object System.Collections.ArrayList
    $planned = @{}     # 同じ名前に2つ直そうとしないため

    function Add-Issue {
        param([string]$Level, [string]$Text, $Fix = $null, [switch]$TaReview)
        if ($TaReview -and $AllowTaOverride) { $Level = 'WARN' }
        [void]$issues.Add([pscustomobject]@{ Level = $Level; Text = $Text; Fix = $Fix; TaReview = [bool]$TaReview })
    }

    $top = @(Get-ChildItem -LiteralPath $AnswerDir -Force -ErrorAction SilentlyContinue |
        Where-Object { -not (Test-IsOsJunk $_.Name $_.PSIsContainer) -and
                       $_.Name -notlike '.incoming_*' -and $_.Name -notlike '.wtest_*' })
    $topFiles = @($top | Where-Object { -not $_.PSIsContainer })
    $answerFiles = @($topFiles | Where-Object { Test-IsAnswerExt $_.Extension } | Sort-Object Name)
    $existingNames = @{}
    foreach ($f in $topFiles) { $existingNames[$f.Name.ToLowerInvariant()] = $true }

    $extPattern = ($AnswerExts | ForEach-Object { [regex]::Escape($_.TrimStart('.')) }) -join '|'
    $okPattern = '^' + $StudentId + '_' + $MonthDay + '_[0-9]{2}\.(?i:' + $extPattern + ')$'

    # --- 解答ファイルが1つもない（回収: コードファイルが 1 個以上必要） -----------
    #     よくある原因（.py.txt・フォルダの中・Jupyter）があれば，その直し方も出す
    if ($answerFiles.Count -eq 0 -and -not $AllowEvidenceOnly) {
        Add-Issue 'NG' "解答ファイル（$($AnswerExts -join ' / ')）が解答用フォルダの直下に1つもありません"
    }

    # --- 解答ファイルの名前（回収: コードファイル名不正・日付不一致・学籍番号の食い違い）
    foreach ($f in $answerFiles) {
        if ($f.Name -match $okPattern) { continue }
        $p = Get-ProposedName -File $f -StudentId $StudentId -MonthDay $MonthDay
        $taReview = -not $p.HasIncompleteId
        if ($p.NeedNumber) {
            $why = "学籍番号_月日_問題番号$($f.Extension.ToLowerInvariant())"
            if ($p.HasIncompleteId) { $why = '学籍番号に英字が残っています．学籍番号は数字8桁です．' }
            Add-Issue 'NG' "「$($f.Name)」の名前が決まりと違います（$why）" `
                ([pscustomobject]@{ Kind = 'ask'; Source = $f.FullName; Target = ''; Label = "$($f.Name) → 問題番号を聞いて直す" }) -TaReview:$taReview
            continue
        }
        $key = $p.Name.ToLowerInvariant()
        $why = ($p.Reasons -join '・')
        if ($existingNames.ContainsKey($key) -or $planned.ContainsKey($key)) {
            if ($p.IsCopy) {
                Add-Issue 'NG' "「$($f.Name)」はコピーでできたファイルです．同じ問題の $($p.Name) があるので，要らない方を解答用フォルダから出してください" -TaReview:$taReview
            } else {
                Add-Issue 'NG' "「$($f.Name)」の名前が決まりと違います（$why）．直すと $($p.Name) になりますが，同じ名前のファイルがすでにあります" -TaReview:$taReview
            }
        } else {
            $planned[$key] = $true
            Add-Issue 'NG' "「$($f.Name)」の名前が決まりと違います（$why）" `
                ([pscustomobject]@{ Kind = 'rename'; Source = $f.FullName; Target = (Join-Path $AnswerDir $p.Name); Label = "$($f.Name) → $($p.Name)" }) -TaReview:$taReview
        }
    }

    # --- 署名 ---------------------------------------------------------------------
    #     学籍番号の食い違い・英字が残った番号 → 修正必須 ／ 学籍番号・氏名の未記入 → 警告
    foreach ($f in $answerFiles) {
        if ($f.Name.StartsWith('.')) { continue }
        try {
            $rep = Get-HeaderReport -Path $f.FullName -StudentId $StudentId
            # 見るのは 提出日・学籍番号・氏名 だけ（科目名・試験名・問題番号は配布時に記入済み）
            $rep.NeedProblem = $false
            $items = @($rep.Items)
            if ($items.Count -eq 0) { continue }
            $sigFix = [pscustomobject]@{
                Kind = 'signature'; Source = $f.FullName; Target = ''; Report = $rep
                Label = "「$($f.Name)」の先頭の署名を直す"
            }
            if ($rep.IsNg) {
                Add-Issue 'NG' "「$($f.Name)」の署名：$($items -join '・')" $sigFix -TaReview:(-not $rep.HasIncompleteId)
            } else {
                Add-Issue 'WARN' "「$($f.Name)」の署名：$($items -join '・') → 減点になります" $sigFix
            }
        } catch {
            Write-Log "署名の確認に失敗: $($f.Name) $($_.Exception.Message)"
        }
    }

    # --- リンク・大きさ・ファイル数（usb_watcher の inspect_submission） ----------
    try {
        $all = @(Get-UsbPayloadFiles -AnswerDir $AnswerDir)
        $links = @($all | Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReparsePoint })
        if ($links.Count -gt 0) {
            Add-Issue 'NG' "ショートカット（リンク）が入っています：$($links[0].Name)（リンクがあると受け付けられません）"
        }
        $files = @($all | Where-Object { -not $_.PSIsContainer })
        $bytes = ($files | Measure-Object -Property Length -Sum).Sum
        if ($SaveDir -and (Test-Path -LiteralPath $SaveDir)) {
            # 提出ZIPの大きさの見積もり（JPEG はほとんど縮まない）
            $bytes += (@(Get-ChildItem -LiteralPath $SaveDir -File -Recurse -Force -ErrorAction SilentlyContinue) |
                Measure-Object -Property Length -Sum).Sum
        }
        if ($bytes -gt ($MaxSubmissionMB * 1MB)) {
            Add-Issue 'NG' ("提出が大きすぎます（約 {0:N0} MB，上限 $MaxSubmissionMB MB）．要らないファイルを解答用フォルダから出してください" -f ($bytes / 1MB))
        }
        if (($files.Count + 1) -gt $MaxSubmissionFiles) {
            Add-Issue 'NG' "ファイルが多すぎます（$($files.Count) 個，上限 $MaxSubmissionFiles 個）．要らないファイルを解答用フォルダから出してください"
        }
    } catch {}

    # =====================================================================
    # 中身の確認（黄色の注意）：入れるものが分かっていない人向け
    #   VS のプロジェクト・venv・問題のフォルダ・ショートカット・自分で作った ZIP・
    #   Jupyter・ほかの言語・関係ないファイル・空のファイル・同じ中身・入れ忘れ
    # =====================================================================
    if ($Deep) {
        $noAnswer = ($answerFiles.Count -eq 0)
        $causeLevel = 'WARN'
        if ($noAnswer) { $causeLevel = 'NG' }
        $submissionZipPattern = '^[0-9]{8}_[0-9]{4}_[0-9]{2}_[0-9]{2}_[0-9]{6}\.zip$'

        # 直下の解答ファイルのハッシュ（同じ中身の確認用）
        $answerHash = @{}
        foreach ($f in $answerFiles) {
            try { $answerHash[$f.FullName] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash } catch {}
        }
        $knownHashes = @($answerHash.Values)

        # --- 直下のファイル ---------------------------------------------------------
        $unrelated = @()
        foreach ($f in $topFiles) {
            $e = $f.Extension.ToLowerInvariant()
            $nameLower = $f.Name.ToLowerInvariant()
            if (Test-IsAnswerExt $e) { continue }
            if ($e -eq '.zip' -and $f.Name -match $submissionZipPattern) { continue }   # 前回の提出ZIP（再提出で入れ替わる）

            # 拡張子が隠れて .py.txt になっている
            $hidden = $null
            foreach ($ext in $AnswerExts) {
                if ($f.Name -match ('(?i)' + [regex]::Escape($ext) + '\.(txt|text)$')) { $hidden = $ext }
            }
            if ($hidden) {
                $newName = $f.Name -replace '(?i)\.(txt|text)$', ''
                $key = $newName.ToLowerInvariant()
                if ($existingNames.ContainsKey($key) -or $planned.ContainsKey($key)) {
                    Add-Issue $causeLevel "「$($f.Name)」は本当は .txt ファイルです（拡張子が隠れています）．同じ名前の $newName があります"
                } else {
                    $planned[$key] = $true
                    Add-Issue $causeLevel "「$($f.Name)」は本当は .txt ファイルです（拡張子が隠れているので .py / .cpp に見えます）" `
                        ([pscustomobject]@{ Kind = 'rename'; Source = $f.FullName; Target = (Join-Path $AnswerDir $newName); Label = "$($f.Name) → $newName" })
                }
                continue
            }

            if ($e -eq '.lnk') {
                Add-Issue $causeLevel "「$($f.Name)」はショートカットです．中身は入っていないので提出されません（本物のファイルをコピーしてください）"
                continue
            }

            if ($e -eq '.zip') {
                $codeEntries = @()
                try {
                    Add-Type -AssemblyName System.IO.Compression.FileSystem
                    $za = [System.IO.Compression.ZipFile]::OpenRead($f.FullName)
                    try {
                        $codeEntries = @($za.Entries | Where-Object { $_.Name -and (Test-IsAnswerExt ([System.IO.Path]::GetExtension($_.Name))) -and
                                                                      $_.Name -notmatch $StarterNamePrefix } | ForEach-Object { $_.FullName })
                    } finally { $za.Dispose() }
                } catch {}
                if ($codeEntries.Count -gt 0) {
                    $shown = @($codeEntries | Select-Object -First 3 | ForEach-Object { Split-Path -Leaf $_ }) -join ', '
                    Add-Issue $causeLevel "ZIP「$($f.Name)」の中に解答らしいファイル（$shown）があります．ZIP は提出のときに取り除かれるので，中身は提出されません" `
                        ([pscustomobject]@{ Kind = 'zip-extract'; Source = $f.FullName; Entries = $codeEntries; Target = $AnswerDir
                            Label = "ZIP「$($f.Name)」の中の $($codeEntries.Count) 個のファイルを解答用フォルダへ取り出す" })
                } else {
                    Add-Issue 'INFO' "ZIP「$($f.Name)」は，提出のときに自動で退避して取り除きます（問題の ZIP なら問題ありません）"
                }
                continue
            }

            if ($e -eq '.ipynb') {
                $pyName = [System.IO.Path]::GetFileNameWithoutExtension($f.Name) + '.py'
                $fix = $null
                if (-not $existingNames.ContainsKey($pyName.ToLowerInvariant()) -and -not $planned.ContainsKey($pyName.ToLowerInvariant())) {
                    $planned[$pyName.ToLowerInvariant()] = $true
                    $fix = [pscustomobject]@{ Kind = 'ipynb-convert'; Source = $f.FullName; Target = (Join-Path $AnswerDir $pyName)
                        Label = "「$($f.Name)」のコードのセルを $pyName として保存（元のファイルは残す）" }
                }
                Add-Issue $causeLevel "「$($f.Name)」は Jupyter のファイルです．.py ではないので解答として数えられません" $fix
                continue
            }

            if (@('.cc', '.cxx', '.c++', '.cp', '.c') -contains $e) {
                $newName = [System.IO.Path]::GetFileNameWithoutExtension($f.Name) + '.cpp'
                $fix = $null
                if (-not $existingNames.ContainsKey($newName.ToLowerInvariant()) -and -not $planned.ContainsKey($newName.ToLowerInvariant())) {
                    $planned[$newName.ToLowerInvariant()] = $true
                    $fix = [pscustomobject]@{ Kind = 'rename'; Source = $f.FullName; Target = (Join-Path $AnswerDir $newName); Label = "$($f.Name) → $newName" }
                }
                $why = '拡張子が .cpp ではないので解答として数えられません'
                if ($e -eq '.c') { $why = 'C 言語の .c は解答として数えられません（C++ の試験は .cpp）' }
                Add-Issue $causeLevel "「$($f.Name)」は $why" $fix
                continue
            }

            if (@('.java', '.js', '.rb', '.cs', '.go', '.rs', '.php') -contains $e) {
                Add-Issue 'WARN' "「$($f.Name)」は解答として数えられません（解答は $($AnswerExts -join ' か ') のファイル）"
                continue
            }

            $unrelated += $f
        }

        # --- フォルダ（VS のプロジェクト・venv・問題のフォルダなど）------------------
        $generated = @('.vs', 'x64', 'x86', 'arm64', 'debug', 'release', 'obj', 'bin', 'ipch', 'packages', '__pycache__',
                       '.vscode', '.idea', '.git', 'venv', '.venv', 'env', 'lib', 'scripts', 'include', 'site-packages',
                       'node_modules', '.pytest_cache', '.mypy_cache', 'cmake-build-debug', 'cmake-build-release', 'out', 'build')
        $vsGenerated = @('pch.cpp', 'stdafx.cpp', 'dllmain.cpp')
        $moveOut = @()
        foreach ($d in @($top | Where-Object { $_.PSIsContainer })) {
            if ($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
            $inside = @(Get-ChildItem -LiteralPath $d.FullName -Force -Recurse -Depth 1 -ErrorAction SilentlyContinue)
            $names = @($inside | ForEach-Object { $_.Name.ToLowerInvariant() })
            $kind = 'フォルダ'
            if (@($names | Where-Object { $_ -like '*.sln' -or $_ -like '*.slnx' -or $_ -like '*.vcxproj' -or $_ -like '*.pyproj' -or $_ -eq '.vs' }).Count -gt 0) {
                $kind = 'Visual Studio のプロジェクト'
            } elseif ($names -contains 'pyvenv.cfg') {
                $kind = 'Python の仮想環境（venv）'
            } elseif (@($names | Where-Object { $_ -like '*.in' -or $_ -like '*.out' -or $_ -eq 'テストケース' -or $_ -eq 'rules.yaml' -or $_ -match $StarterNamePrefix }).Count -gt 0) {
                $kind = '配布された問題のフォルダ'
            } elseif ($d.Name -match '^[0-9]{8}_[0-9]{4}_[0-9]{2}_[0-9]{2}$') {
                $kind = '解答用フォルダの中にもう1つ入れたフォルダ'
            } elseif (@('__pycache__', '.vscode', '.idea', '.vs', '.git') -contains $d.Name.ToLowerInvariant()) {
                $kind = 'エディタや Python が作るフォルダ'
            }

            # 中にある自分のコード（作ったものだけ．自動で作られるものは見ない）
            $dRoot = Normalize-Path $d.FullName
            $cands = @(Get-ChildItem -LiteralPath $d.FullName -File -Recurse -Depth 4 -Force -ErrorAction SilentlyContinue |
                Where-Object {
                    if (-not (Test-IsAnswerExt $_.Extension) -or (Test-IsOsJunk $_.Name $false)) { return $false }
                    if ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $false }
                    if ($_.Length -le 0 -or $_.Length -gt 1MB) { return $false }
                    if ($vsGenerated -contains $_.Name.ToLowerInvariant()) { return $false }
                    if ($_.Name -match $StarterNamePrefix) { return $false }                      # 配布された初期コード
                    $segs = @($_.DirectoryName.Substring($dRoot.Length).Split('\') | Where-Object { $_ })
                    foreach ($sg in $segs) { if ($generated -contains $sg.ToLowerInvariant()) { return $false } }
                    if ($generated -contains $d.Name.ToLowerInvariant()) { return $false }
                    return $true
                } | Sort-Object LastWriteTime -Descending | Select-Object -First 8)

            foreach ($c in $cands) {
                $rel = $c.FullName.Substring((Normalize-Path $AnswerDir).Length).TrimStart('\')
                $h = ''
                try { $h = (Get-FileHash -LiteralPath $c.FullName -Algorithm SHA256).Hash } catch {}
                if ($h -and ($knownHashes -contains $h)) { continue }                         # すでに直下に同じものがある
                $key = $c.Name.ToLowerInvariant()
                if ($c.Name -match $okPattern) {
                    $topPath = Join-Path $AnswerDir $c.Name
                    if (-not (Test-Path -LiteralPath $topPath -PathType Leaf)) {
                        if ($planned.ContainsKey($key)) { continue }
                        $planned[$key] = $true
                        Add-Issue $causeLevel "「$rel」がフォルダの中に入っています（直下にないと提出されません）" `
                            ([pscustomobject]@{ Kind = 'copy'; Source = $c.FullName; Target = $topPath; Label = "$rel を直下へコピー" })
                    } else {
                        Add-Issue 'WARN' "「$rel」と同名のファイルが直下にあります．提出する内容を確認してください"
                    }
                } else {
                    Add-Issue $causeLevel ("「$rel」（$(Format-Time $c.LastWriteTime) 保存）は$kind の中にあるので提出されません．" +
                        "解答なら，直下に「学籍番号_月日_問題番号」の名前でコピーします") `
                        ([pscustomobject]@{ Kind = 'ask-copy'; Source = $c.FullName; Target = ''; Label = "「$rel」を問題番号を聞いて直下へコピー" })
                }
            }

            $mb = 0
            try { $mb = ((@(Get-ChildItem -LiteralPath $d.FullName -File -Recurse -Force -ErrorAction SilentlyContinue) | Measure-Object -Property Length -Sum).Sum) / 1MB } catch {}
            $moveOut += [pscustomobject]@{ Item = $d; Text = ('「{0}」（{1}，約 {2:N1} MB）' -f $d.Name, $kind, $mb) }
        }

        $excluded = @($moveOut | ForEach-Object { $_.Text }) + @($unrelated | ForEach-Object { "「$($_.Name)」" })
        if ($excluded.Count -gt 0) {
            Add-Issue 'INFO' ("USB への提出に含めないもの：" + ($excluded -join '，'))
        }

        # --- 解答ファイルそのもの -----------------------------------------------------
        foreach ($f in $answerFiles) {
            $empty = ($f.Length -eq 0)
            if (-not $empty -and $f.Length -lt 4096) {
                try { $empty = -not ((Read-SourceText $f.FullName).Trim()) } catch {}
            }
            if ($empty) { Add-Issue 'WARN' "「$($f.Name)」の中身が空です（保存し忘れていませんか？）" }
        }
        $byHash = $answerFiles | Where-Object { $answerHash.ContainsKey($_.FullName) -and $_.Length -gt 0 } |
            Group-Object { $answerHash[$_.FullName] } | Where-Object { $_.Count -gt 1 }
        foreach ($g in $byHash) {
            Add-Issue 'WARN' "$(@($g.Group | ForEach-Object { $_.Name }) -join ' と ') の中身がまったく同じです（コピーしたまま直し忘れていませんか？）"
        }
        $byNo = $answerFiles | Where-Object { $_.Name -match $okPattern } |
            Group-Object { [System.IO.Path]::GetFileNameWithoutExtension($_.Name) } | Where-Object { $_.Count -gt 1 }
        foreach ($g in $byNo) {
            Add-Issue 'WARN' "同じ問題に $(@($g.Group | ForEach-Object { $_.Name }) -join ' と ') があります（どちらを採点するか分からなくなります）"
        }


    }

    return [pscustomobject]@{
        AnswerFiles = $answerFiles
        Issues      = @($issues)
    }
}

function Show-SubmissionCheck {
    param($Check)
    $ng = @($Check.Issues | Where-Object { $_.Level -eq 'NG' })
    $warn = @($Check.Issues | Where-Object { $_.Level -eq 'WARN' })
    $info = @($Check.Issues | Where-Object { $_.Level -eq 'INFO' })

    # 赤＝直さないと提出できない  黄＝確認して，必要なら直す  緑＝問題なし
    $number = { param($list) $i = 0; foreach ($it in $list) { $i++; "$i. $($it.Text)" } }
    if ($ng.Count -gt 0) {
        Write-CaptureCallout -Tone Error -Title "提出前に直す項目（$($ng.Count) 件）" -Lines @(& $number $ng)
    }
    if ($warn.Count -gt 0) {
        Write-CaptureCallout -Tone Warning -Title "確認してほしい注意（$($warn.Count) 件）" -Lines @(& $number $warn)
    }
    if ($ng.Count -eq 0 -and $warn.Count -eq 0) {
        Write-CaptureCallout -Tone Success -Title '回収ではじかれる項目は見つかりませんでした'
    }
    foreach ($it in $info) {
        Write-Host "・$($it.Text)" -ForegroundColor DarkGray
    }
}

$script:DeclinedFixes = @{}
$script:StudentName = ''

function Read-SubmissionFixPrompt {
    param([string]$Text, [string]$Apply = 'このように直す', [string]$Decline = 'この案を見送る',
        [switch]$InputText, [switch]$Caution)

    $kind = 'Choice'
    if ($InputText) { $kind = 'Text' }
    $choices = [ordered]@{ back = $Decline; edit = '自分で修正する' }
    if ($script:ActiveWorkflow.latest) { $choices.keep = '再提出せずに退出する' }
    $choices.apply = $Apply
    $id = Start-CapturePrompt -Text $Text -Choices $choices -Primary 'apply' -Kind $kind -Caution:$Caution
    return (Receive-CapturePrompt -Id $id)
}

function Open-SubmissionFolderForRepair {
    param([string]$AnswerDir, [string]$SessionDir)
    Set-CaptureStage -Title '自分で解答を修正する' -Description '開いた解答用フォルダで解答を直して保存し，エディタを閉じてから「再確認」を押してください．' -Step 2 -Guide '3-1'
    Write-CaptureCallout -Tone Info -Title '解答ファイルの決まり' -Lines @(
        '名前は「学籍番号8桁_月日4桁_問題番号2桁」（例 99990001_1203_01.py）．',
        '解答用フォルダの直下（中のフォルダではなく，すぐ下）に置きます．',
        '先頭の署名に提出日・学籍番号・氏名を書きます．'
    )
    try {
        Open-CaptureAnswerFolder -Path $AnswerDir -SessionDir $SessionDir
    } catch {
        Write-CaptureCallout -Tone Warning -Lines @("フォルダを自動で開けませんでした．エクスプローラーで次のフォルダを開いてください：$AnswerDir")
    }
    $choices = [ordered]@{}
    if ($script:ActiveWorkflow.latest) { $choices.keep = '再提出せずに退出する' }
    $choices.recheck = '再確認'
    if ((Read-CaptureChoice -Text '' -Choices $choices -Primary 'recheck') -eq 'keep') {
        Exit-KeepingSubmission
    }
}

function Invoke-SubmissionFixes {
    param([object[]]$Issues, [string]$StudentId, [string]$MonthDay, [string]$AnswerDir, [string]$SessionDir)

    # 修正案は検査したときのパスを持っている．1つ直すと（例：名前の変更）ほかの案のパスが古くなるので，
    # 1件適用するごとに呼び出し側で検査し直し，最新のファイルから修正案を作り直す．
    $todo = @($Issues | Where-Object { $_.Fix -and -not $script:DeclinedFixes.ContainsKey($_.Fix.Label) })
    $appliedAny = $false
    foreach ($issue in $todo) {
        $fix = $issue.Fix
        if ($fix.Source -and -not (Test-Path -LiteralPath $fix.Source)) {
            # 検査のあとで名前が変わった・消えた．古いパスでは直さず，検査し直す（見送り扱いにはしない）．
            Write-Log "修正案の対象が見つからないため検査し直す: $($fix.Source) / $($fix.Label)"
            return $true
        }
        Set-CaptureStage -Title '解答の修正案' -Description '修正案でよければ「このように直す」を押してください．自分で直す場合は「自分で修正する」を押します．' -Step 2
        if ($issue.Level -eq 'NG') {
            Write-CaptureCallout -Tone Error -Title '直さないと提出できない項目' -Lines @($issue.Text)
        } else {
            Write-CaptureCallout -Tone Warning -Title '確認してほしい注意' -Lines @($issue.Text)
        }

        $applied = $false
        try {
            $script:AnswerBackupKept = ''
            $kind = $fix.Kind
            $target = $fix.Target
            $overwrite = $false
            $name = ''
            if ($kind -in @('ask','ask-copy','signature')) {
                $typed = $null
                if ($kind -eq 'signature') {
                    if ($fix.Report.NeedName -and -not $script:StudentName) {
                        $typed = Read-SubmissionFixPrompt -Text '署名に入れる氏名' -Apply 'この氏名を使う' -Decline '氏名は入力しない' -InputText
                    }
                } else {
                    $typed = Read-SubmissionFixPrompt -Text 'この解答の問題番号（1〜2桁）' -Apply 'この番号を使う' -InputText
                }
                if ($typed -and $typed.Value -eq 'keep') {
                    Exit-KeepingSubmission
                    return $true
                }
                if ($typed -and $typed.Value -eq 'edit') {
                    $script:DeclinedFixes[$fix.Label] = $true
                    Open-SubmissionFolderForRepair -AnswerDir $AnswerDir -SessionDir $SessionDir
                    return $true
                }
                if ($kind -eq 'signature') {
                    if ($typed -and $typed.Value -eq 'apply') { $script:StudentName = ([string]$typed.Text).Trim() }
                    if ($fix.Report.NeedName) { $name = $script:StudentName }
                } else {
                    $number = ''
                    if ($typed.Value -eq 'apply') { $number = ConvertTo-HalfWidth $typed.Text }
                    if ($number -notmatch '^[0-9]{1,2}$') {
                        $script:DeclinedFixes[$fix.Label] = $true
                        continue
                    }
                    $src = Get-Item -LiteralPath $fix.Source
                    $newName = '{0}_{1}_{2:D2}{3}' -f $StudentId, $MonthDay, [int]$number, $src.Extension.ToLowerInvariant()
                    $target = Join-Path $AnswerDir $newName
                    $kind = $(if ($kind -eq 'ask') { 'rename' } else { 'copy-numbered' })
                }
            }

            $question = '表示された修正を適用しますか？'
            $applyLabel = 'このように直す'
            switch ($kind) {
                'rename' {
                    Write-Host "→ $(Split-Path -Leaf $fix.Source) を $(Split-Path -Leaf $target) に変更します．"
                }
                'copy-numbered' {
                    $overwrite = Test-Path -LiteralPath $target
                    if ($overwrite) {
                        Write-Host "→ 直下の $newName を，選んだ解答で上書きします．"
                        $question = '同じ名前のファイルを上書きしますか？'
                        $applyLabel = '上書きする'
                    } else {
                        Write-Host "→ $($src.Name) を $newName として直下にコピーします．"
                    }
                }
                'zip-extract' {
                    Write-Host "→ $($fix.Label)"
                    $question = 'ZIP から解答を取り出しますか？'
                    $applyLabel = '解答を取り出す'
                }
                'signature' {
                    # 修正案を作った時点の中身を覚えておき，適用の直前に変わっていないか確かめる．
                    $planHash = Get-AnswerFileHash $fix.Source
                    $plan = Get-HeaderFixPlan -Path $fix.Source -StudentId $StudentId -Report $fix.Report -Name $name -Defaults (Get-HeaderDefaults $AnswerDir)
                    # 修正案を作るあいだに保存されていたら，その修正案は使わない（作成の前後で中身が同じことを確かめる）．
                    if ((Get-AnswerFileHash $fix.Source) -ne $planHash) {
                        throw "$(Split-Path -Leaf $fix.Source) は修正案を作っている間に変更されました．"
                    }
                    if ($plan.Changes.Count -gt 0) {
                        Write-Host "→ $(Split-Path -Leaf $fix.Source) の署名を次のように変更します．"
                        foreach ($change in $plan.Changes) { Write-Host $change }
                    }
                }
                default { Write-Host "→ $($fix.Label)" }
            }
            if ($kind -eq 'signature' -and $plan.Changes.Count -eq 0) {
                $script:DeclinedFixes[$fix.Label] = $true
                continue
            }

            $choice = Read-SubmissionFixPrompt -Text $question -Apply $applyLabel -Caution:$overwrite
            if ($choice.Value -eq 'keep') {
                Exit-KeepingSubmission
                return $true
            }
            if ($choice.Value -ne 'apply') {
                $script:DeclinedFixes[$fix.Label] = $true
                if ($choice.Value -eq 'edit') {
                    Open-SubmissionFolderForRepair -AnswerDir $AnswerDir -SessionDir $SessionDir
                    return $true
                }
                continue
            }

            if ($kind -in @('rename','copy','copy-numbered','ipynb-convert') -and
                -not $overwrite -and (Test-Path -LiteralPath $target)) {
                throw "$(Split-Path -Leaf $target) がすでにあります．"
            }

            $applied = $true
            switch ($kind) {
                'rename' {
                    Move-Item -LiteralPath $fix.Source -Destination $target -ErrorAction Stop
                }
                { $_ -in @('copy','copy-numbered') } {
                    Copy-Item -LiteralPath $fix.Source -Destination $target -Force:$overwrite -ErrorAction Stop
                }
                'zip-extract' {
                    Add-Type -AssemblyName System.IO.Compression.FileSystem
                    $archive = [IO.Compression.ZipFile]::OpenRead($fix.Source)
                    $applied = $false
                    try {
                        foreach ($entryName in @($fix.Entries)) {
                            $entry = $archive.GetEntry($entryName)
                            if (-not $entry) { continue }
                            $destination = Join-Path $target $entry.Name
                            if (Test-Path -LiteralPath $destination) {
                                Write-Host "$($entry.Name) はすでにあります．" -ForegroundColor DarkGray
                                continue
                            }
                            # 途中で失敗しても，書きかけのファイルを解答として残さない．
                            $partial = Join-Path $target ('.incoming_' + [guid]::NewGuid().ToString('N') + '.partial')
                            try {
                                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $partial, $false)
                                [IO.File]::Move($partial, $destination)
                            } finally {
                                try {
                                    if ([IO.File]::Exists($partial)) { [IO.File]::Delete($partial) }
                                } catch {
                                    Write-Log "一時ファイルを削除できません: $partial / $($_.Exception.Message)"
                                }
                            }
                            $applied = $true
                            $appliedAny = $true
                        }
                    } finally { $archive.Dispose() }
                }
                'ipynb-convert' {
                    $notebook = (Read-SourceText $fix.Source) | ConvertFrom-Json
                    $blocks = @(foreach ($cell in $notebook.cells) {
                        if ($cell.cell_type -eq 'code') { (@($cell.source) -join '').TrimEnd() }
                    })
                    $newline = [Environment]::NewLine
                    $text = ($blocks -join ($newline + $newline)) + $newline
                    Save-AnswerFileSafely -Path $target -Text $text -Encoding ([Text.UTF8Encoding]::new($false)) -CreateOnly
                }
                'signature' {
                    Write-TextFileLike -Path $fix.Source -Text $plan.Text -Info $plan.Info -ExpectedSha256 $planHash
                }
                default { throw 'この修正案は適用できません．' }
            }
            if ($applied) {
                $appliedAny = $true
                Write-Log "修正: $($fix.Label)"
                # 適用したら，残りの修正案は古いパスを指している可能性がある → 検査し直してから次へ．
                return $true
            } else {
                $script:DeclinedFixes[$fix.Label] = $true
            }
        } catch {
            $script:DeclinedFixes[$fix.Label] = $true
            Write-Log "修正失敗: $($fix.Label) / $($_.Exception.Message)"
            if ($script:AnswerBackupKept) {
                # 置き換えの途中で止まり，控えを残した．解答の中身が確かでないので，提出には進ませない．
                Stop-WithError -Title '自動修正が途中で止まりました' -Guide '4-6' `
                    -Detail @($_.Exception.Message, "残した控え: $script:AnswerBackupKept", "対象: $($fix.Source)") `
                    -Hint @(
                        '解答の控えを残しています（場所は「TA・教員向けの詳細」の「残した控え」）．TA と解答ファイルの中身を確認してください．',
                        'TA は提出する版を決めて解答ファイルに反映し，解答用フォルダに控えがあれば外に移し，記録フォルダに needs_ta_review.txt があれば消してから（両方あれば両方），2_submit.bat を開き直してください．'
                    )
            } elseif ($kind -eq 'zip-extract' -and $applied) {
                Write-CaptureCallout -Tone Warning -Title 'ZIP からの取り出しが途中で止まりました' -Lines @(
                    '一部のファイルは解答用フォルダに取り出しました．',
                    '次の「提出前の確認」で，解答用フォルダの中身を確かめてください．'
                )
            } else {
                Write-CaptureCallout -Tone Warning -Title '自動では修正できませんでした' -Lines @(
                    '自動修正は行っていません．次の「提出前の確認」で解答ファイルの中身を確かめてください．',
                    'ファイルを開いているアプリを閉じてから「提出前の確認に戻る」を押すか，「解答用フォルダを開く」から自分で直してください．'
                )
            }
            Write-CaptureDetail "原因: $($_.Exception.Message)"
            [void](Read-CaptureChoice -Text '' -Choices ([ordered]@{ next = '提出前の確認に戻る' }) -Primary 'next')
            # 失敗の途中で解答が変わっている（学生の保存の割り込み・一部の取り出しなど）ことがあるので，
            # 残りの修正案も含めて，必ず検査し直した結果から選び直す．
            # この修正案は見送り扱いにしたので，同じ失敗をくり返すことはない．
            return $true
        }
    }
    return $appliedAny
}

function Write-FolderContents {
    param([string]$Dir, [string]$Indent = '     ')
    $items = @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike '.incoming_*' -and $_.Name -notlike '.wtest_*' -and
                       -not (Test-IsOsJunk $_.Name $_.PSIsContainer) } |
        Sort-Object @{ Expression = { $_.PSIsContainer } ; Descending = $true }, Name)
    if ($items.Count -eq 0) {
        Write-Host "${Indent}（空っぽ）" -ForegroundColor Red
        return
    }
    foreach ($it in $items) {
        if ($it.PSIsContainer) {
            Write-Host "${Indent}[フォルダ] $($it.Name)" -ForegroundColor Yellow
        } elseif ($it.Extension -ieq '.zip') {
            Write-Host "${Indent}$($it.Name)   ← ZIP" -ForegroundColor Green
        } elseif (Test-IsAnswerExt $it.Extension) {
            if ($it.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                Write-Host "${Indent}$($it.Name)（リンク）" -ForegroundColor Yellow
            } else {
                Write-CaptureSourcePreview -Name "$($it.Name)　（$(Format-Time $it.LastWriteTime) 保存）" -Path $it.FullName
            }
        } else {
            Write-Host "${Indent}$($it.Name)" -ForegroundColor Gray
        }
    }
}

# =========================================================
# USB メモリ
# =========================================================
$UsbIgnoreNames = @(
    'System Volume Information', '$RECYCLE.BIN', 'RECYCLER', 'RECYCLED',
    '.Trashes', '.Spotlight-V100', '.fseventsd', 'IndexerVolumeGuid', 'WPSettings.dat'
)

function Get-UsbRootItems {
    param([string]$Root)
    # 中身として数えるもの：Windows や Mac が勝手に作るもの・空のフォルダは除く
    @(Get-ChildItem -LiteralPath $root -Force -ErrorAction Stop |
        Where-Object {
            if ($UsbIgnoreNames -contains $_.Name -or (Test-IsOsJunk $_.Name $_.PSIsContainer)) { return $false }
            if (-not $_.PSIsContainer) { return $true }
            $any = Get-ChildItem -LiteralPath $_.FullName -File -Recurse -Force -ErrorAction SilentlyContinue |
                Where-Object { -not (Test-IsOsJunk $_.Name $false) } | Select-Object -First 1
            return ($null -ne $any)
        })
}

function Get-UsbDrives {
    param([string]$ExcludeRoot)
    $list = @()
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        try {
            if ($d.DriveType -ne [System.IO.DriveType]::Removable) { continue }
            if (-not $d.IsReady) { continue }
            $root = $d.RootDirectory.FullName
            if ($ExcludeRoot -and $root -ieq $ExcludeRoot) { continue }
            $items = @(Get-UsbRootItems -Root $root)
            $list += [pscustomobject]@{
                Root    = $root
                Letter  = $root.TrimEnd('\')
                Label   = $d.VolumeLabel
                Free    = $d.AvailableFreeSpace
                Items   = $items
                IsEmpty = ($items.Count -eq 0)
                IsTaKey = (Test-Path -LiteralPath (Join-Path $root 'TA_unlock.key'))
            }
        } catch {}
    }
    $list
}

function Get-UsbPayloadFiles {
    param([string]$AnswerDir)
    $folderName = Split-Path -Leaf $AnswerDir
    $zipPattern = '^' + [regex]::Escape($folderName) + '_[0-9]{6}\.zip$'
    Get-ChildItem -LiteralPath $AnswerDir -File -Force -ErrorAction Stop |
        Where-Object {
            -not (Test-IsOsJunk $_.Name $false) -and
            ((Test-IsAnswerExt $_.Extension) -or $_.Name -match $zipPattern)
        }
}

function Copy-AnswerFolderToUsb {
    param([string]$AnswerDir, [string]$UsbRoot)

    $name = Split-Path -Leaf $AnswerDir
    $dest = Join-Path $UsbRoot $name
    if (Test-Path -LiteralPath $dest) {
        throw "USB にすでに $name があります．"
    }

    $srcFiles = @(Get-UsbPayloadFiles -AnswerDir $AnswerDir)
    New-Item -ItemType Directory -Path $dest -ErrorAction Stop | Out-Null
    foreach ($file in $srcFiles) {
        Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $dest $file.Name) -ErrorAction Stop
    }

    foreach ($file in $srcFiles) {
        $copiedPath = Join-Path $dest $file.Name
        $sourceHash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
        $copiedHash = (Get-FileHash -LiteralPath $copiedPath -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($sourceHash -ne $copiedHash) {
            throw "USB の $($file.Name) が元のファイルと一致しません．"
        }
    }

    $destZips = @(Get-ChildItem -LiteralPath $dest -Filter '*.zip' -File -Force)
    if ($destZips.Count -ne 1) {
        throw "USB のフォルダ内の ZIP が $($destZips.Count) 個です（1個のはず）．"
    }
    return $dest
}

function Show-ManualUsbGuide {
    param([string]$AnswerDir, [string]$FolderName)
    try {
        Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') `
            -ArgumentList ('/select,"{0}"' -f $AnswerDir) -ErrorAction Stop
    } catch {
        Write-Host "  （フォルダを自動で開けませんでした: $AnswerDir）" -ForegroundColor Yellow
    }
    Write-Host ''
    Write-Host '==================================================' -ForegroundColor Cyan
    Write-Host '  自分で USB にコピーする方法' -ForegroundColor Cyan
    Write-Host '==================================================' -ForegroundColor Cyan
    Write-Host "  USB の直下に $FolderName フォルダを作ってください．" -ForegroundColor Yellow
    Write-Host '  PC の解答用フォルダから，次のファイルだけをそこへコピーしてください．'
    foreach ($file in @(Get-UsbPayloadFiles -AnswerDir $AnswerDir)) {
        Write-Host "     $($file.Name)" -ForegroundColor Cyan
    }
    Write-Host '  ファイルを USB の直下に置くと回収ではじかれます．' -ForegroundColor Red
    Write-Host '  × フォルダを自分で ZIP 圧縮する・名前を変える' -ForegroundColor Red
    Write-Host ''
    Write-Host 'コピーが終わったら「コピーした USB を確認」を押してください．' -ForegroundColor Cyan
}

function Test-UsbSubmission {
    # USB の中を，回収システム（usb_watcher.py・main.py）と同じ基準で調べる
    # 戻り値: @{ State = 'none' / 'ok' / 'ng'; Drive; Problems = @(@{ Level; Text; Fix }) }
    param([string]$AnswerDir, [string]$FolderName, [object[]]$Usbs, [switch]$AllowTaOverride, [switch]$AllowEvidenceOnly)

    $with = @($Usbs | Where-Object { Test-Path -LiteralPath (Join-Path $_.Root $FolderName) -PathType Container })
    if ($with.Count -eq 0) {
        return [pscustomobject]@{ State = 'none'; Drive = $null; Problems = @() }
    }

    $problems = New-Object System.Collections.ArrayList
    function Add-UsbProblem {
        param([string]$Level, [string]$Text, $Fix = $null)
        [void]$problems.Add([pscustomobject]@{ Level = $Level; Text = $Text; Fix = $Fix })
    }

    if ($with.Count -gt 1) {
        Add-UsbProblem 'NG' "$FolderName が 2 本以上の USB に入っています（$(@($with | ForEach-Object { $_.Letter }) -join ', ')）．提出する 1 本だけを挿してください"
        return [pscustomobject]@{ State = 'ng'; Drive = $with[0]; Problems = @($problems) }
    }

    $usb = $with[0]
    $dest = Join-Path $usb.Root $FolderName
    $sid = $FolderName.Substring(0, 8)
    $todayStr = $FolderName.Substring(9)
    $rebuild = [pscustomobject]@{
        Kind = 'usb-rebuild'; Source = $AnswerDir; Target = $dest
        Label = "USB の $FolderName を消して，解答用フォルダから作り直す"
    }

    # USB の直下
    foreach ($item in @($usb.Items | Where-Object { $_.Name -ne $FolderName })) {
        if ($item.PSIsContainer) {
            if ($item.Name -match '^[0-9]{8}_[0-9]{4}_[0-9]{2}_[0-9]{2}$') {
                Add-UsbProblem 'NG' "USB に別の提出フォルダ「$($item.Name)」があります → TA に USB を交換してもらってください"
            } elseif ($item.Name -match '[0-9]{8}' -and $item.Name -notmatch '_[0-9]{8}_') {
                # 回収: 学籍番号らしい番号を含むフォルダは「フォルダ名不正」で再提出
                Add-UsbProblem 'NG' "USB の直下にフォルダ「$($item.Name)」があります（名前の違う提出フォルダとして，はじかれます）→ TA に確認"
            }
        } else {
            $e = $item.Extension.ToLowerInvariant()
            if (@('.cpp', '.py', '.zip') -contains $e -and $item.Name -match '[0-9]{8}') {
                # 回収: 提出フォルダがあれば「提出フォルダの外のファイル」として黄色の注意（提出には含めない）
                $fix = [pscustomobject]@{
                    Kind = 'usb-delete'; Source = $item.FullName; Target = ''
                    Label = "USB の直下の $($item.Name) を消す"
                }
                Add-UsbProblem 'WARN' "USB の直下に「$($item.Name)」があります（提出フォルダの外なので，提出には含まれません）" $fix
            }
        }
    }

    # 提出フォルダの中身（回収の検証と同じ）
    $chk = Get-SubmissionCheck -AnswerDir $dest -StudentId $sid -MonthDay ($todayStr.Substring(5, 2) + $todayStr.Substring(8, 2)) -SaveDir '' -AllowTaOverride:$AllowTaOverride -AllowEvidenceOnly:$AllowEvidenceOnly
    foreach ($it in @($chk.Issues | Where-Object { $_.Level -eq 'NG' -or ($AllowTaOverride -and $_.TaReview) })) {
        if ($it.Level -eq 'NG') {
            Add-UsbProblem 'NG' "USB の $FolderName：$($it.Text)" $rebuild
        } else {
            Add-UsbProblem 'WARN' "TA 指示で提出：$($it.Text)"
        }
    }
    $zips = @(Get-ChildItem -LiteralPath $dest -Filter '*.zip' -File -Force -ErrorAction SilentlyContinue)
    $okZip = @($zips | Where-Object { $_.BaseName -match ('^' + $sid + '_' + [regex]::Escape($todayStr) + '_[0-9]{6}$') })
    if ($zips.Count -eq 0) {
        Add-UsbProblem 'NG' "USB の $FolderName に ZIP がありません" $rebuild
    } elseif ($okZip.Count -eq 0) {
        Add-UsbProblem 'NG' "USB の $FolderName の ZIP の名前が違います（$($zips[0].Name)）" $rebuild
    }

    if ($okZip.Count -eq 1) {
        try {
            Assert-CaptureAnswerInventory -ZipPath $okZip[0].FullName -AnswerDir $dest
        } catch {
            Add-UsbProblem 'NG' "USB の ZIP と解答を照合できません：$($_.Exception.Message)" $rebuild
        }
    }

    # 解答用フォルダとの違い（コピーし損ね・古いものをコピーした）
    $srcRoot = Normalize-Path $AnswerDir
    $srcFiles = @(Get-UsbPayloadFiles -AnswerDir $AnswerDir)
    $dstRoot = Normalize-Path $dest
    $dstFiles = @(Get-ChildItem -LiteralPath $dest -File -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object { -not (Test-IsOsJunk $_.Name $false) })
    $srcMap = @{}
    foreach ($f in $srcFiles) { $srcMap[$f.FullName.Substring($srcRoot.Length).TrimStart('\').ToLowerInvariant()] = $f }
    $dstMap = @{}
    foreach ($f in $dstFiles) { $dstMap[$f.FullName.Substring($dstRoot.Length).TrimStart('\').ToLowerInvariant()] = $f }
    $diff = @()
    foreach ($rel in $srcMap.Keys) {
        if (-not $dstMap.ContainsKey($rel)) { $diff += "USB に無い: $($srcMap[$rel].Name)"; continue }
        try {
            $h1 = (Get-FileHash -LiteralPath $srcMap[$rel].FullName -Algorithm SHA256).Hash
            $h2 = (Get-FileHash -LiteralPath $dstMap[$rel].FullName -Algorithm SHA256).Hash
            if ($h1 -ne $h2) { $diff += "中身が違う: $($srcMap[$rel].Name)" }
        } catch {
            $diff += "読めない: $($srcMap[$rel].Name)"
        }
    }
    foreach ($rel in $dstMap.Keys) {
        if (-not $srcMap.ContainsKey($rel)) { $diff += "USB にだけある: $($dstMap[$rel].Name)" }
    }
    if ($diff.Count -gt 0 -and @($problems | Where-Object { $_.Fix -eq $rebuild }).Count -eq 0) {
        Add-UsbProblem 'NG' "USB の $FolderName が解答用フォルダと違います（$(@($diff | Select-Object -First 4) -join ' ／ ')）" $rebuild
    }

    $state = 'ok'
    if (@($problems | Where-Object { $_.Level -eq 'NG' }).Count -gt 0) { $state = 'ng' }
    return [pscustomobject]@{ State = $state; Drive = $usb; Problems = @($problems) }
}

function Invoke-UsbEject {
    # エクスプローラーの「取り出し」と同じ操作で USB を安全に取り外す．取り外せたら $true
    param([string]$Root)
    $letter = $Root.TrimEnd('\')
    $shell = $computer = $item = $null
    try {
        $shell = New-Object -ComObject Shell.Application
        $computer = $shell.Namespace(17)
        $item = $computer.ParseName($Root)
        if (-not $item) { $item = $computer.ParseName($letter) }
        if (-not $item) { return $false }
        $item.InvokeVerb('Eject')
    } catch {
        Write-Log "取り出しの呼び出しに失敗: $($_.Exception.Message)"
        return $false
    } finally {
        foreach ($com in @($item, $computer, $shell)) {
            if ($com -and [Runtime.InteropServices.Marshal]::IsComObject($com)) {
                [void][Runtime.InteropServices.Marshal]::ReleaseComObject($com)
            }
        }
    }

    # 取り出しは一度だけ依頼し，対象ドライブだけを確認する．
    $drive = New-Object System.IO.DriveInfo($Root)
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 500
        if (-not $drive.IsReady) { return $true }
    }
    return $false
}

function Get-CaptureAnswerInventory {
    param([string]$AnswerDir)
    foreach ($file in @(Get-AnswerFiles $AnswerDir)) {
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "リンクは解答として提出できません: $($file.Name)"
        }
        [pscustomobject]@{
            name = $file.Name
            sha256 = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
        }
    }
}

function Assert-CaptureAnswerInventory {
    param([string]$ZipPath, [string]$AnswerDir)
    $manifest = Read-CaptureZipManifest $ZipPath
    if (-not $manifest) { throw '撮影 ZIP に照合情報がありません．1_start.bat で再開し，提出用 ZIP を作り直してください．' }
    if ($manifest.zip_name -cne (Split-Path -Leaf $ZipPath)) { throw '撮影 ZIP の名前が照合情報と一致しません．' }
    $current = @(Get-CaptureAnswerInventory $AnswerDir)
    if (@($manifest.answers).Count -ne $current.Count) { throw 'ZIP 作成後に解答ファイルが増減しました．' }
    foreach ($file in $current) {
        $matching = @($manifest.answers | Where-Object { $_.name -ceq $file.name -and $_.sha256 -ceq $file.sha256 })
        if ($matching.Count -ne 1) { throw "ZIP 作成後に解答を変更しています: $($file.name)" }
    }
}

function Add-CaptureImageToArchive {
    param($Archive, [IO.FileInfo]$File)
    $sourceStream = [IO.File]::OpenRead($File.FullName)
    try {
        if ($sourceStream.Length -lt 4) { throw "撮影画像が空か不完全です: $($File.Name)" }
        $entry = $Archive.CreateEntry($File.Name, [IO.Compression.CompressionLevel]::NoCompression)
        $output = $entry.Open()
        try {
            $hash = [Security.Cryptography.SHA256]::Create()
            try {
                $buffer = New-Object byte[] 65536
                while (($read = $sourceStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $output.Write($buffer, 0, $read)
                    [void]$hash.TransformBlock($buffer, 0, $read, $buffer, 0)
                }
                [void]$hash.TransformFinalBlock($buffer, 0, 0)
                $checksum = [BitConverter]::ToString($hash.Hash).Replace('-', '').ToLowerInvariant()
                [pscustomobject]@{ name = $File.Name; sha256 = $checksum }
            } finally {
                $hash.Dispose()
            }
        } finally {
            $output.Dispose()
        }
    } finally {
        $sourceStream.Dispose()
    }
}

function New-CaptureSnapshotArchive {
    param(
        [string]$ZipPath, [string]$SessionDir, [string]$StudentId, [string]$ExamDate,
        [IO.FileInfo[]]$Images, [object[]]$Answers, [string]$CaptureVersion
    )
    Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    $exam = Read-CaptureExam (Join-Path $SessionDir 'capture_exam_session.json')
    $archive = [IO.Compression.ZipFile]::Open($ZipPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        $inventory = @(foreach ($image in $Images) { Add-CaptureImageToArchive -Archive $archive -File $image })
        # 撮影中に更新される PID・警告フラグや途中の JPEG は入れず，診断記録の写しを入れる．
        foreach ($name in @(
            'student_id.txt', 'answer_dir.txt', 'answer_place.txt', 'start_log.txt', 'capture_error.log',
            'network_warning.log', 'exam_policy_warning.log', 'folder_warning.log', 'answer_moved.log',
            'network_warning_ack.txt'
        )) {
            $path = Join-Path $SessionDir $name
            if (-not [IO.File]::Exists($path)) { continue }
            try {
                $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
                $logStream = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
            } catch {
                Write-Log "ZIP に記録の写しを追加できませんでした: $name / $($_.Exception.Message)"
                continue
            }
            try {
                $entry = $archive.CreateEntry($name)
                $output = $entry.Open()
                try { $logStream.CopyTo($output) } finally { $output.Dispose() }
            } finally {
                $logStream.Dispose()
            }
        }
        $manifest = [ordered]@{
            version = 1
            exam_id = [string]$exam.exam_id
            exam_date = $ExamDate
            challenge = [string]$exam.challenge
            student_id = $StudentId
            capture_version = $CaptureVersion
            submit_version = $script:ScriptVersion
            zip_name = Split-Path -Leaf $ZipPath
            images = $inventory
            answers = @($Answers)
        }
        $entry = $archive.CreateEntry('capture_manifest.json')
        $writer = [IO.StreamWriter]::new($entry.Open(), [Text.UTF8Encoding]::new($false))
        try { $writer.Write((ConvertTo-Json -InputObject $manifest -Depth 5 -Compress)) }
        finally { $writer.Dispose() }
    } finally {
        $archive.Dispose()
    }
}

function Complete-WorkflowUsbCopy {
    param([string]$FolderName, [string]$ZipName)
    if ($FolderName -ne $script:ActiveWorkflowFolder) { throw 'USB と試験の記録が一致しません．' }
    $state = $script:ActiveWorkflow
    if (-not $state.pending -or $state.pending.zip_name -cne $ZipName) {
        throw 'USB と提出状態の対応を確認できません．'
    }
    if (Test-CaptureWarningPending $script:ActiveSessionDir) {
        throw '試験中の警告が残っています．TA の解除後に USB の確認をやり直してください．'
    }
    $newState = [pscustomobject]@{ version = 1; latest = $state.pending; pending = $null; resubmission = $null }
    Set-CaptureWorkflow -FolderName $FolderName -State $newState
    $script:ActiveWorkflow = $newState
}

function Confirm-SessionExit {
    param([string]$FolderName, [string]$SessionDir, [string]$AnswerDir, $Latest, [switch]$RetainPrevious)
    if (-not $Latest) { return $false }

    $title = '退出の確認'
    if ($RetainPrevious) { $title = '前回の提出で退出する' }
    $script:ShowUsbResult = $false
    Set-CaptureStage -Title $title -Description '教室のスクリーンに自分の提出が表示されていることを確認してから，「退出を確定する」を押してください．' -Step 4 -Topic $(if ($RetainPrevious) { 'resubmit' } else { 'finish' })
    Write-CaptureCallout -Tone Warning -Title '退出を確定すると元に戻せません' -Lines @(
        '撮影が終了し，この日の試験は終わりです．',
        'あとから解答を直したり再開したりするには，TA の許可が必要になります．'
    )
    if (-not (Read-CaptureConfirmation -Text '教室のスクリーンで自分の提出を確認しましたか？' -Confirm '退出を確定する' -Back '戻る' -Caution)) { return $false }
    if ((Get-NowText 'yyyy_MM_dd') -ne $FolderName.Substring(9) -or (Test-CaptureWarningPending $SessionDir)) {
        Stop-WithError -Title '日付または試験中の警告状態が変わりました．'
    }

    # 止める対象の撮影プロセスを，退出を確定する前に特定する．特定できなければ退出を確定しない．
    $identity = Get-CaptureProcessIdentity -SessionDir $SessionDir -ScriptPaths $script:CaptureScriptPaths
    if ($identity.State -eq 'Unknown') {
        Write-Log "退出を確定しない（撮影プロセスを特定できない）: $($identity.Reason)"
        Stop-WithError -Title '撮影の状態を確認できません' -Detail @($identity.Reason) `
            -Hint @('退出はまだ確定していません．TA が撮影の状態を確認します．')
    }

    $verifiedArchive = [bool](Find-VerifiedWorkflowZip -FolderName $FolderName -AnswerDir $AnswerDir -Receipt $Latest)
    Set-CaptureExitMarker -FolderName $FolderName -DeleteImages:$verifiedArchive
    Write-Log ("{0}: $FolderName / $($Latest.zip_name) / 撮影 {1}" -f $(if ($RetainPrevious) { '再提出を取りやめて退出を確定' } else { '退出確定' }), $(if ($identity.State -eq 'Running') { "PID $($identity.ProcessId)" } else { '動いていない' }))
    if (-not $verifiedArchive) {
        Write-Log '退出確定: 照合済み ZIP を PC 上で確認できなかったため，元画像を残す'
    }

    $stopped = $true
    if ($identity.State -eq 'Running') {
        # 撮影本体は退出の目印を見て自分で止まり，照合済み ZIP があるときは画像を片付ける．
        $stop = Stop-CaptureSafely -Identity $identity
        $stopped = $stop.Stopped
        Write-Log "退出確定: 撮影の停止 = $($stop.Stopped) / $($stop.Reason)"
    } elseif ($verifiedArchive) {
        # 撮影が動いていないことを確かめたときだけ，ここで画像を片付ける（動いている撮影と取り合わない）．
        $sid = $FolderName.Substring(0, 8)
        $pattern = '^' + $sid + '_[0-9]{3,}_[0-9]{6}\.jpg$|^\.capture_[a-f0-9]{32}\.partial$'
        Get-ChildItem -LiteralPath $SessionDir -File -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match $pattern -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
    $script:ExitUnconfirmed = -not $stopped
    if (-not $stopped) {
        Write-Log '退出確定: 撮影の停止を確認できない（成功画面を出さない）'
        Set-CaptureStage -Title '撮影を止められませんでした' -Description '退出は確定しましたが，撮影の停止を確認できません．画面を閉じずに，手を挙げて TA を呼んでください．' -Tone Error -Action TA
        Write-CaptureDetail "撮影のプロセス: PID $($identity.ProcessId)"
    } else {
        $script:CaptureStopped = $true
        Set-CaptureStage -Title '今日の試験は終了です' -Description '静かに退出してください．お疲れさまでした．' -Tone Success -Phase '4' -Status '提出済みで退出'
        Write-CaptureCallout -Tone Success -Lines @('撮影は終了しました．', 'Wi-Fi・Bluetooth は教室を出てから ON にしてください．')
    }
    if (-not $verifiedArchive) {
        Write-CaptureCallout -Tone Info -Lines @('照合済みの ZIP を PC 上で確認できなかったため，撮影画像は PC に残しています．')
    }
    return $true
}

function Exit-KeepingSubmission {
    if (Confirm-SessionExit -FolderName $script:ActiveWorkflowFolder -SessionDir $script:ActiveSessionDir -AnswerDir $script:ActiveAnswerDir -Latest $script:ActiveWorkflow.latest -RetainPrevious) {
        # 撮影の終了を確認できないときは，TA が見るまで画面を残す．
        Wait-CaptureClose -KeepForTa:$script:ExitUnconfirmed
        exit 0
    }
}

function Remove-PreviousSubmissionZips {
    param([string]$FolderName, [string]$AnswerDir)
    try {
        Remove-CaptureResubmissionZips -FolderName $FolderName -AnswerDir $AnswerDir -State $script:ActiveWorkflow
    } catch {
        Stop-WithError -SelfFix -Guide '4-3' -Title '前回の提出 ZIP を片付けられませんでした' -Detail @($_.Exception.Message) -Hint @(
            '解答用フォルダの ZIP を開いているウィンドウ（エクスプローラーや ZIP の中身の表示）を閉じてください．',
            'この画面を閉じて，2_submit.bat をもう一度開いてください．',
            '同じ表示がもう一度出たら，手を挙げて TA を呼んでください．'
        )
    }
}

function Read-AfterSubmissionAction {
    param([string]$FolderName, [string]$SessionDir, [string]$AnswerDir)
    while ($true) {
        $state = $script:ActiveWorkflow
        $choices = [ordered]@{}
        $instruction = '教室のスクリーンで自分の提出を確認したら，「退出する」か「再提出に向けて再開する」を選んでください．'
        $tones = @{ r = 'Normal'; e = 'Success' }
        if ($state.latest) {
            $choices.r = '再提出に向けて再開する'
            $choices.e = $(if ($state.resubmission) { '再提出せずに退出する' } else { '退出する' })
        } else {
            $instruction = 'USB へのコピーが完了していません．手を挙げて TA を呼ぶか，提出用 ZIP を作り直してください．'
            $choices.r = '提出用 ZIP を作り直す'
            $tones.r = 'Primary'
        }
        if (-not $script:ShowUsbResult) {
            if ($script:UsbResultView) {
                # この画面で USB に提出した直後なら，取り外しの結果などの案内を出し直す．
                Show-UsbResult
            } else {
                $tone = $(if ($state.latest) { 'Normal' } else { 'Warning' })
                Set-CaptureStage -Title '提出した内容を確認する' -Description $instruction -Tone $tone -Step 4
            }
        }
        $script:ShowUsbResult = $true
        $choice = Read-CaptureChoice -Text $instruction -Choices $choices -Tones $tones -AllowTaShortcut:([bool]($state.pending -or $state.latest))
        switch ($choice) {
            'e' {
                if (Confirm-SessionExit -FolderName $FolderName -SessionDir $SessionDir -AnswerDir $AnswerDir -Latest $state.latest -RetainPrevious:([bool]$state.resubmission)) {
                    return 'exit'
                }
            }
            'r' {
                $script:ShowUsbResult = $false
                if ($state.latest) {
                    # USB で提出済み（回収あり）→ もう一度提出すると減点の対象になる．
                    Set-CaptureStage -Title '再提出の準備を始めますか？' -Description '解答を直してもう一度提出する場合だけ進んでください．' -Tone Warning -Step 4 -Guide '4-3'
                    Write-CaptureCallout -Tone Warning -Title '再提出すると減点されます' -Lines @(
                        '2 回目以降の提出は 1 回につき 5% 減点されます．採点するのは最後の提出です．',
                        '解答用フォルダから前回の提出 ZIP を片付け，撮影を続けます．',
                        '解答を直して保存したら，2_submit.bat を開いて新しい空の USB で提出し直します．'
                    )
                    $question = '前回の提出 ZIP を片付けて，再提出の準備を始めますか？'
                } else {
                    # USB へのコピーが終わっていない ZIP の作り直し．提出回数には数えない．
                    Set-CaptureStage -Title '提出用 ZIP を作り直しますか？' -Description 'USB へのコピーが終わっていないので，まだ提出は完了していません．' -Tone Warning -Step 4 -Guide '4-2'
                    Write-CaptureCallout -Tone Info -Title '作り直しの流れ' -Lines @(
                        '解答用フォルダから作成済みの提出 ZIP を片付け，撮影を続けます．',
                        '解答を確認して保存したら，2_submit.bat を開いて「提出前の確認」からやり直します．'
                    )
                    $question = '作成済みの提出 ZIP を片付けて，作り直しの準備を始めますか？'
                }
                if (-not (Read-CaptureConfirmation -Text $question -Confirm '準備を始める' -Back '戻る')) { continue }

                $live = Get-LiveCaptureStatus $SessionDir
                if (-not $live -or $live.STATE -ne 'RUNNING' -or $live.SNAPSHOT -ne 'ATOMIC') {
                    # ロックを解放してから，同じ画面で撮影の起動と TA 確認に進む．
                    return 'start'
                }
                $script:ActiveWorkflow = Start-CaptureResubmission -FolderName $FolderName
                Remove-PreviousSubmissionZips -FolderName $FolderName -AnswerDir $AnswerDir
                Write-Log '再提出に向けて再開'
                try {
                    Open-CaptureAnswerFolder -Path $AnswerDir -SessionDir $SessionDir
                } catch {
                    Set-CaptureStage -Title '提出し直す準備ができました' -Description '解答を直して保存し，エディタを閉じてから 2_submit.bat を開いてください．' -Tone Success -Guide '4-3'
                    Write-CaptureCallout -Tone Warning -Lines @("フォルダを自動で開けませんでした．エクスプローラーで次のフォルダを開いてください：$AnswerDir")
                    Wait-CaptureClose
                }
                return 'resume'
            }
            'ta' {
                $script:ShowUsbResult = $false
                $selected = Read-SubmissionTaAction -Choices ([ordered]@{ copy = '作成済み ZIP を USB にコピー' })
                if ($selected -ne 'copy') { continue }
                $copyRecord = $state.pending
                if (-not $copyRecord) { $copyRecord = $state.latest }
                if ($copyRecord) {
                    $path = Join-Path $AnswerDir $copyRecord.zip_name
                    try {
                        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or
                            (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -ne $copyRecord.sha256) {
                            throw '作成済み ZIP を照合できません．'
                        }
                        Assert-CaptureAnswerInventory -ZipPath $path -AnswerDir $AnswerDir
                        return 'copy'
                    } catch {
                        Write-Log "TA: 作成済み ZIP の USB コピーを中止 / $($_.Exception.Message)"
                        Write-CaptureCallout -Tone Warning -Title '作成済み ZIP は使えません' -Lines @(
                            $_.Exception.Message,
                            'ZIP を作り直す場合は，提出画面の「再提出に向けて再開する」（または「提出用 ZIP を作り直す」）を押してください．'
                        )
                        [void](Read-CaptureChoice -Text '' -Choices ([ordered]@{ back = '提出画面に戻る' }) -Primary 'back')
                    }
                }
            }
        }
    }
}

function Complete-UsbSubmission {
    # 確認できた USB を取り出して，提出OK を出す
    param($Usb, [string]$FolderName, [string]$Dest, [string]$ZipName, [object[]]$Warnings = @())

    Complete-WorkflowUsbCopy -FolderName $FolderName -ZipName $ZipName
    $script:ZipCreatedNote = @()
    $script:ZipCreatedDetail = ''
    $destAnswers = @(Get-AnswerFiles $Dest)
    Write-Log "USB 確認OK: $Dest （解答 $($destAnswers.Count) 件）"
    $receiptSaved = $true
    if ($destAnswers.Count -gt 0) {
        $receiptSaved = Save-SubmissionReceipt -FolderName $FolderName -ZipName $ZipName
    }

    Set-CaptureStage -Title 'USB を安全に取り外しています' -Description '完了するまで USB を抜かないでください．'
    $ejected = Invoke-UsbEject -Root $Usb.Root
    Write-Log "USB 取り出し: $ejected"

    # 結果の画面は控えておき，「再提出」や「退出」の確認から戻ったときにも同じ案内を出し直す．
    $view = @{ Callouts = New-Object System.Collections.ArrayList }
    if ($destAnswers.Count -eq 0) {
        $view.Stage = @{ Title = '撮影 ZIP を USB に保存しました'; Description = '解答は0個です．回収側で再提出と判定されます．'; Tone = 'Warning' }
        if (-not $ejected) { $view.Stage.Action = 'TA' }
    } elseif (-not $ejected) {
        # コピーと確認は済んでいるが，USB を抜いてよい状態ではない．
        $view.Stage = @{ Title = 'USB へのコピーと確認は終わりました'; Description = 'USB を自動で取り外せませんでした．USB は挿したまま，手を挙げて TA を呼んでください．'; Tone = 'Warning'; Action = 'TA' }
    } else {
        $view.Stage = @{ Title = '提出OK！'; Description = 'USB へのコピーと中身の確認が終わりました．次の順に進めてください．'; Tone = 'Success' }
    }
    if (-not $receiptSaved) {
        [void]$view.Callouts.Add(@{ Tone = 'Warning'; Title = 'この PC の提出回数を記録できませんでした'; Lines = @('USB への提出はできています．TA に伝えてください．') })
    }
    if ($ejected) {
        [void]$view.Callouts.Add(@{ Tone = 'Success'; Title = 'USB は安全に取り外せる状態です'; Lines = @(
            '1. USB メモリを抜いて，手を挙げて TA に渡してください．',
            '2. 教室のスクリーンで自分の提出を確認してください．',
            '3. 下のボタンで「退出する」か「再提出に向けて再開する」を選んでください．'
        ) })
    } else {
        [void]$view.Callouts.Add(@{ Tone = 'Error'; Title = 'USB は挿したまま，手を挙げて TA を呼んでください'; Lines = @(
            'USB を開いているウィンドウがあるなどの理由で，自動で取り外せませんでした．無理に抜かないでください．',
            'TA が USB を取り外したら，教室のスクリーンで自分の提出を確認し，下のボタンで退出か再提出を選んでください．'
        ) })
    }
    if ($Warnings) { [void]$view.Callouts.Add(@{ Tone = 'Warning'; Title = '注意'; Lines = @($Warnings | ForEach-Object { $_.Text }) }) }
    [void]$view.Callouts.Add(@{ Tone = 'Info'; Title = 'USB に入れたもの'; Lines = @("フォルダ $FolderName", "ZIP 1個 ／ 解答ファイル $($destAnswers.Count)個") })
    $script:UsbResultView = $view
    Show-UsbResult
}

function Show-UsbResult {
    $view = $script:UsbResultView
    $action = ''
    if ($view.Stage.Action) { $action = $view.Stage.Action }
    Set-CaptureStage -Title $view.Stage.Title -Description $view.Stage.Description -Tone $view.Stage.Tone -Step 4 -Action $action
    foreach ($callout in $view.Callouts) {
        Write-CaptureCallout -Tone $callout.Tone -Title $callout.Title -Lines $callout.Lines
    }
    $script:ShowUsbResult = $true
}

function Invoke-UsbStep {
    # 空の USB が挿されたら，自動でコピー → 確認 → 安全な取り外し まで行う
    param([string]$AnswerDir, [string]$FolderName, [string]$ZipName, [switch]$AllowTaOverride, [switch]$AllowEvidenceOnly)

    Assert-CaptureAnswerInventory -ZipPath (Join-Path $AnswerDir $ZipName) -AnswerDir $AnswerDir
    # USB の交換・作り直しでは，PC 側の解答にあるエラーは直らない．
    $sid = $FolderName.Substring(0, 8)
    $monthDay = $FolderName.Substring(14, 2) + $FolderName.Substring(17, 2)
    $sourceCheck = Get-SubmissionCheck -AnswerDir $AnswerDir -StudentId $sid -MonthDay $monthDay -SaveDir '' -AllowTaOverride:$AllowTaOverride -AllowEvidenceOnly:$AllowEvidenceOnly
    $sourceErrors = @($sourceCheck.Issues | Where-Object { $_.Level -eq 'NG' })
    if ($sourceErrors.Count -gt 0) {
        Stop-WithError -Title '解答用フォルダに直す必要がある項目があり，USB にコピーできません' `
            -Items @($sourceErrors | ForEach-Object { $_.Text }) `
            -Hint @('TA と，1_start.bat で撮影を再開し，再提出の手順で解答を直してください．')
    }

    $answerRoot = ''
    try { $answerRoot = [System.IO.Path]::GetPathRoot($AnswerDir) } catch {}

    $showUsbWait = {
        Set-CaptureStage -Title '空の USB を挿してください' -Description '手を挙げて TA から空の提出用 USB を受け取り，PC に挿してください．' -Step 3
        if ($script:ZipCreatedNote) {
            Write-CaptureCallout -Tone Success -Title '提出用 ZIP ができました' -Lines $script:ZipCreatedNote
            if ($script:ZipCreatedDetail) { Write-CaptureDetail $script:ZipCreatedDetail }
        }
        Write-CaptureCallout -Tone Info -Lines @(
            '挿すと，自動でコピー・確認・安全な取り外しまで行います．',
            '「提出OK！」と表示されるまで USB を抜かないでください．'
        )
    }
    & $showUsbWait

    $lastSig = '(start)'
    $manual = $false
    $usbPrompt = ''
    $usbChoices = [ordered]@{ cancel = 'USB に入れずに終わる'; manual = '自分でコピーする（TA と）' }
    $manualChoices = [ordered]@{ cancel = 'USB に入れずに終わる'; check = 'コピーした USB を確認' }
    $usbTones = @{ cancel = 'Warning'; manual = 'Quiet' }
    if ($script:ActiveWorkflow.latest) {
        $usbChoices.keep = '再提出せずに退出する'
        $manualChoices.keep = '再提出せずに退出する'
    }
    while ($true) {
        if ($manual) {
            $key = Read-CaptureChoice -Text 'USB へのコピーが終わったら押してください．' -Choices $manualChoices -Primary 'check' -Tones $usbTones
        } else {
            if (-not $usbPrompt) {
                $usbPrompt = Start-CapturePrompt -Text 'USB を待っています…' -Choices $usbChoices -Kind Monitor -Tones $usbTones
            }
            $response = Receive-CapturePrompt -Id $usbPrompt -TimeoutMilliseconds 0
            $key = ''
            if ($response) {
                $key = $response.Value
                $usbPrompt = ''
            }
        }

        if ($key -eq 'keep') {
            Exit-KeepingSubmission
            if ($manual) { Show-ManualUsbGuide -AnswerDir $AnswerDir -FolderName $FolderName }
            else {
                & $showUsbWait
                $lastSig = '(restart)'
            }
            continue
        }
        if ($key -eq 'cancel') {
            # 押し間違いで提出が終わったと思い込まないよう，強めに確認する．
            Set-CaptureStage -Title 'USB に入れずに終わりますか？' -Description 'まだ提出は完了していません．' -Tone Warning -Guide '4-2'
            Write-CaptureCallout -Tone Warning -Title 'USB に入れないと提出になりません' -Lines @(
                '提出用 ZIP は解答用フォルダにできています．',
                'あとで USB に入れる場合は，2_submit.bat を開き直して TA を呼んでください．'
            )
            if (-not (Read-CaptureConfirmation -Text 'USB に入れずに，この画面を終わりますか？' -Confirm 'USB に入れずに終わる' -Back 'USB の提出に戻る' -Caution)) {
                if ($manual) {
                    Set-CaptureStage -Title 'USB へ自分でコピーする' -Description 'TA と一緒に，表示されたファイルをコピーしてください．' -Step 3
                    Show-ManualUsbGuide -AnswerDir $AnswerDir -FolderName $FolderName
                } else {
                    & $showUsbWait
                    $lastSig = '(restart)'
                }
                continue
            }
            Set-CaptureStage -Title 'USB へのコピーを中止しました' -Description 'まだ提出は完了していません．' -Tone Warning -Guide '4-2'
            Write-CaptureCallout -Tone Warning -Lines @(
                'TA に提出する前に，USB に解答用フォルダが',
                "フォルダごと（$FolderName）入っていることを必ず確かめてください．"
            )
            Write-Log 'USB: 確認せずに終了'
            Wait-CaptureClose
            return $false
        }
        if ($key -eq 'manual' -and -not $manual) {
            # 自分でコピーする間は自動で触らない（コピー中に確認・作り直しをしないため）
            $manual = $true
            Set-CaptureStage -Title 'USB へ自分でコピーする' -Description 'TA と一緒に，表示されたファイルをコピーしてください．' -Step 3
            Show-ManualUsbGuide -AnswerDir $AnswerDir -FolderName $FolderName
            Write-Log 'USB: 手動コピーを選択'
            continue
        }

        $usbs = @(Get-UsbDrives -ExcludeRoot $answerRoot | Where-Object { -not $_.IsTaKey })

        if (-not $manual) {
            # 変化が無ければ待つ
            $sig = (@($usbs | ForEach-Object { "$($_.Root)|$($_.Items.Count)" }) -join ';')
            if ($sig -eq $lastSig) {
                Start-Sleep -Milliseconds 700
                continue
            }
            $lastSig = $sig
            if ($usbs.Count -gt 0) { Start-Sleep -Milliseconds 800 }      # 挿した直後は少し待つ
            $usbs = @(Get-UsbDrives -ExcludeRoot $answerRoot | Where-Object { -not $_.IsTaKey })
            $lastSig = (@($usbs | ForEach-Object { "$($_.Root)|$($_.Items.Count)" }) -join ';')
        }

        # ---- 自分のフォルダのほかに，別のものも入っている USB → 使わない ----
        #      （他の人に解答が渡らないよう，空ではない USB には書き込まない）
        $mixed = @($usbs | Where-Object {
            $u = $_
            (Test-Path -LiteralPath (Join-Path $u.Root $FolderName) -PathType Container) -and
            @($u.Items | Where-Object { $_.Name -ne $FolderName }).Count -gt 0 })
        if ($mixed.Count -gt 0) {
            if ($usbPrompt -and -not (Close-CapturePrompt -Id $usbPrompt)) { $lastSig = '(retry)'; continue }
            $usbPrompt = ''
            foreach ($u in $mixed) {
                Write-Host ''
                Write-Host "  [!] USB（$($u.Letter)）には，あなたの $FolderName のほかに別のものも入っています．" -ForegroundColor Red
                Write-Host '      他の人に解答が渡らないよう，空ではない USB は提出に使えません．' -ForegroundColor Red
                if (Read-CaptureConfirmation -Text "USB にある自分のフォルダ（$FolderName）を削除しますか？" -Confirm 'このフォルダを削除する' -Back '削除せず USB を交換する' -Caution) {
                    try {
                        Remove-Item -LiteralPath (Join-Path $u.Root $FolderName) -Recurse -Force -ErrorAction Stop
                        Write-Host '    ○ 消しました' -ForegroundColor Green
                        Write-Log "空ではない USB から自分のフォルダを削除: $($u.Root)"
                    } catch {
                        Write-Host "    × 消せませんでした（$($_.Exception.Message)）．TA に伝えてください．" -ForegroundColor Red
                    }
                }
            }
            Write-Host '  この USB を抜いて，TA に空の USB と交換してもらってください．挿し直せば自動で続きをします．' -ForegroundColor Yellow
            continue
        }

        # ---- 提出フォルダがすでに USB にある（やり直し・自分でコピーした）----
        $result = Test-UsbSubmission -AnswerDir $AnswerDir -FolderName $FolderName -Usbs $usbs -AllowTaOverride:$AllowTaOverride -AllowEvidenceOnly:$AllowEvidenceOnly
        if ($result.State -ne 'none') {
            $ng = @($result.Problems | Where-Object { $_.Level -eq 'NG' })
            $warn = @($result.Problems | Where-Object { $_.Level -eq 'WARN' })
            $rebuild = @($result.Problems | Where-Object { $_.Fix -and $_.Fix.Kind -eq 'usb-rebuild' } | Select-Object -First 1)

            if (-not $manual -and $rebuild.Count -gt 0 -and $ng.Count -eq @($ng | Where-Object { $_.Fix -and $_.Fix.Kind -eq 'usb-rebuild' }).Count) {
                # USB の提出フォルダが古い・壊れている → 解答用フォルダから自動で作り直す（このフォルダ以外は触らない）
                if ($usbPrompt -and -not (Close-CapturePrompt -Id $usbPrompt)) { $lastSig = '(retry)'; continue }
                $usbPrompt = ''
                Set-CaptureStage -Title 'USB の内容を作り直しています' -Description '確認が終わるまで USB を抜かないでください．' -Step 3
                Write-Host "  USB（$($result.Drive.Letter)）の $FolderName が解答用フォルダと違うので，作り直します．" -ForegroundColor Cyan
                try {
                    Remove-Item -LiteralPath $rebuild[0].Fix.Target -Recurse -Force -ErrorAction Stop
                    Write-Host '[処理中] USB にコピーしています（抜かないでください）...' -ForegroundColor Cyan
                    [void](Copy-AnswerFolderToUsb -AnswerDir $AnswerDir -UsbRoot $result.Drive.Root)
                    Write-Log "USB 作り直し: $($result.Drive.Root)"
                    $targetUsb = $result.Drive
                    $targetUsb.Items = @(Get-UsbRootItems -Root $targetUsb.Root)
                    $result = Test-UsbSubmission -AnswerDir $AnswerDir -FolderName $FolderName -Usbs @($targetUsb) -AllowTaOverride:$AllowTaOverride -AllowEvidenceOnly:$AllowEvidenceOnly
                    $ng = @($result.Problems | Where-Object { $_.Level -eq 'NG' })
                    $warn = @($result.Problems | Where-Object { $_.Level -eq 'WARN' })
                } catch {
                    Set-CaptureStage -Title 'USB を交換してください' -Description '手を挙げて TA を呼び，USB を交換してもらってください．' -Tone Warning -Action TA -Step 3
                    Write-CaptureCallout -Tone Info -Lines @('提出用 ZIP は無事です．新しい USB を挿せば，自動で続きをします．')
                    Write-CaptureDetail "書き直せなかった理由: $($_.Exception.Message)"
                    Write-Log "USB 作り直し失敗: $($_.Exception.Message)"
                    continue
                }
            }

            if ($result.State -eq 'none') {
                $lastSig = '(retry)'
                Write-Host '  USB の再確認ができませんでした．USB の接続を確かめてください．' -ForegroundColor Yellow
                continue
            }
            if ($result.State -eq 'ok') {
                if ($usbPrompt -and -not (Close-CapturePrompt -Id $usbPrompt)) { $lastSig = '(retry)'; continue }
                $usbPrompt = ''
                Complete-UsbSubmission -Usb $result.Drive -FolderName $FolderName `
                    -Dest (Join-Path $result.Drive.Root $FolderName) -ZipName $ZipName -Warnings $warn
                return $true
            }

            Write-Host ''
            Write-Host "  ■ USB（$($result.Drive.Letter)）の中身のままだと，回収ではじかれます" -ForegroundColor Red
            $i = 1
            foreach ($p in $ng) { Write-Host "    $i. $($p.Text)" -ForegroundColor Red; $i++ }
            Write-Host '  手を挙げて TA を呼び，USB を交換してもらってください．挿し直せば自動で続きをします．' -ForegroundColor Yellow
            continue
        }

        # 手動モードでは確認だけ行い，自動でコピーしない．
        if ($manual) {
            Write-Host "USB 内に $FolderName が見つかりません．フォルダを確認してから，もう一度ボタンを押してください．" -ForegroundColor Yellow
            continue
        }
        if ($usbs.Count -eq 0) { continue }

        $empty = @($usbs | Where-Object { $_.IsEmpty })
        if ($empty.Count -eq 0) {
            Write-Host ''
            Write-Host "  [!] 挿さっている USB（$(@($usbs | ForEach-Object { $_.Letter }) -join ', ')）は空ではないので，コピーしません．" -ForegroundColor Yellow
            Write-Host '      （他の人に解答が渡らないように，空の USB にだけコピーします）' -ForegroundColor DarkGray
            Write-Host '      配布用の USB なら抜いてください．提出用の USB なら，TA に空の USB と交換してもらってください．' -ForegroundColor Yellow
            Write-Log "空ではない USB のためコピーしない: $(@($usbs | ForEach-Object { $_.Root }) -join ', ')" 
            continue
        }
        if ($empty.Count -gt 1) {
            Write-Host ''
            Write-Host '  [!] 空の USB メモリが 2 本以上挿さっています．提出用の 1 本だけにしてください．' -ForegroundColor Yellow
            continue
        }

        $usb = $empty[0]
        $needBytes = 0
        try {
            $needBytes = (@(Get-UsbPayloadFiles -AnswerDir $AnswerDir) |
                Measure-Object -Property Length -Sum).Sum
        } catch {}
        if ($needBytes -and $usb.Free -lt ($needBytes + 1MB)) {
            Write-Host ''
            Write-Host '  [!] USB メモリの空き容量が足りません．TA に交換してもらってください．' -ForegroundColor Yellow
            continue
        }

        if ($usbPrompt -and -not (Close-CapturePrompt -Id $usbPrompt)) { $lastSig = '(retry)'; continue }
        $usbPrompt = ''
        Set-CaptureStage -Title 'USB にコピーしています' -Description '確認と取り外しが完了するまで USB を抜かないでください．' -Step 3
        try {
            $dest = Copy-AnswerFolderToUsb -AnswerDir $AnswerDir -UsbRoot $usb.Root
            Write-Log "USB コピー成功: $dest"
            # 回収と同じ目で USB をもう一度確認する
            $usb.Items = @(Get-UsbRootItems -Root $usb.Root)
            $check2 = Test-UsbSubmission -AnswerDir $AnswerDir -FolderName $FolderName -Usbs @($usb) -AllowTaOverride:$AllowTaOverride -AllowEvidenceOnly:$AllowEvidenceOnly
            if ($check2.State -eq 'ok') {
                Complete-UsbSubmission -Usb $usb -FolderName $FolderName -Dest $dest -ZipName $ZipName `
                    -Warnings @($check2.Problems | Where-Object { $_.Level -eq 'WARN' })
                return $true
            }
            Set-CaptureStage -Title 'USB の内容を再確認しています' -Description '確認が終わるまで USB を抜かないでください．' -Tone Warning
            $lastSig = '(retry)'
        } catch {
            Write-Log "USB コピー失敗: $($_.Exception.Message)"
            Set-CaptureStage -Title 'USB を交換してください' -Description '手を挙げて TA を呼び，USB を交換してもらってください．' -Tone Warning -Action TA -Step 3
            Write-CaptureCallout -Tone Info -Lines @('提出用 ZIP は無事です．新しい USB を挿せば，自動で続きをします．')
            Write-CaptureDetail "コピーできなかった理由: $($_.Exception.Message)"
        }
    }
}

# =========================================================
# 未提出で試験を終了する（解答ファイルが1つもない初回の提出だけ）
#   提出状態（workflow.json）・提出回数（*.zip.ok）・解答用フォルダには何も作らない．
#   通常の退出と同じ退出の目印（exit.confirmed，画像は消さない）で撮影を止め，
#   未提出で終えた記録は no_submission_exit.json と提出ログに残す．
# =========================================================
$script:AnswerLikeExtensions = @('.py', '.cpp', '.c', '.cc', '.cxx', '.c++', '.cp', '.h', '.hpp', '.ipynb')

function Find-AnswerLikeFiles {
    # 解答らしいファイルを，名前の正誤やフォルダの深さに関係なく探す（拡張子の大文字・小文字は区別しない）．
    # 「見つからなかった」（Ok=$true・Files が空）と「探せなかった」（Ok=$false）を区別して返す．
    # リンクのフォルダ・深すぎる階層・多すぎる件数は，中を確かめきれないので「探せなかった」とする．
    param([string]$Root, [int]$MaxDepth = 12, [int]$MaxEntries = 50000)
    $found = New-Object System.Collections.Generic.List[string]
    $answer = { param($ok, $why) [pscustomobject]@{ Ok = $ok; Files = @($found); Error = $why } }
    try {
        $rootInfo = [IO.DirectoryInfo]::new($Root)
        if (-not $rootInfo.Exists) { return (& $answer $false '解答用フォルダが見つかりません') }
        if ($rootInfo.Attributes -band [IO.FileAttributes]::ReparsePoint) { return (& $answer $false '解答用フォルダがリンクです') }
        $queue = New-Object System.Collections.Generic.Queue[object]
        $queue.Enqueue([pscustomobject]@{ Dir = $rootInfo; Depth = 0 })
        $count = 0
        while ($queue.Count -gt 0) {
            $item = $queue.Dequeue()
            foreach ($entry in $item.Dir.EnumerateFileSystemInfos()) {   # 読めないフォルダは例外 → 探せなかった
                $count++
                if ($count -gt $MaxEntries) { return (& $answer $false 'ファイルが多すぎて確認しきれません') }
                if ($entry -is [IO.DirectoryInfo]) {
                    if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { return (& $answer $false "リンクのフォルダがあります: $($entry.FullName)") }
                    if ($item.Depth + 1 -gt $MaxDepth) { return (& $answer $false 'フォルダの階層が深すぎて確認しきれません') }
                    $queue.Enqueue([pscustomobject]@{ Dir = $entry; Depth = $item.Depth + 1 })
                    continue
                }
                if (Test-IsOsJunk $entry.Name $false) { continue }
                $lower = $entry.Name.ToLowerInvariant()
                if ($script:AnswerLikeExtensions -contains [IO.Path]::GetExtension($lower) -or
                    $lower -match '\.(py|cpp|c|cc|cxx)\.(txt|text)$') {
                    $found.Add($entry.FullName)
                }
            }
        }
        return (& $answer $true '')
    } catch {
        return (& $answer $false $_.Exception.Message)
    }
}

function Get-NoSubmissionEligibility {
    # 「提出せずに試験を終了する」を出してよいかを，表示の直前と確定の直前に毎回調べ直す．
    #   Kind = Eligible   … 出してよい
    #          NotEligible … 当てはまらない（解答がある・提出済みなど．通常の提出前の確認を続ける）
    #          Error       … 確かめられない（フォルダがない・読めない・ZIP を列挙できない・状態ファイルが壊れている）→ TA
    #   Code は Error のときの原因の区分（TA 向けの詳細とログに出す）．
    param([string]$FolderName, [string]$AnswerDir, [string]$SessionDir, $Check)
    $answer = {
        param($kind, $why, $code = '')
        if ($kind -ne 'Eligible') { Write-Log "未提出終了のボタンを出さない（$kind$(if ($code) { "/$code" })）: $why" }
        [pscustomobject]@{ Eligible = ($kind -eq 'Eligible'); Kind = $kind; Code = $code; Reason = $why; ScanFailed = ($kind -eq 'Error') }
    }
    if ((Get-NowText 'yyyy_MM_dd') -ne $FolderName.Substring(9)) { return (& $answer 'NotEligible' '日付が変わった') }
    try { $locked = Test-CaptureExitLocked $FolderName } catch { return (& $answer 'Error' "退出の目印を確認できない: $($_.Exception.Message)" 'state_unreadable') }
    if ($locked) { return (& $answer 'NotEligible' '退出が確定している') }
    try { $warning = Test-CaptureWarningPending $SessionDir } catch { return (& $answer 'Error' "警告の記録を確認できない: $($_.Exception.Message)" 'state_unreadable') }
    if ($warning) { return (& $answer 'NotEligible' '試験中の警告が残っている') }
    try { $state = Get-CaptureWorkflow $FolderName } catch { return (& $answer 'Error' "提出状態の記録が壊れている: $($_.Exception.Message)" 'state_corrupt') }
    if ($state.latest -or $state.pending) { return (& $answer 'NotEligible' '提出の記録がある（提出済み・USB 未完了）') }
    if ($state.resubmission -and @($state.resubmission.old_zips).Count -gt 0) { return (& $answer 'NotEligible' '前回の提出 ZIP の片付けが残っている') }
    $historyDir = Join-Path $script:SubmissionHistoryRoot $FolderName
    try {
        if ([IO.Directory]::Exists($historyDir) -and @([IO.Directory]::GetFiles($historyDir, '*.zip.ok')).Count -gt 0) {
            return (& $answer 'NotEligible' '提出に成功した記録がある')
        }
    } catch { return (& $answer 'Error' "提出回数の記録を確認できない: $($_.Exception.Message)" 'state_unreadable') }
    if (-not [IO.Directory]::Exists($AnswerDir)) { return (& $answer 'Error' "解答用フォルダが見つからない: $AnswerDir" 'folder_missing') }
    try {
        $zipPattern = '^' + [regex]::Escape($FolderName) + '_[0-9]{6}\.zip$'
        $zips = @([IO.Directory]::GetFiles($AnswerDir, '*.zip') | Where-Object { [IO.Path]::GetFileName($_) -match $zipPattern })
    } catch { return (& $answer 'Error' "解答用フォルダの ZIP を列挙できない: $($_.Exception.Message)" 'zip_enum_failed') }
    if ($zips.Count -gt 0) { return (& $answer 'NotEligible' '提出用 ZIP が解答用フォルダにある') }
    $live = Get-LiveCaptureStatus $SessionDir
    if (-not $live -or $live.STATE -ne 'RUNNING') { return (& $answer 'NotEligible' '撮影中であることを確認できない') }
    if (@($Check.AnswerFiles).Count -gt 0) { return (& $answer 'NotEligible' '解答ファイルがある') }
    if (@($Check.Issues | Where-Object { $_.Fix }).Count -gt 0) { return (& $answer 'NotEligible' '取り出し・コピーなどで直せる解答の候補がある') }
    $scan = Find-AnswerLikeFiles -Root $AnswerDir
    if (-not $scan.Ok) {
        $code = $(if (-not [IO.Directory]::Exists($AnswerDir)) { 'folder_missing' } else { 'folder_access_failed' })
        return (& $answer 'Error' "解答用フォルダを確認できない: $($scan.Error)" $code)
    }
    if ($scan.Files.Count -gt 0) { return (& $answer 'NotEligible' "解答らしいファイルがある: $($scan.Files[0])") }
    return (& $answer 'Eligible' '')
}

function Show-NoSubmissionScanError {
    # 確かめられないときの学生向けの案内（原因の区分ごと）．詳しい原因は TA 向けの詳細とログ．
    param($Result, [string]$AnswerDir)
    $title = @{
        folder_missing = '解答用フォルダが見つかりません'
        folder_access_failed = '解答用フォルダを開けません'
        zip_enum_failed = '解答用フォルダの中身を確認できません'
        state_corrupt = '試験の記録を読み取れません'
        state_unreadable = '試験の記録を確認できません'
    }[[string]$Result.Code]
    if (-not $title) { $title = '解答用フォルダの中身を確認できません' }
    Stop-WithError -Title $title -Guide 'none' -Detail @("区分: $($Result.Code)", $Result.Reason, "解答用フォルダ: $AnswerDir") `
        -Hint @('試験は終了していません．撮影したデータも消していません．', 'TA が解答用フォルダと記録を確認します．')
}

function Get-SessionImageCount {
    param([string]$SessionDir, [string]$StudentId)
    $pattern = '^' + [regex]::Escape($StudentId) + '_[0-9]{3,}_[0-9]{6}\.jpg$'
    try {
        return @(Get-ChildItem -LiteralPath $SessionDir -File -Filter '*.jpg' -Force -ErrorAction Stop | Where-Object { $_.Name -match $pattern }).Count
    } catch {
        return -1
    }
}

function Confirm-NoSubmissionExit {
    # 確認画面 → 確定直前の再確認 → 終了．終了したら戻らない（exit 0）．やめた・取りやめたときは $false．
    param([string]$FolderName, [string]$AnswerDir, [string]$SessionDir, [string]$StudentId, [string]$MonthDay, [string[]]$TargetPaths)

    Set-CaptureStage -Title '提出せずに試験を終了しますか？' `
        -Description '解答ファイルを1つも提出せずに試験を終了します．終了を確定すると撮影が停止します．試験を再開するにはTAの許可が必要です．' `
        -Tone Warning -Step 4
    # 初期フォーカスと Enter は「戻る」．確定は赤いボタンをクリックしたときだけ．
    $id = Start-CapturePrompt -Text '提出せずに試験を終了しますか？' -Choices ([ordered]@{ back = '戻る'; yes = '提出せずに終了を確定する' }) `
        -Primary 'yes' -Caution -Focus 'back'
    $reply = Receive-CapturePrompt -Id $id
    if ($reply.Value -ne 'yes') {
        Write-Log '未提出終了: 確認画面で「戻る」（撮影は続く）'
        return $false
    }

    Set-CaptureStage -Title '終了の前にもう一度確認しています' -Description 'このまま待ってください．画面は閉じないでください．' -Step 4
    $check = Get-SubmissionCheck -AnswerDir $AnswerDir -StudentId $StudentId -MonthDay $MonthDay -SaveDir $SessionDir -Deep
    $again = Get-NoSubmissionEligibility -FolderName $FolderName -AnswerDir $AnswerDir -SessionDir $SessionDir -Check $check
    if (-not $again.Eligible) {
        Write-Log "未提出終了を取りやめ（確定直前の再確認）: $($again.Reason)"
        if ($again.Kind -eq 'Error') { Show-NoSubmissionScanError -Result $again -AnswerDir $AnswerDir }
        Set-CaptureStage -Title '試験は終了していません' -Description '解答用フォルダなどの状態が変わったため，終了を取りやめました．' -Tone Warning -Step 2
        Write-CaptureStateCallout
        Write-CaptureCallout -Tone Info -Lines @('「提出前の確認に戻る」を押して，表示された内容を確かめてください．')
        Write-CaptureDetail "取りやめた理由: $($again.Reason)"
        [void](Read-CaptureChoice -Text '' -Choices ([ordered]@{ next = '提出前の確認に戻る' }) -Primary 'next')
        return $false
    }

    Invoke-NoSubmissionExit -FolderName $FolderName -AnswerDir $AnswerDir -SessionDir $SessionDir -StudentId $StudentId -TargetPaths $TargetPaths
}

function Start-AnswerFolderWatch {
    # 解答用フォルダ全体（サブフォルダを含む）の作成・変更・名前の変更を，終了処理の間だけ見張る．
    # 探したあとに保存されたファイルも見落とさないため．見張りを始められなければ $null（呼び出し側で中止する）．
    param([string]$AnswerDir)
    try {
        $watcher = New-Object IO.FileSystemWatcher
        $watcher.Path = $AnswerDir
        $watcher.IncludeSubdirectories = $true
        $watcher.InternalBufferSize = 65536
        $watcher.NotifyFilter = [IO.NotifyFilters]'FileName, DirectoryName, LastWrite, Size'
        $tag = 'NoSubmissionWatch_' + [guid]::NewGuid().ToString('N')
        foreach ($name in 'Created', 'Changed', 'Renamed', 'Error') {
            [void](Register-ObjectEvent -InputObject $watcher -EventName $name -SourceIdentifier "$tag.$name")
        }
        $watcher.EnableRaisingEvents = $true
        return [pscustomobject]@{ Watcher = $watcher; Tag = $tag }
    } catch {
        Write-Log "解答用フォルダの見張りを始められない: $($_.Exception.Message)"
        return $null
    }
}

function Stop-AnswerFolderWatch {
    # 見張りを止め，見張っている間に起きた出来事のうち，解答らしいファイルにかかわるものを返す．
    # 見張りが追いつかなかった（Error）ときは，確かめられなかったとして Overflow を返す．
    param($Watch)
    $hits = New-Object System.Collections.Generic.List[string]
    $overflow = $false
    if (-not $Watch) { return [pscustomobject]@{ Hits = @(); Overflow = $true } }
    try { $Watch.Watcher.EnableRaisingEvents = $false } catch {}
    Start-Sleep -Milliseconds 300
    foreach ($evt in @(Get-Event | Where-Object { $_.SourceIdentifier -like "$($Watch.Tag).*" })) {
        if ($evt.SourceIdentifier -like '*.Error') { $overflow = $true }
        else {
            $path = [string]$evt.SourceEventArgs.FullPath
            $lower = $path.ToLowerInvariant()
            $isDir = $false
            try { $isDir = [IO.Directory]::Exists($path) } catch {}
            if ($isDir -or $script:AnswerLikeExtensions -contains [IO.Path]::GetExtension($lower) -or $lower -match '\.(py|cpp|c|cc|cxx)\.(txt|text)$') {
                $hits.Add("$($evt.SourceEventArgs.ChangeType): $path")
            }
        }
        Remove-Event -EventIdentifier $evt.EventIdentifier -ErrorAction SilentlyContinue
    }
    foreach ($name in 'Created', 'Changed', 'Renamed', 'Error') { Unregister-Event -SourceIdentifier "$($Watch.Tag).$name" -ErrorAction SilentlyContinue }
    try { $Watch.Watcher.Dispose() } catch {}
    return [pscustomobject]@{ Hits = @($hits); Overflow = $overflow }
}

function Invoke-NoSubmissionExit {
    # 順番：撮影プロセスを特定 → 解答用フォルダの見張りを開始 → 終了開始を記録 → もう一度全体を探す
    #       → 退出の目印 → 撮影の停止を確認 → もう一度全体を探す・見張りの結果を確かめる → 完了を記録 → 完了画面
    # 解答らしいファイルが見つかった・確かめられなかったときは，成功扱いにしない．
    param([string]$FolderName, [string]$AnswerDir, [string]$SessionDir, [string]$StudentId, [string[]]$TargetPaths)

    Set-CaptureStage -Title '試験を終了しています' -Description '撮影を止めています．このまま待ってください．画面は閉じないでください．' -Step 4
    $recordPath = Get-CaptureNoSubmissionPath $FolderName

    $identity = Get-CaptureProcessIdentity -SessionDir $SessionDir -ScriptPaths $TargetPaths
    if ($identity.State -ne 'Running') {
        Write-Log "未提出終了を取りやめ: 撮影プロセスを特定できない / $($identity.State) / $($identity.Reason)"
        Stop-WithError -Title '撮影の状態を確認できません' -Guide 'none' -Detail @($identity.Reason) `
            -Hint @('試験は終了していません．TA が撮影の状態を確認します．')
    }
    $watch = Start-AnswerFolderWatch -AnswerDir $AnswerDir
    if (-not $watch) {
        Stop-WithError -Title '解答用フォルダの中身を確認できません' -Guide 'none' -Detail @('解答用フォルダの見張りを始められない') `
            -Hint @('試験は終了していません．TA が解答用フォルダを確認します．')
    }
    $imageCount = Get-SessionImageCount -SessionDir $SessionDir -StudentId $StudentId

    try {
        Add-CaptureNoSubmissionEvent -FolderName $FolderName -Event 'requested' -Data @{
            reason = 'no_answer_files'; requested_by = 'student'; session_dir = $SessionDir; answer_dir = $AnswerDir
            image_count = $imageCount; capture_pid = $identity.ProcessId; submit_version = $script:ScriptVersion
        }
        Write-Log "未提出終了: 開始 / 学籍番号 $StudentId / 理由 解答ファイルなし（学生の操作） / 撮影画像 $imageCount 枚 / 撮影 PID $($identity.ProcessId) / 記録 $recordPath"
    } catch {
        [void](Stop-AnswerFolderWatch $watch)
        Write-Log "未提出終了: 記録を書けない / $($_.Exception.Message)"
        Stop-WithError -Title '試験の終了を記録できませんでした' -Guide 'none' -Detail @($_.Exception.Message, "記録: $recordPath") `
            -Hint @('試験は終了していません．TA が記録の場所を確認します．')
    }

    # 退出の目印を書く直前に，見張りを続けたまま全体をもう一度探す．
    $last = Find-AnswerLikeFiles -Root $AnswerDir
    if (-not $last.Ok -or $last.Files.Count -gt 0) {
        [void](Stop-AnswerFolderWatch $watch)
        $why = $(if (-not $last.Ok) { "解答用フォルダを確認できない: $($last.Error)" } else { "解答らしいファイルがある: $($last.Files[0])" })
        try { Add-CaptureNoSubmissionEvent -FolderName $FolderName -Event 'cancelled' -Data @{ why = $why } } catch {}
        Write-Log "未提出終了を取りやめ（目印の直前）: $why"
        if (-not $last.Ok) {
            Show-NoSubmissionScanError -Result ([pscustomobject]@{ Code = 'folder_access_failed'; Reason = $why }) -AnswerDir $AnswerDir
        }
        Set-CaptureStage -Title '試験は終了していません' -Description '解答用フォルダに解答らしいファイルが見つかったため，終了を取りやめました．' -Tone Warning -Step 2
        Write-CaptureStateCallout
        Write-CaptureDetail "取りやめた理由: $why"
        [void](Read-CaptureChoice -Text '' -Choices ([ordered]@{ next = '提出前の確認に戻る' }) -Primary 'next')
        return $false
    }

    # 目印を書く直前に，撮影がまだ「撮影中」であることも確かめる（プロセスが残っていても撮影が止まっていれば終了しない）．
    $liveNow = Get-LiveCaptureStatus $SessionDir
    if (-not $liveNow -or $liveNow.STATE -ne 'RUNNING' -or [int]$liveNow.PID -ne [int]$identity.ProcessId) {
        [void](Stop-AnswerFolderWatch $watch)
        $why = "撮影中であることを確認できない（STATE=$(if ($liveNow) { $liveNow.STATE } else { 'なし' })）"
        try { Add-CaptureNoSubmissionEvent -FolderName $FolderName -Event 'cancelled' -Data @{ why = $why } } catch {}
        Write-Log "未提出終了を取りやめ（目印の直前）: $why"
        Stop-WithError -Title '撮影の状態を確認できません' -Guide 'none' -Detail @($why) `
            -Hint @('試験は終了していません．TA が撮影の状態を確認します．')
    }

    try {
        Set-CaptureExitMarker -FolderName $FolderName -DeleteImages:$false -Reason 'no_submission'
    } catch {
        [void](Stop-AnswerFolderWatch $watch)
        Write-Log "未提出終了: 退出の目印を書けない / $($_.Exception.Message)"
        try { Add-CaptureNoSubmissionEvent -FolderName $FolderName -Event 'cancelled' -Data @{ why = "退出の目印を書けない: $($_.Exception.Message)" } } catch {}
        Stop-WithError -Title '試験の終了を記録できませんでした' -Guide 'none' -Detail @($_.Exception.Message, "記録: $recordPath") `
            -Hint @('試験は終了していません．TA が記録の場所を確認します．')
    }

    $stop = Stop-CaptureSafely -Identity $identity
    Write-Log "未提出終了: 撮影の停止 = $($stop.Stopped) / $($stop.Reason)"
    if (-not $stop.Stopped) {
        [void](Stop-AnswerFolderWatch $watch)
        try { Add-CaptureNoSubmissionEvent -FolderName $FolderName -Event 'stop_failed' -Data @{ capture_pid = $identity.ProcessId; why = $stop.Reason } } catch {}
        Stop-WithError -Title '撮影を止められませんでした' -Guide 'none' `
            -Detail @("撮影のプロセス: PID=$($identity.ProcessId)（$($stop.Reason)）", "記録: $recordPath", "撮影データ: $SessionDir") `
            -Hint @('未提出での終了の記録は残っています．撮影の停止を TA が確認します．', '撮影した画像は消していません．')
    }
    $script:CaptureStopped = $true

    # 撮影が止まったあとで，もう一度全体を探し，見張りの結果も確かめる．
    # 見張りは「完了」を記録したあとの最後の確認まで続ける（確認と記録のあいだの保存も取りこぼさない）．
    $conflict = {
        param($scan, $watched, [string]$when)
        $why = @()
        if (-not $scan.Ok) { $why += "${when}に解答用フォルダを確認できない: $($scan.Error)" }
        if ($scan.Files.Count -gt 0) { $why += "${when}に解答らしいファイルがある: $($scan.Files -join ', ')" }
        if ($watched -and $watched.Hits.Count -gt 0) { $why += "終了処理の間に解答用フォルダで変更があった: $($watched.Hits -join ' ／ ')" }
        if ($watched -and $watched.Overflow) { $why += '解答用フォルダの見張りが追いつかなかった（または見張れていない）' }
        return , $why
    }
    $showConflict = {
        param([string[]]$why)
        try { Add-CaptureNoSubmissionEvent -FolderName $FolderName -Event 'answer_conflict' -Data @{ why = ($why -join ' / ') } } catch {
            Write-Log "未提出終了: 競合の記録を書けない / $($_.Exception.Message)"
        }
        Write-Log "未提出終了: 解答ファイルとの競合 / $($why -join ' / ')"
        Stop-WithError -Title '解答ファイルが見つかりました' -Guide 'none' -Detail @($why + @("記録: $recordPath")) `
            -Hint @('撮影は止まりましたが，未提出での終了は完了していません．', '解答ファイルは消していません．TA が確認し，必要なら 1_start.bat から再開を許可します．')
    }
    $why = & $conflict (Find-AnswerLikeFiles -Root $AnswerDir) $null '停止後'
    if ($why.Count) {
        [void](Stop-AnswerFolderWatch $watch)
        & $showConflict $why
    }

    # 二段階で記録する：finalizing（撮影は止まった・まだ完了ではない）→ 最後の確認 → completed．
    # 途中で止まった（PC が落ちた・画面が閉じられた）ときは finalizing のまま残り，開き直しても完了とは扱わない（TA）．
    $afterCount = Get-SessionImageCount -SessionDir $SessionDir -StudentId $StudentId
    try {
        Add-CaptureNoSubmissionEvent -FolderName $FolderName -Event 'finalizing' -Data @{ image_count = $afterCount; forced_stop = $stop.Forced }
    } catch {
        [void](Stop-AnswerFolderWatch $watch)
        Write-Log "未提出終了: 撮影は止まったが記録を書けない / $($_.Exception.Message)"
        Stop-WithError -Title '終了の記録を保存できませんでした' -Guide 'none' `
            -Detail @($_.Exception.Message, "記録: $recordPath", "撮影データ（消していない）: $SessionDir（$afterCount 枚）") `
            -Hint @('撮影は止まりましたが，未提出での終了は完了と記録されていません．TA が記録を確認します．')
    }
    # 最後の確認：もう一度全体を探し，見張りを止めて結果を確かめる（見張りは終了処理の最初からここまで続けている）．
    # 見つかったら answer_conflict を記録し，完了画面は出さない．
    # （この確認より後に作られたファイルは，退出の操作のあとのものとして扱う．README の「確かめられないこと」）
    $finalScan = Find-AnswerLikeFiles -Root $AnswerDir
    $watched = Stop-AnswerFolderWatch $watch
    $why = & $conflict $finalScan $watched '最後の確認'
    if ($why.Count) { & $showConflict $why }
    try {
        Add-CaptureNoSubmissionEvent -FolderName $FolderName -Event 'completed' -Data @{ image_count = $afterCount; forced_stop = $stop.Forced }
    } catch {
        Write-Log "未提出終了: 撮影は止まったが完了の記録を書けない / $($_.Exception.Message)"
        Stop-WithError -Title '終了の記録を保存できませんでした' -Guide 'none' `
            -Detail @($_.Exception.Message, "記録: $recordPath", "撮影データ（消していない）: $SessionDir（$afterCount 枚）") `
            -Hint @('撮影は止まりましたが，未提出での終了は完了と記録されていません．TA が記録を確認します．')
    }
    Write-Log "未提出終了: 完了 / 学籍番号 $StudentId / 撮影画像 $afterCount 枚（消していない） / 強制停止=$($stop.Forced)"

    Set-CaptureStage -Title '今日の試験は終了です' -Description '操作が終わりました．TAに申告して退出してください．' `
        -Phase '4' -Status '未提出で終了' -Strong -Topic 'no_submission'
    Write-CaptureCallout -Tone Info -Title '補足' -Lines @('Wi-Fi・Bluetoothは教室を出てからONにしてください．')
    Write-CaptureDetail "未提出で終了 / 学籍番号 $StudentId / $(Get-NowText 'yyyy-MM-dd HH:mm:ss')"
    Write-CaptureDetail "撮影データ（消していない）: $SessionDir（$afterCount 枚）"
    Write-CaptureDetail "記録: $recordPath"
    Wait-CaptureClose
    exit 0
}

# =========================================================
# ここから本処理
# =========================================================
$workflowLock = $null
$script:ActiveWorkflowFolder = ''
try {
    Set-CaptureFlow -Name Submit -Step 1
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
    Write-Log "===== submit.ps1 $script:ScriptVersion 開始 ====="

    $baseDir = Join-Path $env:LOCALAPPDATA 'Microsoft\CaptureSystem'
    $todayStr = Get-NowText 'yyyy_MM_dd'
    $monthDay = $todayStr.Substring(5, 2) + $todayStr.Substring(8, 2)
    $secureCapturePath = Join-Path $baseDir 'system_core.ps1'

    Set-CaptureStage -Title '提出の準備をしています' -Description '撮影データと解答用フォルダを確認しています．少し待ってください．'

    # -----------------------------------------------------
    # 当日のキャプチャデータを取得
    # -----------------------------------------------------
    $sessionDirs = @()
    if (Test-Path -LiteralPath $baseDir -PathType Container) {
        $sessionDirs = @(
            Get-ChildItem -LiteralPath $baseDir -Directory -Force |
            Where-Object { $_.Name -match "^([0-9]{8})_($todayStr)$" }
        )
    }

    if ($sessionDirs.Count -eq 0) {
        $script:CaptureStopped = $true
        $script:CaptureStateKnown = $true
        Stop-WithError -SelfFix -Guide '1-1' -Title "今日（$todayStr）の撮影の記録が見つかりません" -Hint @(
            'この画面を閉じて，先に 1_start.bat を開き，撮影を開始（または再開）してください．',
            '撮影を始めていたのにこの表示が出たときは，手を挙げて TA を呼んでください．'
        )
    }

    if ($sessionDirs.Count -gt 1) {
        Stop-WithError -Title '本日の学籍番号フォルダが複数あります．' `
            -Detail @(($sessionDirs | ForEach-Object { $_.Name }) -join ', ') `
            -Hint @('誤提出を防ぐため，TA が確認します．')
    }

    $saveDir = $sessionDirs[0].FullName
    $targetPaths = @($secureCapturePath, (Join-Path $PSScriptRoot 'capture.ps1'))
    $scriptRecordFile = Join-Path $saveDir 'capture_script.txt'
    if (Test-Path -LiteralPath $scriptRecordFile -PathType Leaf) {
        try {
            $recorded = ([string](Get-Content -LiteralPath $scriptRecordFile -Raw)).Trim()
            if ($recorded) { $targetPaths += $recorded }
        } catch {}
    }
    $targetPaths = @($targetPaths | Select-Object -Unique)
    $script:CaptureScriptPaths = $targetPaths          # 撮影プロセスを特定するときに使う（この撮影の script のパス）

    $studentId = $sessionDirs[0].Name.Substring(0, 8)
    $expectedName = "${studentId}_${todayStr}"

    $script:ActiveWorkflowFolder = $expectedName
    $script:ActiveSessionDir = $saveDir
    try {
        $historyDir = Get-WorkflowDirectory $expectedName
        [void](New-Item -Path $historyDir -ItemType Directory -Force -ErrorAction Stop)
        $script:SessionLog = Join-Path $historyDir 'submit_log.txt'
        $script:FixBackupDir = Join-Path $historyDir 'fix_backups'
        Write-Log "===== submit.ps1 $script:ScriptVersion （学生別の記録） ====="
    } catch {
        Write-Log "学生別の提出ログを用意できません: $($_.Exception.Message)"
    }
    $initialLive = Get-LiveCaptureStatus $saveDir
    $script:CaptureStopped = -not $initialLive
    # 撮影中（RUNNING）を確認できたとき，または撮影のプロセスを確認できないときだけ，エラー画面に撮影の状態を出す．
    $script:CaptureStateKnown = (-not $initialLive) -or ($initialLive.STATE -eq 'RUNNING')
    $script:ActiveWorkflow = Get-CaptureWorkflow $expectedName
    if ([IO.File]::Exists((Get-CaptureResumeMarker $expectedName)) -and -not [IO.File]::Exists((Get-CaptureExitMarker $expectedName))) {
        Stop-WithError -Title 'TA の許可による再開が終わっていません' -Guide 'none' `
            -Detail @("再開中の目印: $(Get-CaptureResumeMarker $expectedName)") `
            -Hint @('撮影の再開を確かめられないまま止まっています．TA と 1_start.bat を開き，もう一度再開を許可してください．')
    }
    if (Test-Path -LiteralPath (Get-CaptureExitMarker $expectedName) -PathType Leaf) {
        if ((Get-CaptureExitReason $expectedName) -eq 'no_submission') {
            $noSubmissionState = '記録を読めない'
            try { $noSubmissionState = [string](Get-CaptureNoSubmissionRecord $expectedName).state } catch { Write-Log "未提出終了の記録を読めない: $($_.Exception.Message)" }
            if ($noSubmissionState -eq 'completed') {
                Stop-WithError -Title '未提出で試験を終了しています' -Guide 'none' `
                    -Detail @("未提出終了の記録: $(Get-CaptureNoSubmissionPath $expectedName)（状態 $noSubmissionState）") `
                    -Hint @('提出や再開には TA の許可が必要です．', 'TA は 1_start.bat から TA 用 USB と PIN で再開を許可できます．')
            }
            # 完了の記録がない（競合・停止の失敗・記録の失敗）：終了したとは扱わない．
            Write-Log "未提出終了が完了していない状態で提出画面が開かれた / 状態 $noSubmissionState"
            $stopHint = $(if ($noSubmissionState -in 'stop_failed', 'requested', '記録を読めない', '') {
                '撮影が止まっていない可能性があります．上部のバーが残っていないか TA が確認します．'
            } else { '撮影は止まっています．' })
            Stop-WithError -Title '未提出での終了が完了していません' -Guide 'none' `
                -Detail @("未提出終了の記録: $(Get-CaptureNoSubmissionPath $expectedName)（状態 $noSubmissionState）") `
                -Hint @("試験の終了は確定していません．$stopHint", 'TA が記録と解答用フォルダを確認し，1_start.bat から再開を許可します．')
        }
        Stop-WithError -Title '退出確定済みです．自分では再提出できません．' `
            -Hint @('再開が必要な場合は TA と 1_start.bat を開いてください．')
    }

    Write-Host "[確認] 学籍番号：$studentId" -ForegroundColor Cyan
    Write-Log "学籍番号: $studentId"

    # -----------------------------------------------------
    # ネットワーク警告状態を確認
    # -----------------------------------------------------
    if (Test-CaptureWarningPending $saveDir) {
        Stop-WithError -Title '試験中の警告状態です．' `
            -Hint @('TA による解除・確認が完了するまで提出できません．')
    }

    # -----------------------------------------------------
    # start.ps1で決定した解答用フォルダを取得（動かされていたら探す）
    # -----------------------------------------------------
    $answerPathFile = Join-Path $saveDir 'answer_dir.txt'

    if (-not (Test-Path -LiteralPath $answerPathFile -PathType Leaf)) {
        Stop-WithError -Title '解答用フォルダの記録がありません．' `
            -Hint @('キャプチャデータは削除しません．')
    }

    $answerDir = ([string](Get-Content -LiteralPath $answerPathFile -Raw)).Trim()
    $problem = Get-AnswerDirProblem -Path $answerDir -ExpectedName $expectedName -BaseDir $baseDir

    if ($problem -eq 'MISSING') {
        Write-Host ''
        Write-Host '[確認] 解答用フォルダが元の場所にありません．探しています...' -ForegroundColor Yellow
        Write-Host "  元の場所: $answerDir" -ForegroundColor DarkGray

        $exactPattern = '^' + [regex]::Escape($expectedName) + '$'
        $found = @(
            Find-AnswerFolders -Roots @(Get-CandidateAnswerRoots) -NamePattern $exactPattern |
            Where-Object {
                -not (Test-SamePath $_ $answerDir) -and
                -not (Get-AnswerDirProblem -Path $_ -ExpectedName $expectedName -BaseDir $baseDir)
            }
        )

        if ($found.Count -eq 1) {
            $label = Get-PlaceLabel $found[0]
            Write-Host ''
            Write-Host '  次の場所で見つかりました：' -NoNewline
            Write-Host " $label " -ForegroundColor Black -BackgroundColor Yellow
            Write-Host "     $($found[0])" -ForegroundColor Yellow
            if (-not (Read-CaptureConfirmation -Text '見つかったフォルダの内容で提出しますか？' -Confirm 'このフォルダを使う' -Back '中止する')) {
                Stop-WithError -Title '解答用フォルダの場所を確認できませんでした．'
            }
            try {
                Add-Content -LiteralPath (Join-Path $saveDir 'answer_moved.log') `
                    -Value "$(Get-NowText 'yyyy-MM-dd HH:mm:ss') submit: $answerDir -> $($found[0])" -Encoding UTF8
            } catch {}
            Write-Log "解答用フォルダの移動を検知: $answerDir -> $($found[0])"
            $answerDir = $found[0]
            try {
                Set-Content -LiteralPath $answerPathFile -Value $answerDir -Encoding UTF8
                Set-Content -LiteralPath (Join-Path $saveDir 'answer_place.txt') -Value $label -Encoding UTF8
            } catch {}
            $problem = ''
        } elseif ($found.Count -gt 1) {
            Stop-WithError -Title '同じ名前の解答用フォルダが複数あります．' `
                -Detail @($found) `
                -Hint @('どれを提出するか TA と確認します．自分では動かさないでください．')
        } else {
            Stop-WithError -Title '解答用フォルダが見つかりません．' `
                -Detail @("元の場所: $answerDir") `
                -Hint @('自分で戻したり作り直したりせず，TA を呼んでください．')
        }
    } elseif ($problem) {
        Stop-WithError -Title '解答用フォルダの場所を確認できません．' `
            -Detail @($problem, $answerDir) `
            -Hint @('別の場所にZIPを勝手に保存しません．')
    }

    $script:ActiveAnswerDir = $answerDir
    $placeLabel = Get-PlaceLabel $answerDir
    Write-Log "解答用フォルダ: $answerDir"

    # -----------------------------------------------------
    # 提出前チェック（まだキャプチャは止めない）
    #   USB の照合後は同じ画面で退出・再提出を選ぶ．
    # -----------------------------------------------------
    if ($script:ActiveWorkflow.resubmission -and $script:ActiveWorkflow.resubmission.old_zips) {
        Assert-CaptureReadyForSubmission $saveDir
        Remove-PreviousSubmissionZips -FolderName $expectedName -AnswerDir $answerDir
    }

    while ($true) {
        if (Test-CaptureSubmissionMenu $script:ActiveWorkflow) {
            $action = Read-AfterSubmissionAction -FolderName $expectedName -SessionDir $saveDir -AnswerDir $answerDir
            if ($action -eq 'exit') { Wait-CaptureClose -KeepForTa:$script:ExitUnconfirmed; exit 0 }
            if ($action -eq 'resume') { exit 4 } # 解答用フォルダを開いたので，バッチをそのまま閉じる．
            if ($action -eq 'start') { exit 5 }  # 撮影が止まっている場合は起動処理に引き継ぐ．
            if ($action -eq 'copy') {
                $pending = $script:ActiveWorkflow.pending
                if (-not $pending) { $pending = $script:ActiveWorkflow.latest }
                $script:ActiveWorkflow.pending = $pending
                Set-CaptureWorkflow -FolderName $expectedName -State $script:ActiveWorkflow
                while (Wait-ForEditorsToClose) {}
                if (-not (Invoke-UsbStep -AnswerDir $answerDir -FolderName $expectedName -ZipName $pending.zip_name `
                    -AllowTaOverride:([bool]$pending.ta_override) -AllowEvidenceOnly:([bool]$pending.evidence_only))) { exit 0 }
                continue
            }
        }
        Assert-CaptureReadyForSubmission $saveDir
        if ((Get-NowText 'yyyy_MM_dd') -ne $todayStr -or (Test-CaptureWarningPending $saveDir)) {
            Stop-WithError -Title '日付または試験中の警告状態が変わりました．' -Hint @('TA に確認してください．')
        }
        $check = $null
        $taOverride = $false
        $evidenceOnly = $false
        :review while ($true) {
            [void](Wait-ForEditorsToClose)
            # 自動修正が途中で止まって残した解答の控えがあれば，どちらの版を提出するか TA が決めるまで進めない．
            try {
                $keptCopies = @(Get-ChildItem -LiteralPath $answerDir -File -Force -ErrorAction Stop |
                    Where-Object { $_.Name -match '^\.incoming_[0-9a-f]{32}\.(bak|undo)$' })
            } catch {
                Stop-WithError -Title '解答用フォルダの中身を確認できません' -Guide '4-6' `
                    -Detail @("解答用フォルダ: $answerDir", $_.Exception.Message) `
                    -Hint @('解答用フォルダを開いているアプリやセキュリティ設定を TA が確認します．')
            }
            # 記録フォルダに移したあとで食い違いが分かった控えの目印（TA が確認して消すまで残る）．
            # ログの用意とは別に場所を求め，確かめられなければ TA の確認で止める．
            $markerDir = "%LOCALAPPDATA%\Microsoft\CaptureSystemSubmissionHistory\$expectedName\fix_backups"   # 表示用（算出に失敗した場合）
            try {
                $markerDir = Join-Path (Get-WorkflowDirectory $expectedName) 'fix_backups'
                $reviewMarker = Join-Path $markerDir 'needs_ta_review.txt'
                if (Test-Path -LiteralPath $reviewMarker -PathType Leaf -ErrorAction Stop) {
                    $keptCopies += @(Get-Item -LiteralPath $reviewMarker -Force -ErrorAction Stop)
                }
            } catch {
                Stop-WithError -Title '自動修正の記録を確認できません' -Guide '4-6' `
                    -Detail @("記録フォルダ: $markerDir", $_.Exception.Message) `
                    -Hint @('TA が記録フォルダを確認します．')
            }
            if ($keptCopies.Count -gt 0) {
                # 目印には，記録フォルダに移した控えの場所が1行ずつ書いてある．その場所も詳細欄に出す．
                $keptDetail = @(foreach ($copy in $keptCopies) {
                    if ($copy.Name -eq 'needs_ta_review.txt') {
                        "目印: $($copy.FullName)"
                        try {
                            foreach ($line in @(Get-Content -LiteralPath $copy.FullName -Encoding UTF8 -ErrorAction Stop)) { "  記録フォルダの控え: $line" }
                        } catch {
                            Write-Log "目印を読めません: $($copy.FullName) / $($_.Exception.Message)"
                            "  目印の中身を読めません（$($_.Exception.Message)）．記録フォルダ（$(Split-Path -Parent $copy.FullName)）の控えを直接確かめるまで，目印は消さないでください．"
                        }
                    } else {
                        "控え: $($copy.FullName)（$($copy.LastWriteTime.ToString('HH:mm:ss'))）"
                    }
                })
                Stop-WithError -Title '自動修正のときに残した解答の控えがあります' -Guide '4-6' `
                    -Detail $keptDetail `
                    -Hint @(
                        'どの内容を提出するか，TA と解答ファイルと控え（場所は「TA・教員向けの詳細」）を見比べて決めてください．',
                        'TA は選んだ内容を正しい名前の解答ファイルに反映して確かめたうえで，解答用フォルダの控えを外に移し，needs_ta_review.txt があれば消して（両方あれば両方），2_submit.bat を開き直してください．'
                    )
            }
            $check = Get-SubmissionCheck -AnswerDir $answerDir -StudentId $studentId -MonthDay $monthDay -SaveDir $saveDir -Deep
            if (Invoke-SubmissionFixes -Issues $check.Issues -StudentId $studentId -MonthDay $monthDay -AnswerDir $answerDir -SessionDir $saveDir) {
                continue
            }

            $ngItems = @($check.Issues | Where-Object { $_.Level -eq 'NG' })
            $noSubmission = $null
            if (@($check.AnswerFiles).Count -eq 0) {
                # 解答ファイルが0個に見えるとき，「本当にない」のか「中を確かめられない」のかを区別する．
                $scan = Find-AnswerLikeFiles -Root $answerDir
                if (-not $scan.Ok) {
                    $code = $(if (-not [IO.Directory]::Exists($answerDir)) { 'folder_missing' } else { 'folder_access_failed' })
                    Show-NoSubmissionScanError -Result ([pscustomobject]@{ Code = $code; Reason = $scan.Error }) -AnswerDir $answerDir
                }
                $noSubmission = Get-NoSubmissionEligibility -FolderName $expectedName -AnswerDir $answerDir -SessionDir $saveDir -Check $check
                if ($noSubmission.Kind -eq 'Error') { Show-NoSubmissionScanError -Result $noSubmission -AnswerDir $answerDir }
            }
            # 「今やること」を先に，結果を色付きの枠で，ファイルの一覧はその下に出す．
            if ($noSubmission -and $noSubmission.Eligible) {
                Set-CaptureStage -Title '解答ファイルがありません' -Tone Warning -Step 2 `
                    -Description '解答用フォルダに解答ファイルが見つかりませんでした．解答を提出する場合は，解答用フォルダにファイルを保存してください．1問も提出せずに試験を終了する場合は，下のボタンを押してください．'
            } elseif ($ngItems.Count -gt 0) {
                Set-CaptureStage -Title '提出前の確認：直す項目があります' -Description '赤い枠の項目を直して保存し，エディタを閉じてから「再確認」を押してください．' -Tone Warning -Step 2 -Action Self
            } else {
                Set-CaptureStage -Title '提出前の確認' -Description '内容を確かめて，よければ右下の「提出する」を押してください．' -Step 2
            }
            # 撮影が止まっていれば，この画面でも気づけるようにする（動いているときは何も出さない）．
            Write-CaptureStateCallout -OnlyProblems
            if (-not ($noSubmission -and $noSubmission.Eligible)) { Show-SubmissionCheck $check }
            if ($ngItems.Count -eq 0) { Write-SubmissionAttempt -FolderName $expectedName }
            Write-Host "学籍番号　$studentId" -ForegroundColor Cyan
            Write-Host "解答用フォルダ　$placeLabel の $expectedName" -ForegroundColor Cyan
            Write-FolderContents $answerDir

            $choices = [ordered]@{ q = '提出をやめる'; o = '解答用フォルダを開く' }
            if ($noSubmission -and $noSubmission.Eligible) {
                # 赤い枠のボタンは左端（主ボタンの「再確認」から離す）．押すと必ず確認画面が出る．
                $choices.noexit = '提出せずに試験を終了する'
            } elseif ($script:DeclinedFixes.Count -gt 0) {
                # 見送った修正案があるときだけ出す（なければ同じ画面の「再確認」と同じ意味になるため）．
                $choices.f = '修正案をもう一度見る'
            }
            if ($script:ActiveWorkflow.latest) { $choices.keep = '再提出せずに退出する' }
            $choices.recheck = '再確認'
            $tones = @{ recheck = 'Primary'; noexit = 'Danger' }
            $primary = 'recheck'
            $instruction = '赤い項目を直してから「再確認」を押してください．'
            if ($noSubmission -and $noSubmission.Eligible) {
                $instruction = '解答を保存したら「再確認」を押してください．'
            }
            if ($ngItems.Count -eq 0) {
                $choices.y = '提出する'
                $tones = @{ recheck = 'Normal'; y = 'Success' }
                $primary = 'y'
                $instruction = '表示された内容で提出しますか？'
            }
            $action = Read-CaptureChoice -Text $instruction -Choices $choices -Primary $primary -Tones $tones -AllowTaShortcut
            switch ($action) {
                'o' { Open-SubmissionFolderForRepair -AnswerDir $answerDir -SessionDir $saveDir }
                'f' { $script:DeclinedFixes = @{} }
                'noexit' {
                    # 戻った・取りやめたときは提出前の確認からやり直す．終了したときはここに戻らない（exit 0）．
                    [void](Confirm-NoSubmissionExit -FolderName $expectedName -AnswerDir $answerDir -SessionDir $saveDir `
                        -StudentId $studentId -MonthDay $monthDay -TargetPaths $targetPaths)
                }
                'keep' { Exit-KeepingSubmission }
                'q' {
                    if (Read-CaptureConfirmation -Text '撮影を続けたまま，この提出操作をやめますか？' -Confirm '提出をやめる' -Back '確認に戻る') {
                        Write-Log '提出前の確認で中止'
                        Set-CaptureStage -Title '提出を中止しました' -Description 'まだ提出していません．提出するときは，もう一度 2_submit.bat を開いてください．' -Guide '4-1'
                        Write-CaptureStateCallout
                        Wait-CaptureClose
                        exit 2
                    }
                }
                'y' {
                    if ($ngItems.Count -eq 0 -and -not (Wait-ForEditorsToClose)) { break review }
                }
                'ta' {
                    $taChoices = [ordered]@{ evidence = '撮影 ZIP を提出' }
                    if ($ngItems.Count -gt 0) {
                        $usbCheck = Get-SubmissionCheck -AnswerDir $answerDir -StudentId $studentId -MonthDay $monthDay -SaveDir '' -AllowTaOverride
                        if (@($usbCheck.Issues | Where-Object { $_.Level -eq 'NG' }).Count -eq 0) {
                            $taChoices.override = 'このまま提出'
                        }
                    }
                    $selected = Read-SubmissionTaAction -Choices $taChoices
                    if ($selected -eq 'override') {
                        Write-SubmissionAttempt -FolderName $expectedName
                        $accept = Read-CaptureConfirmation -Text '回収で再提出になる可能性があります．このまま提出しますか？' -Confirm 'このまま提出する' -Back '確認に戻る' -Caution
                        if ($accept -and -not (Wait-ForEditorsToClose)) {
                            $taOverride = $true
                            Write-Log "TA が承認して提出（確認項目 $($ngItems.Count) 件）"
                            break review
                        }
                    } elseif ($selected -eq 'evidence') {
                        $accept = Read-CaptureConfirmation -Text '解答が0個の場合，回収側では再提出になります．撮影 ZIP の提出に進みますか？' -Confirm '撮影 ZIP を提出する' -Back '確認に戻る' -Caution
                        if ($accept -and -not (Wait-ForEditorsToClose)) {
                            $evidenceOnly = $true
                            Write-Log 'TA が撮影 ZIP の提出を承認'
                            break review
                        }
                    }
                }
            }
        }

        Set-CaptureStage -Title '提出用 ZIP を作成しています' -Description '終わるまで画面を閉じず，解答ファイルも変更しないでください．' -Step 3
        $ngItems = @($check.Issues | Where-Object { $_.Level -eq 'NG' })
        $finalCheck = Get-SubmissionCheck -AnswerDir $answerDir -StudentId $studentId -MonthDay $monthDay -SaveDir '' -AllowTaOverride:$taOverride -AllowEvidenceOnly:$evidenceOnly
        $finalErrors = @($finalCheck.Issues | Where-Object { $_.Level -eq 'NG' })
        if ($finalErrors.Count -gt 0) {
            # 確認画面のあとに解答が変わった（エディタで保存した等）．学生が直せる．
            Stop-WithError -SelfFix -Guide '3-3' -Title '提出前の確認のあとで，解答用フォルダが変わりました' `
                -Items @($finalErrors | ForEach-Object { $_.Text }) `
                -Hint @('上の項目を直して保存し，エディタを閉じてください．', 'この画面を閉じて，もう一度 2_submit.bat を開いてください．')
        }
        $answerFiles = @($finalCheck.AnswerFiles)
        Write-Log "提出前チェック: 解答 $($answerFiles.Count) 件 / NG $($ngItems.Count) 件で提出"

        # -----------------------------------------------------
        # 撮影を続けながら保存済み画像の ZIP を作る．TA 承認の撮影 ZIP モードでは先に撮影を止める．
        # -----------------------------------------------------
        $timestamp = Get-NowText 'yyyy_MM_dd_HHmmss'
        $zipName = "${studentId}_${timestamp}.zip"

        # 一時作業場所は毎回専用フォルダにする（提出ZIP名に乱数は付けない）．
        $tempWorkDir = Join-Path $env:TEMP (
            'CaptureSystemZip_' + [guid]::NewGuid().ToString('N')
        )
        $tempZip = Join-Path $tempWorkDir $zipName

        # 作業用ファイルは .zip にしないため，フォルダ内のZIP数に含まれない．
        $stageZip = Join-Path $answerDir (
            '.incoming_' + [guid]::NewGuid().ToString('N') + '.partial'
        )
        $finalZip = Join-Path $answerDir $zipName

        $zipReady = $false
        $capturedStoppedByTa = $false   # TA 承認の撮影 ZIP で，撮影の停止が成功したか
        $newFinalPlaced = $false
        $errorMessage = ''
        $rollbackErrors = New-Object 'System.Collections.Generic.List[string]'
        $backups = New-Object 'System.Collections.Generic.List[object]'
        $oldZipCount = 0
        $backupDir = Join-Path $env:LOCALAPPDATA (
            "Microsoft\CaptureSystemZipHistory\${studentId}_${todayStr}"
        )

        try {
            $captureStatus = Assert-CaptureReadyForSubmission -SaveDir $saveDir -PassStatus
            $imageNamePattern = '^' + [regex]::Escape($studentId) + '_[0-9]{3,}_[0-9]{6}\.jpg$'
            # 撮影本体が完成名に切り替えた画像だけ，一度だけ列挙する．
            $images = @(
                Get-ChildItem -LiteralPath $saveDir -File -Filter '*.jpg' -Force -ErrorAction Stop |
                Where-Object { $_.Name -match $imageNamePattern -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
                Sort-Object Name
            )
            if ($images.Count -eq 0) {
                throw 'キャプチャ画像が1枚も見つかりません．'
            }

            if ($evidenceOnly) {
                Stop-CaptureProcess -TargetPaths $targetPaths -SessionDir $saveDir
                $capturedStoppedByTa = $true   # 停止処理が最後まで成功した
                $images = @(
                    Get-ChildItem -LiteralPath $saveDir -File -Filter '*.jpg' -Force -ErrorAction Stop |
                    Where-Object { $_.Name -match $imageNamePattern -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
                    Sort-Object Name
                )
            }

            if (Test-CaptureWarningPending $saveDir) {
                throw '試験中の警告状態を検出しました．提出できません．'
            }

            # 2. 元データを専用の一時フォルダへZIP化
            New-Item -ItemType Directory -Path $tempWorkDir -ErrorAction Stop |
                Out-Null

            Write-Host '[処理中] キャプチャデータをZIPに圧縮しています...' -ForegroundColor Cyan

            $answers = @(Get-CaptureAnswerInventory $answerDir)
            New-CaptureSnapshotArchive -ZipPath $tempZip -SessionDir $saveDir -StudentId $studentId `
                -ExamDate $todayStr.Replace('_','-') -Images $images -Answers $answers -CaptureVersion $captureStatus.VERSION

            if (-not (Test-Path -LiteralPath $tempZip -PathType Leaf)) {
                throw 'ZIPファイルを作成できませんでした．'
            }
            if ((Get-Item -LiteralPath $tempZip -ErrorAction Stop).Length -le 0) {
                throw 'ZIPファイルのサイズが0バイトです．'
            }
            if (-not (Test-ZipArchive -ZipPath $tempZip)) {
                throw 'ZIP内のキャプチャ画像を確認できませんでした．'
            }

            # 3. 新しいZIPを仮ファイル名で配置し，コピー結果を検証
            Write-Host '[処理中] 新しいZIPを検証しています...' -ForegroundColor Cyan

            Copy-Item -LiteralPath $tempZip -Destination $stageZip -ErrorAction Stop

            $sourceSize = (Get-Item -LiteralPath $tempZip -ErrorAction Stop).Length
            $stagedSize = (Get-Item -LiteralPath $stageZip -ErrorAction Stop).Length
            if ($sourceSize -ne $stagedSize) {
                throw 'ZIPコピー前後のファイルサイズが一致しません．'
            }

            $sourceHash = (Get-FileHash -LiteralPath $tempZip -Algorithm SHA256 `
                -ErrorAction Stop).Hash
            $stagedHash = (Get-FileHash -LiteralPath $stageZip -Algorithm SHA256 `
                -ErrorAction Stop).Hash
            if ($sourceHash -ne $stagedHash) {
                throw 'ZIPコピー前後のSHA-256が一致しません．'
            }
            if (-not (Test-ZipArchive -ZipPath $stageZip)) {
                throw 'コピー後のZIP内のキャプチャ画像を確認できませんでした．'
            }

            # 4. 既存ZIPをすべて退避先にコピーし，各ファイルのSHA-256を照合
            #    この段階では，古いZIPを提出用フォルダから消さない．
            $oldZips = @(
                Get-ChildItem -LiteralPath $answerDir -Filter '*.zip' `
                    -File -Force -ErrorAction Stop
            )
            $oldZipCount = $oldZips.Count

            if ($oldZipCount -gt 0) {
                Write-Host "[処理中] 以前のZIP ${oldZipCount}個を安全に退避しています..." -ForegroundColor Cyan

                New-Item -ItemType Directory -Path $backupDir -Force `
                    -ErrorAction Stop | Out-Null

                foreach ($oldZip in $oldZips) {
                    $backupPath = Join-Path $backupDir $oldZip.Name
                    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($oldZip.Name)
                    $index = 1
                    while (Test-Path -LiteralPath $backupPath) {
                        $backupPath = Join-Path $backupDir (
                            '{0}_old{1:D2}.zip' -f $baseName, $index
                        )
                        $index++
                    }

                    # 中途半端なバックアップを完成ZIPとして残さない．
                    $pendingBackup = Join-Path $backupDir (
                        '.backup_' + [guid]::NewGuid().ToString('N') + '.partial'
                    )
                    try {
                        Copy-Item -LiteralPath $oldZip.FullName `
                            -Destination $pendingBackup -ErrorAction Stop

                        $oldSize = (Get-Item -LiteralPath $oldZip.FullName `
                            -ErrorAction Stop).Length
                        $backupSize = (Get-Item -LiteralPath $pendingBackup `
                            -ErrorAction Stop).Length
                        if ($oldSize -ne $backupSize) {
                            throw "古いZIPのバックアップサイズが一致しません: $($oldZip.Name)"
                        }

                        $oldHash = (Get-FileHash -LiteralPath $oldZip.FullName `
                            -Algorithm SHA256 -ErrorAction Stop).Hash
                        $backupHash = (Get-FileHash -LiteralPath $pendingBackup `
                            -Algorithm SHA256 -ErrorAction Stop).Hash
                        if ($oldHash -ne $backupHash) {
                            throw "古いZIPのバックアップ検証に失敗しました: $($oldZip.Name)"
                        }

                        Move-Item -LiteralPath $pendingBackup `
                            -Destination $backupPath -ErrorAction Stop

                        $backups.Add([pscustomobject]@{
                            Original = $oldZip.FullName
                            Backup   = $backupPath
                            Hash     = $oldHash
                        })
                    } finally {
                        Remove-Item -LiteralPath $pendingBackup -Force `
                            -ErrorAction SilentlyContinue
                    }
                }
            }

            # 5. 全バックアップの照合が済んだ場合だけ古いZIPを取り除く
            #    以降に失敗した場合は，バックアップから元の位置へ復元する．
            foreach ($oldZip in $oldZips) {
                Remove-Item -LiteralPath $oldZip.FullName `
                    -Force -ErrorAction Stop
            }

            # 6. 仮ZIPを正式なファイル名で公開する
            Move-Item -LiteralPath $stageZip -Destination $finalZip `
                -ErrorAction Stop
            $newFinalPlaced = $true

            $finalHash = (Get-FileHash -LiteralPath $finalZip -Algorithm SHA256 `
                -ErrorAction Stop).Hash
            if ($finalHash -ne $sourceHash) {
                throw '正式配置後のZIPのSHA-256が一致しません．'
            }
            if (-not (Test-ZipArchive -ZipPath $finalZip)) {
                throw '正式配置後のZIP内のキャプチャ画像を確認できませんでした．'
            }

            # 隠しZIPも含めて，提出用フォルダにZIPが1つだけあることを確認
            $remainingZips = @(
                Get-ChildItem -LiteralPath $answerDir -Filter '*.zip' `
                    -File -Force -ErrorAction Stop
            )
            if ($remainingZips.Count -ne 1 -or
                $remainingZips[0].FullName -ne $finalZip) {
                throw '提出用フォルダ内のZIPが1つになっていません．'
            }

            if ((Get-NowText 'yyyy_MM_dd') -ne $todayStr -or (Test-CaptureWarningPending $saveDir)) {
                throw 'ZIP の作成中に日付または警告状態が変わりました．'
            }
            $script:ActiveWorkflow.pending = [pscustomobject]@{
                zip_name = $zipName
                sha256 = $finalHash.ToLowerInvariant()
                ta_override = $taOverride
                evidence_only = $evidenceOnly
            }
            Set-CaptureWorkflow -FolderName $expectedName -State $script:ActiveWorkflow
            $zipReady = $true
            if ($oldZipCount -gt 0) {
                Write-Host '[OK] 古いZIPを検証済みのバックアップへ退避しました．' -ForegroundColor Green
                Write-Log "古いZIPの退避先: $backupDir"
            }
            Write-Host '[OK] 提出用フォルダ内のZIPは最新の1つだけです．' -ForegroundColor Green

        } catch {
            $errorMessage = $_.Exception.Message

            # 7. 失敗時ロールバック
            #    新しく公開したZIPだけを消し，古いZIPを退避先から復元する．
            if ($newFinalPlaced) {
                try {
                    Remove-Item -LiteralPath $finalZip -Force -ErrorAction Stop
                } catch {
                    $rollbackErrors.Add(
                        "新しいZIPを取り除けません: $($_.Exception.Message)"
                    )
                }
            }

            foreach ($entry in $backups) {
                try {
                    if (-not (Test-Path -LiteralPath $entry.Original -PathType Leaf)) {
                        Copy-Item -LiteralPath $entry.Backup `
                            -Destination $entry.Original -ErrorAction Stop
                    }

                    $restoredHash = (Get-FileHash -LiteralPath $entry.Original `
                        -Algorithm SHA256 -ErrorAction Stop).Hash
                    if ($restoredHash -ne $entry.Hash) {
                        throw "復元したZIPのSHA-256が一致しません: $($entry.Original)"
                    }
                } catch {
                    $rollbackErrors.Add(
                        "古いZIPを復元できません: $($entry.Original) / $($_.Exception.Message)"
                    )
                }
            }

        } finally {
            # 使いかけの仮ファイルを提出フォルダに残さない．
            Remove-Item -LiteralPath $stageZip -Force -ErrorAction SilentlyContinue

            # 成功した場合だけ一時ZIPと作業フォルダを削除．
            # 失敗時には診断・手動復旧用に残す．
            if ($zipReady) {
                Remove-Item -LiteralPath $tempWorkDir -Recurse -Force `
                    -ErrorAction SilentlyContinue
            }
        }

        # -----------------------------------------------------
        # 失敗時：元キャプチャデータを保持する
        # -----------------------------------------------------
        if (-not $zipReady) {
            # 学生には「データは無事」「TA を呼ぶ」だけを見せ，パスや原因は詳細欄とログに残す．
            $tempKept = Test-Path -LiteralPath $tempZip -PathType Leaf
            Write-Log ("ZIP失敗: $errorMessage / 撮影データ: $saveDir / 一時ZIP: $(if ($tempKept) { $tempZip } else { 'なし' })" +
                " / 退避: $(if ($backups.Count) { $backupDir } else { 'なし' }) / 復元エラー: $(@($rollbackErrors) -join ' / ')")
            Set-CaptureStage -Title '提出用 ZIP を作れませんでした' -Description '手を挙げて TA を呼び，この画面を見せてください．画面は閉じずにそのままにしてください．' -Tone Error -Step 3
            # 撮影の状態は，いまの状態を確かめてから伝える（ZIP 作成中に撮影が止まった場合を見落とさない）．
            $keptLines = @('撮影した画像は消していません．', (Get-CaptureStateLine -SaveDir $saveDir -StoppedByTa:$capturedStoppedByTa -Context 'ZIP失敗時'))
            Write-CaptureCallout -Tone Success -Title '撮影データは無事です' -Lines $keptLines
            if ($rollbackErrors.Count -gt 0) {
                Write-CaptureCallout -Tone Error -Title '前回の提出 ZIP を元の場所に戻せませんでした' -Lines @('検証済みの控えは残っています．TA が詳細を確認します．')
            } elseif ($backups.Count -gt 0) {
                Write-CaptureCallout -Tone Info -Lines @('前回の提出 ZIP は元の場所に戻しました．')
            }
            Write-CaptureDetail "原因: $errorMessage"
            Write-CaptureDetail "撮影データ: $saveDir"
            if ($tempKept) { Write-CaptureDetail "作成途中の一時 ZIP（残しています）: $tempZip" }
            if ($backups.Count -gt 0) { Write-CaptureDetail "前回の ZIP の検証済みの控え: $backupDir" }
            foreach ($detail in $rollbackErrors) { Write-CaptureDetail "復元エラー: $detail" }
            Write-CaptureDetail "提出ログ　$script:TempLog"
            if ($script:SessionLog) { Write-CaptureDetail "提出ログ（学生別）　$script:SessionLog" }
            Wait-CaptureClose -KeepForTa
            exit 1
        }


        Write-Log "ZIP作成: $finalZip / 保存済みの撮影画像 $($images.Count) 枚"
        $answerFilesAfter = @(Get-AnswerFiles $answerDir)
        $zipLines = @("解答用フォルダ（$placeLabel）： ZIP 1個 ／ 解答ファイル $($answerFilesAfter.Count)個")
        $zipLines += (Get-CaptureStateLine -SaveDir $saveDir -StoppedByTa:$capturedStoppedByTa -Context 'ZIP作成後')
        $zipLines += 'USB の確認が終わるまで，解答ファイルを変更しないでください．'
        # 次の USB 待ちの画面に表示する（ここで表示してもすぐ画面が切り替わるため）．
        $script:ZipCreatedNote = $zipLines
        $script:ZipCreatedDetail = $script:LastCaptureStateDetail

        if (-not (Invoke-UsbStep -AnswerDir $answerDir -FolderName $expectedName -ZipName $zipName `
            -AllowTaOverride:$taOverride -AllowEvidenceOnly:$evidenceOnly)) { exit 0 }
    }

} catch {
    $pos = ''
    try { $pos = $_.InvocationInfo.PositionMessage } catch {}
    Stop-WithError -Title '予期しないエラーが発生しました．' `
        -Detail @($_.Exception.Message, $pos)
} finally {
    if ($workflowLock) { $workflowLock.Dispose() }
}
