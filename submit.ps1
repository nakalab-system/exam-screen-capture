#requires -Version 5.1
# =========================================================
# 提出（2_submit.bat から呼ばれる）
#   版: 2026.12.02i
#   1. 提出前チェック（ここではまだキャプチャを止めない）
#      回収システム (ExamSystem の checker/main.py・signature.py・usb_watcher.py) で
#      「再提出」になる項目を先に調べ，直せるものはその場で直す
#   2. キャプチャ停止 → 提出用ZIPを回答用フォルダへ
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

$script:ScriptVersion = '2026.12.02k'

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Write-Host ''
    Write-Host '==================================================' -ForegroundColor Red
    Write-Host '[提出できません] PowerShell が制限モードになっています．' -ForegroundColor Red
    Write-Host "  LanguageMode = $($ExecutionContext.SessionState.LanguageMode)" -ForegroundColor Yellow
    Write-Host 'この画面を閉じずに，手を挙げて TA を呼んでください．' -ForegroundColor Yellow
    Write-Host '==================================================' -ForegroundColor Red
    exit 1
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
$script:CaptureStopped = $false
$script:SubmissionHistoryRoot = Join-Path $env:LOCALAPPDATA 'Microsoft\CaptureSystemSubmissionHistory'

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-NowText 'yyyy-MM-dd HH:mm:ss'), $Message
    try {
        Add-Content -LiteralPath $script:TempLog -Value $line -Encoding UTF8
    } catch {}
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

function Read-YesNo {
    param([string]$Prompt)
    while ($true) {
        $answer = (ConvertTo-HalfWidth (Read-Host $Prompt)).ToLowerInvariant()
        if (@('y', 'yes', 'はい') -contains $answer) { return $true }
        if (@('n', 'no', 'いいえ', 'ん') -contains $answer) { return $false }
        Write-Host '  Y か N を入力して Enter キーを押してください．' -ForegroundColor Yellow
    }
}

function Wait-ForEditorsToClose {
    # 同じ Windows セッションのエディタを調べる．Jupyter はウィンドウがないこともある．
    $editorNames = @{
        'Code'            = 'Visual Studio Code'
        'Code - Insiders' = 'Visual Studio Code Insiders'
        'devenv'          = 'Visual Studio'
        'notepad'         = 'メモ帳'
        'notepad++'       = 'Notepad++'
        'pythonw'         = 'IDLE / Python'
    }
    $sessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
    $waited = $false
    while ($true) {
        $openEditors = @(
            Get-Process -ErrorAction Stop | ForEach-Object {
                $processName = $_.ProcessName
                if ($editorNames.ContainsKey($processName) -or $processName -like 'jupyter*') {
                    if ($_.SessionId -eq $sessionId) {
                        if ($processName -like 'jupyter*') { 'Jupyter' }
                        else { $editorNames[$processName] }
                    }
                }
            } | Sort-Object -Unique
        )
        if ($openEditors.Count -eq 0) { return $waited }

        $waited = $true
        $names = $openEditors -join '、'
        Write-Host "  エディタが開いています（$names）．保存してから閉じて，Enter を押してください．" -ForegroundColor Yellow
        $answer = ConvertTo-HalfWidth (Read-Host '  （Q: 提出をやめる）')
        if ($answer -eq 'q') {
            Write-Log 'エディタを閉じる待機中に提出を中止'
            Write-Host '  提出をやめました．' -ForegroundColor Green
            if ($script:CaptureStopped) { exit 3 }
            exit 2
        }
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
        Write-Host "  この PC では $attempt 回目の提出です（2 回目以降は 1 回につき 5% 減点．最後の提出を採点）" -ForegroundColor Cyan
    } catch {
        Write-Log "提出回数の確認に失敗: $($_.Exception.Message)"
        Write-Host '  この PC の提出回数を確認できませんでした．' -ForegroundColor Yellow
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
    } catch {
        Write-Log "提出回数の記録に失敗: $($_.Exception.Message)"
        Write-Host '  この PC の提出回数を記録できませんでした．TA に伝えてください．' -ForegroundColor Yellow
    }
}

function Assert-CaptureReadyForSubmission {
    param([string]$SaveDir)
    $path = Join-Path $SaveDir 'capture_status.txt'
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        $state = Get-Content -LiteralPath $path -ErrorAction Stop |
            Where-Object { $_ -match '^STATE=' } | Select-Object -First 1
        if ($state -in @('STATE=STARTING', 'STATE=NEEDS_TA', 'STATE=FATAL')) {
            Stop-WithError -Title 'キャプチャの開始を確認できていません．' `
                -Hint @('1_start.bat の表示を確認し，TA の案内を受けてください．')
        }
    }
}

function Write-ResubmitGuide {
    # 再提出のしかた（キャプチャの再起動が必要なことを必ず伝える）
    Write-Host ''
    Write-Host '  【提出した後に直したくなったら（再提出）】' -ForegroundColor Cyan
    Write-Host '    1. まず 1_start.bat を実行して，キャプチャを再開する（同じ学籍番号）' -ForegroundColor Cyan
    Write-Host '    2. 回答用フォルダのファイルを直して保存する' -ForegroundColor Cyan
    Write-Host '    3. 2_submit.bat を実行 → 新しい空の USB で提出' -ForegroundColor Cyan
    Write-Host '    ※ キャプチャを止めたままファイルだけ直して出すのは不可' -ForegroundColor Yellow
}

function Stop-WithError {
    param(
        [string]$Title,
        [string[]]$Detail = @(),
        [string[]]$Hint = @()
    )
    Write-Log "FATAL: $Title / $($Detail -join ' / ')"

    Write-Host ''
    Write-Host '==================================================' -ForegroundColor Red
    Write-Host "[提出できません] $Title" -ForegroundColor Red
    Write-Host '==================================================' -ForegroundColor Red
    foreach ($d in $Detail) {
        if ($d) { Write-Host "  $d" -ForegroundColor Yellow }
    }
    foreach ($h in $Hint) {
        if ($h) { Write-Host "  $h" -ForegroundColor Yellow }
    }
    Write-Host ''
    if ($script:CaptureStopped) {
        Write-Host '  キャプチャは止まっています．データは消していません．' -ForegroundColor Yellow
    } else {
        Write-Host '  キャプチャはまだ止めていません（撮影は続いています）．' -ForegroundColor Green
    }
    Write-Host '  この画面を閉じずに，手を挙げて TA を呼んでください．' -ForegroundColor Cyan
    Write-Host "  （TA用）ログ: $script:TempLog" -ForegroundColor DarkGray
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
    # 回答用フォルダとして使えるか．使えなければ理由を返す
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

function Test-TaStopApproval {
    param([System.Security.SecureString]$Pin)

    if ($null -eq $Pin -or $Pin.Length -eq 0) { return $false }
    # capture.ps1 の簡易モード承認と同じ TA 用証明書を確認する．
    $target = '78B8D5AB594E14DEA918FB22BC126953D26407AC'
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Pin)
    try {
        $password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        foreach ($drive in [IO.DriveInfo]::GetDrives()) {
            try {
                if ($drive.DriveType -ne 'Removable' -or -not $drive.IsReady) { continue }
                $root = $drive.RootDirectory.FullName
                $pfx = Join-Path $root 'ta_unlock.pfx'
                if (-not (Test-Path -LiteralPath (Join-Path $root 'TA_unlock.key') -PathType Leaf) -or
                    -not (Test-Path -LiteralPath $pfx -PathType Leaf)) { continue }
                $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($pfx, $password)
                try {
                    if ($cert.HasPrivateKey -and $cert.Thumbprint -eq $target) { return $true }
                } finally {
                    $cert.Dispose()
                }
            } catch {
                continue
            }
        }
        return $false
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
    }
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

function Request-TaEvidenceSubmission {
    Write-Host '  撮影 ZIP の提出には TA の承認が必要です．解答が0個の場合，回収側では再提出扱いになります．' -ForegroundColor Yellow
    if (Read-YesNo '  TA：撮影 ZIP を USB に提出することを承認しますか？ (Y/N)') {
        Write-Host '  TA 用 USB を挿してください．'
        $pin = Read-Host '  TA 用 PIN（入力は表示されません）' -AsSecureString
        try {
            if (-not (Test-TaStopApproval -Pin $pin)) {
                Write-Log '撮影 ZIP 提出：TA 承認を確認できませんでした'
                Write-Host '  TA 用 USB と PIN を確認できませんでした．撮影は続いています．' -ForegroundColor Yellow
                return $false
            }
        } finally {
            if ($pin) { $pin.Dispose() }
        }
        Write-Log '撮影 ZIP 提出：TA 承認を確認しました'
        return $true
    }
    return $false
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
    # 回答用フォルダ直下の解答ファイル（回収側が「コード」として数えるもの）
    param([string]$Dir)
    @(Get-ChildItem -LiteralPath $Dir -File -Force -ErrorAction SilentlyContinue |
        Where-Object { (Test-IsAnswerExt $_.Extension) -and -not (Test-IsOsJunk $_.Name $false) } |
        Sort-Object Name)
}

function Read-TextFileInfo {
    # signature.py の read_source と同じ：UTF-8 → だめなら CP932．書き戻せるよう文字コード・改行も覚える
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $bom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $kind = 'utf8'
    try {
        $strict = New-Object System.Text.UTF8Encoding($false, $true)
        $text = $strict.GetString($bytes)
        if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
    } catch {
        $kind = 'cp932'
        $text = [System.Text.Encoding]::GetEncoding(932).GetString($bytes)
    }
    $nl = "`n"
    if ($text.Contains("`r`n")) { $nl = "`r`n" }
    return [pscustomobject]@{ Text = $text; Kind = $kind; Bom = $bom; Newline = $nl }
}

function Write-TextFileLike {
    # 元と同じ文字コード（BOM の有無も）・改行で書き戻す
    param([string]$Path, [string]$Text, $Info)
    if ($Info.Kind -eq 'utf8') {
        $enc = New-Object System.Text.UTF8Encoding($Info.Bom)
    } else {
        $enc = [System.Text.Encoding]::GetEncoding(932)
    }
    [System.IO.File]::WriteAllText($Path, $Text, $enc)
}

function Read-SourceText {
    param([string]$Path)
    return (Read-TextFileInfo $Path).Text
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
        IdMismatch = ''; NeedId = $false; NeedName = $false; NeedDate = $false; NeedProblem = $false
        ProblemNo = $no; Items = @(); IsNg = $false
    }

    # 学籍番号・氏名（回収側 signature.py と同じ判定）
    if ($null -eq $sidV -or (Test-SignaturePlaceholder $sidV)) {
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
    # 同じ回答用フォルダのほかの解答ファイルから，科目名・試験名を借りる（署名を丸ごと足すとき用）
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

    $info = Read-TextFileInfo $Path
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
    # 戻り値: @{ Name = 直した名前 or ''; Reasons = @(); NeedNumber = $bool; IsCopy = $bool }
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

    $sid = ''; $date = ''; $num = ''
    if ($s -match '^([0-9X]{5}X{3})_*([0-9]{4}|MMDD)?_*([0-9]{1,2})$') {
        # 配布された初期コードの名前のまま（2X238XXX_1203_01 など）
        $placeholder = $Matches[1]
        $num = $Matches[3]
        $proposed = '{0}_{1}_{2:D2}{3}' -f $StudentId, $MonthDay, [int]$num, $ext
        return @{ Name = $proposed; Reasons = @("配布されたときの名前（$placeholder）のまま"); NeedNumber = $false; IsCopy = $false }
    }
    if ($s -match '^([0-9]{8})_*([0-9]{4})_*([0-9]{1,2})$') {
        $sid = $Matches[1]; $date = $Matches[2]; $num = $Matches[3]
    } elseif ($s -match '^([0-9]{8})_*([0-9]{1,2})$') {
        $sid = $Matches[1]; $num = $Matches[2]
        $reasons += '月日がない'
    } else {
        return @{ Name = ''; Reasons = @('学籍番号_月日_問題番号 の形ではない'); NeedNumber = $true; IsCopy = $isCopy }
    }

    if ($sid -ne $StudentId) { $reasons += "学籍番号が違う（$sid）" }
    if ($date -and $date -ne $MonthDay) { $reasons += "月日が違う（$date）" }
    if ($num.Length -eq 1) { $reasons += '問題番号が1桁' }
    if ($reasons.Count -eq 0) { $reasons += '_ の位置が違う' }

    $proposed = '{0}_{1}_{2:D2}{3}' -f $StudentId, $MonthDay, [int]$num, $ext
    return @{ Name = $proposed; Reasons = $reasons; NeedNumber = $false; IsCopy = $isCopy }
}

function Get-SubmissionCheck {
    # 回答用フォルダを，回収システムと同じ基準で調べる
    #   NG  : 回収で「再提出」になるもの（checker/main.py・usb_watcher.py）
    #   WARN: 回収でも黄色の警告になるもの（signature.py の「署名がありません」）
    #   回収が見ていない項目は調べない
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
        Add-Issue 'NG' "解答ファイル（$($AnswerExts -join ' / ')）が回答用フォルダの直下に1つもありません"
    }

    # --- 解答ファイルの名前（回収: コードファイル名不正・日付不一致・学籍番号の食い違い）
    foreach ($f in $answerFiles) {
        if ($f.Name -match $okPattern) { continue }
        $p = Get-ProposedName -File $f -StudentId $StudentId -MonthDay $MonthDay
        if ($p.NeedNumber) {
            Add-Issue 'NG' "「$($f.Name)」の名前が決まりと違います（学籍番号_月日_問題番号$($f.Extension.ToLowerInvariant())）" `
                ([pscustomobject]@{ Kind = 'ask'; Source = $f.FullName; Target = ''; Label = "$($f.Name) → 問題番号を聞いて直す" }) -TaReview
            continue
        }
        $key = $p.Name.ToLowerInvariant()
        $why = ($p.Reasons -join '・')
        if ($existingNames.ContainsKey($key) -or $planned.ContainsKey($key)) {
            if ($p.IsCopy) {
                Add-Issue 'NG' "「$($f.Name)」はコピーでできたファイルです．同じ問題の $($p.Name) があるので，要らない方を回答用フォルダから出してください" -TaReview
            } else {
                Add-Issue 'NG' "「$($f.Name)」の名前が決まりと違います（$why）．直すと $($p.Name) になりますが，同じ名前のファイルがすでにあります" -TaReview
            }
        } else {
            $planned[$key] = $true
            Add-Issue 'NG' "「$($f.Name)」の名前が決まりと違います（$why）" `
                ([pscustomobject]@{ Kind = 'rename'; Source = $f.FullName; Target = (Join-Path $AnswerDir $p.Name); Label = "$($f.Name) → $($p.Name)" }) -TaReview
        }
    }

    # --- 署名（signature.py と同じ）------------------------------------------------
    #     学籍番号の食い違い → 再提出（id_mismatch: reject）／ 学籍番号・氏名の未記入 → 警告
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
                Add-Issue 'NG' "「$($f.Name)」の署名：$($items -join '・')" $sigFix -TaReview
            } else {
                Add-Issue 'WARN' "「$($f.Name)」の署名：$($items -join '・') → 減点になります" $sigFix
            }
        } catch {
            Write-Log "署名の確認に失敗: $($f.Name) $($_.Exception.Message)"
        }
    }

    # --- リンク・大きさ・ファイル数（usb_watcher の inspect_submission） ----------
    try {
        $all = @(Get-ChildItem -LiteralPath $AnswerDir -Recurse -Force -ErrorAction SilentlyContinue |
            Where-Object { -not (Test-IsOsJunk $_.Name $_.PSIsContainer) })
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
            Add-Issue 'NG' ("提出が大きすぎます（約 {0:N0} MB，上限 $MaxSubmissionMB MB）．要らないファイルを回答用フォルダから出してください" -f ($bytes / 1MB))
        }
        if (($files.Count + 1) -gt $MaxSubmissionFiles) {
            Add-Issue 'NG' "ファイルが多すぎます（$($files.Count) 個，上限 $MaxSubmissionFiles 個）．要らないファイルを回答用フォルダから出してください"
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
        $outDir = Join-Path (Split-Path -Parent $AnswerDir) "提出しないもの_$StudentId"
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
                            Label = "ZIP「$($f.Name)」の中の $($codeEntries.Count) 個のファイルを回答用フォルダへ取り出す" })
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
                $kind = '回答用フォルダの中にもう1つ入れたフォルダ'
            } elseif (@('__pycache__', '.vscode', '.idea', '.vs', '.git') -contains $d.Name.ToLowerInvariant()) {
                $kind = 'エディタや Python が作るフォルダ'
            }

            # 中にある自分のコード（作ったものだけ．自動で作られるものは見ない）
            $dRoot = Normalize-Path $d.FullName
            $cands = @(Get-ChildItem -LiteralPath $d.FullName -File -Recurse -Depth 4 -Force -ErrorAction SilentlyContinue |
                Where-Object {
                    if (-not (Test-IsAnswerExt $_.Extension) -or (Test-IsOsJunk $_.Name $false)) { return $false }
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
                    } elseif ($c.LastWriteTime -gt (Get-Item -LiteralPath $topPath).LastWriteTime.AddSeconds(2)) {
                        Add-Issue 'WARN' "フォルダの中の「$rel」（$(Format-Time $c.LastWriteTime) 保存）の方が，直下の $($c.Name) より新しくて中身が違います" `
                            ([pscustomobject]@{ Kind = 'overwrite'; Source = $c.FullName; Target = $topPath; Label = "直下の $($c.Name) を，フォルダの中の新しい版で上書き" })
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

        # --- 関係ないもの → まとめて回答用フォルダの外へ ---------------------------
        foreach ($u in $unrelated) {
            $moveOut += [pscustomobject]@{ Item = $u; Text = "「$($u.Name)」" }
        }
        if ($moveOut.Count -gt 0) {
            Add-Issue 'WARN' ("提出に要らないものが入っています：" + (@($moveOut | ForEach-Object { $_.Text }) -join '，') +
                "（提出するのは 解答ファイル と ZIP だけ）") `
                ([pscustomobject]@{ Kind = 'move-out'; Sources = @($moveOut | ForEach-Object { $_.Item.FullName }); Target = $outDir
                    Label = "これらを回答用フォルダの外の「$(Split-Path -Leaf $outDir)」フォルダへ移す（消さない）" })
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

        # --- 回答用フォルダの外：入れ忘れ・新しい版 -----------------------------------
        try {
            $strays = @(Find-StrayAnswerFiles -StudentId $StudentId -MonthDay $MonthDay -AnswerDir $AnswerDir |
                Where-Object { -not (Test-IsUnderPath $_.File.FullName $outDir) })
            foreach ($g in ($strays | Group-Object { $_.File.Name.ToLowerInvariant() })) {
                $newest = $g.Group | Sort-Object { $_.File.LastWriteTime } -Descending | Select-Object -First 1
                $f = $newest.File
                $key = $f.Name.ToLowerInvariant()
                if ($newest.Kind -eq 'missing') {
                    if ($planned.ContainsKey($key)) { continue }
                    $planned[$key] = $true
                    Add-Issue $causeLevel "回答用フォルダに入っていない解答ファイルが別の場所にあります：$($f.FullName)（$(Format-Time $f.LastWriteTime) 保存）" `
                        ([pscustomobject]@{ Kind = 'copy'; Source = $f.FullName; Target = (Join-Path $AnswerDir $f.Name); Label = "$($f.Name) を回答用フォルダへコピー" })
                } else {
                    Add-Issue 'WARN' ("回答用フォルダの $($f.Name)（$(Format-Time $newest.InAnswer.LastWriteTime) 保存）より新しい版が別の場所にあります：" +
                        "$($f.FullName)（$(Format-Time $f.LastWriteTime) 保存）") `
                        ([pscustomobject]@{ Kind = 'overwrite'; Source = $f.FullName; Target = $newest.InAnswer.FullName; Label = "回答用フォルダの $($f.Name) を，新しい版で上書き" })
                }
            }
        } catch {
            Write-Log "別の場所の検索に失敗: $($_.Exception.Message)"
        }
    }

    return [pscustomobject]@{
        AnswerFiles = $answerFiles
        Issues      = @($issues)
    }
}

function Find-StrayAnswerFiles {
    # 回答用フォルダの外にある「学籍番号_月日_*.拡張子」を探して，
    # 回答用フォルダに無いもの／より新しいものを返す
    param(
        [string]$StudentId,
        [string]$MonthDay,
        [string]$AnswerDir
    )

    $roots = @(
        [Environment]::GetFolderPath('Desktop'),
        (Join-Path $env:USERPROFILE 'Desktop'),
        (Get-DownloadsPath),
        [Environment]::GetFolderPath('MyDocuments'),
        (Join-Path $env:USERPROFILE 'source\repos')
    ) | Where-Object { $_ } | Select-Object -Unique

    $result = @()
    $seen = @{}
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
        foreach ($ext in $AnswerExts) {
            $files = @(Get-ChildItem -LiteralPath $root -Recurse -Depth 4 -File -Force `
                -Filter "${StudentId}_${MonthDay}_*$ext" -ErrorAction SilentlyContinue)
            foreach ($f in $files) {
                if ($seen.ContainsKey($f.FullName)) { continue }
                $seen[$f.FullName] = $true
                if (Test-SamePath (Split-Path -Parent $f.FullName) $AnswerDir) { continue }
                if (Test-IsUnderPath $f.FullName $AnswerDir) { continue }
                if ($f.Name -notmatch ('^' + $StudentId + '_' + $MonthDay + '_[0-9]{2}' + [regex]::Escape($ext) + '$')) { continue }

                $inAnswer = Join-Path $AnswerDir $f.Name
                if (-not (Test-Path -LiteralPath $inAnswer -PathType Leaf)) {
                    $result += [pscustomobject]@{ Kind = 'missing'; File = $f; InAnswer = $null }
                    continue
                }
                $target = Get-Item -LiteralPath $inAnswer -Force
                if ($f.LastWriteTime -gt $target.LastWriteTime.AddSeconds(2)) {
                    $same = $false
                    try {
                        $same = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash -eq
                                (Get-FileHash -LiteralPath $inAnswer -Algorithm SHA256).Hash
                    } catch {}
                    if (-not $same) {
                        $result += [pscustomobject]@{ Kind = 'newer'; File = $f; InAnswer = $target }
                    }
                }
            }
        }
    }
    $result
}

function Show-SubmissionCheck {
    param($Check)
    $ng = @($Check.Issues | Where-Object { $_.Level -eq 'NG' })
    $warn = @($Check.Issues | Where-Object { $_.Level -eq 'WARN' })
    $info = @($Check.Issues | Where-Object { $_.Level -eq 'INFO' })

    if ($ng.Count -gt 0) {
        Write-Host ''
        Write-Host '  ■ このままだと回収ではじかれます（再提出になります）' -ForegroundColor Red
        $i = 1
        foreach ($it in $ng) {
            Write-Host "    $i. $($it.Text)" -ForegroundColor Red
            $i++
        }
    }
    if ($warn.Count -gt 0) {
        Write-Host ''
        Write-Host '  ■ 注意（確認してください）' -ForegroundColor Yellow
        $i = 1
        foreach ($it in $warn) {
            Write-Host "    $i. $($it.Text)" -ForegroundColor Yellow
            $i++
        }
    }
    foreach ($it in $info) {
        Write-Host "  ・$($it.Text)" -ForegroundColor DarkGray
    }
    if ($ng.Count -eq 0 -and $warn.Count -eq 0) {
        Write-Host ''
        Write-Host '  ○ 回収ではじかれる項目は見つかりませんでした．' -ForegroundColor Green
    }
}

$script:DeclinedFixes = @{}
$script:StudentName = ''

function Invoke-SubmissionFixes {
    # 直す案を1件ずつ見せて「このように直していいですか？」と聞き，Y なら直す．直した件数を返す
    param([object[]]$Issues, [string]$StudentId, [string]$MonthDay, [string]$AnswerDir)

    $todo = @($Issues | Where-Object { $_.Fix -and -not $script:DeclinedFixes.ContainsKey($_.Fix.Label) })
    $count = 0
    $k = 0
    foreach ($it in $todo) {
        $k++
        $fx = $it.Fix
        $color = 'Yellow'
        if ($it.Level -eq 'NG') { $color = 'Red' }

        Write-Host ''
        Write-Host "  ---- 直す案 $k / $($todo.Count) ----" -ForegroundColor Cyan
        Write-Host "  $($it.Text)" -ForegroundColor $color

        $applied = $false
        $asked = $false
        try {
            if ($fx.Kind -eq 'rename' -or $fx.Kind -eq 'move' -or $fx.Kind -eq 'copy' -or $fx.Kind -eq 'overwrite') {
                Write-Host "    → $($fx.Label)" -ForegroundColor White
                $asked = $true
                if (Read-YesNo '  このように直していいですか？ (Y: 直す / N: 直さない)') {
                    if ($fx.Kind -ne 'overwrite' -and (Test-Path -LiteralPath $fx.Target)) {
                        throw "$(Split-Path -Leaf $fx.Target) がすでにあります"
                    }
                    if ($fx.Kind -eq 'copy') {
                        Copy-Item -LiteralPath $fx.Source -Destination $fx.Target -ErrorAction Stop
                    } elseif ($fx.Kind -eq 'overwrite') {
                        Copy-Item -LiteralPath $fx.Source -Destination $fx.Target -Force -ErrorAction Stop
                    } else {
                        Move-Item -LiteralPath $fx.Source -Destination $fx.Target -ErrorAction Stop
                    }
                    $applied = $true
                }

            } elseif ($fx.Kind -eq 'ask') {
                $src = Get-Item -LiteralPath $fx.Source
                Write-Host "    このファイルは何番の問題の解答ですか？" -ForegroundColor White
                $num = ConvertTo-HalfWidth (Read-Host '    問題番号を入力して Enter（わからない・直さないなら そのまま Enter）')
                if ($num -match '^[0-9]{1,2}$') {
                    $newName = '{0}_{1}_{2:D2}{3}' -f $StudentId, $MonthDay, [int]$num, $src.Extension.ToLowerInvariant()
                    $target = Join-Path $AnswerDir $newName
                    Write-Host "    → $($src.Name)  を  $newName  に名前を変える" -ForegroundColor White
                    $asked = $true
                    if (Read-YesNo '  このように直していいですか？ (Y: 直す / N: 直さない)') {
                        if (Test-Path -LiteralPath $target) { throw "$newName がすでにあります" }
                        Move-Item -LiteralPath $src.FullName -Destination $target -ErrorAction Stop
                        $applied = $true
                    }
                } else {
                    $asked = $true
                }

            } elseif ($fx.Kind -eq 'ask-copy') {
                $src = Get-Item -LiteralPath $fx.Source
                Write-Host "    （$($src.Name)：$(Format-Time $src.LastWriteTime) 保存，$([math]::Ceiling($src.Length / 1KB)) KB）" -ForegroundColor DarkGray
                Write-Host '    これは何番の問題の解答ですか？' -ForegroundColor White
                $num = ConvertTo-HalfWidth (Read-Host '    問題番号を入力して Enter（解答ではない・コピーしないなら そのまま Enter）')
                $asked = $true
                if ($num -match '^[0-9]{1,2}$') {
                    $newName = '{0}_{1}_{2:D2}{3}' -f $StudentId, $MonthDay, [int]$num, $src.Extension.ToLowerInvariant()
                    $target = Join-Path $AnswerDir $newName
                    if (Test-Path -LiteralPath $target) {
                        Write-Host "    → 直下の $newName を，このファイルで上書きする" -ForegroundColor White
                        if (Read-YesNo '  このように直していいですか？ (Y: 上書き / N: しない)') {
                            Copy-Item -LiteralPath $src.FullName -Destination $target -Force -ErrorAction Stop
                            $applied = $true
                        }
                    } else {
                        Write-Host "    → $($src.Name) を  $newName  として直下にコピーする（元のファイルは残す）" -ForegroundColor White
                        if (Read-YesNo '  このように直していいですか？ (Y: 直す / N: 直さない)') {
                            Copy-Item -LiteralPath $src.FullName -Destination $target -ErrorAction Stop
                            $applied = $true
                        }
                    }
                }

            } elseif ($fx.Kind -eq 'move-out') {
                Write-Host "    → $($fx.Label)" -ForegroundColor White
                Write-Host "      移す先: $($fx.Target)" -ForegroundColor DarkGray
                $asked = $true
                if (Read-YesNo '  このように直していいですか？ (Y: 移す / N: 移さない)') {
                    if (-not (Test-Path -LiteralPath $fx.Target -PathType Container)) {
                        New-Item -ItemType Directory -Path $fx.Target -Force -ErrorAction Stop | Out-Null
                    }
                    $failed = @()
                    foreach ($srcPath in @($fx.Sources)) {
                        try {
                            $leaf = Split-Path -Leaf $srcPath
                            $dest = Join-Path $fx.Target $leaf
                            $n = 2
                            while (Test-Path -LiteralPath $dest) {
                                $dest = Join-Path $fx.Target ('{0} ({1}){2}' -f [System.IO.Path]::GetFileNameWithoutExtension($leaf), $n, [System.IO.Path]::GetExtension($leaf))
                                $n++
                            }
                            Move-Item -LiteralPath $srcPath -Destination $dest -ErrorAction Stop
                        } catch {
                            $failed += (Split-Path -Leaf $srcPath)
                        }
                    }
                    if ($failed.Count -gt 0) {
                        Write-Host "    × 移せなかったもの: $($failed -join ', ')（Visual Studio やエディタで開いていると移せません．閉じてから Enter）" -ForegroundColor Red
                    }
                    if ($failed.Count -lt @($fx.Sources).Count) { $applied = $true }
                }

            } elseif ($fx.Kind -eq 'zip-extract') {
                Write-Host "    → $($fx.Label)（ZIP はそのまま残す）" -ForegroundColor White
                $asked = $true
                if (Read-YesNo '  このように直していいですか？ (Y: 取り出す / N: しない)') {
                    Add-Type -AssemblyName System.IO.Compression.FileSystem
                    $za = [System.IO.Compression.ZipFile]::OpenRead($fx.Source)
                    try {
                        foreach ($entryName in @($fx.Entries)) {
                            $entry = $za.GetEntry($entryName)
                            if (-not $entry) { continue }
                            $dest = Join-Path $fx.Target $entry.Name
                            if (Test-Path -LiteralPath $dest) {
                                Write-Host "      $($entry.Name) はすでにあるので取り出しませんでした" -ForegroundColor DarkGray
                                continue
                            }
                            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $dest, $false)
                            $applied = $true
                        }
                    } finally { $za.Dispose() }
                }

            } elseif ($fx.Kind -eq 'ipynb-convert') {
                Write-Host "    → $($fx.Label)" -ForegroundColor White
                $asked = $true
                if (Read-YesNo '  このように直していいですか？ (Y: 直す / N: 直さない)') {
                    $nb = (Read-SourceText $fx.Source) | ConvertFrom-Json
                    $parts = @()
                    foreach ($cell in @($nb.cells)) {
                        if ($cell.cell_type -ne 'code') { continue }
                        $parts += ((@($cell.source) -join '').TrimEnd())
                    }
                    $text = ($parts -join "`r`n`r`n") + "`r`n"
                    [System.IO.File]::WriteAllText($fx.Target, $text, (New-Object System.Text.UTF8Encoding($false)))
                    $applied = $true
                }

            } elseif ($fx.Kind -eq 'signature') {
                $name = ''
                if ($fx.Report.NeedName) {
                    if (-not $script:StudentName) {
                        $typed = (Read-Host '    署名に入れる氏名を入力して Enter（入れないなら そのまま Enter）').Trim()
                        if ($typed) { $script:StudentName = $typed }
                    }
                    $name = $script:StudentName
                }
                $plan = Get-HeaderFixPlan -Path $fx.Source -StudentId $StudentId -Report $fx.Report `
                    -Name $name -Defaults (Get-HeaderDefaults $AnswerDir)
                $asked = $true
                if ($plan.Changes.Count -gt 0) {
                    Write-Host "    → $(Split-Path -Leaf $fx.Source) の先頭を次のように変えます（ほかの行は変えません）" -ForegroundColor White
                    foreach ($c in $plan.Changes) { Write-Host "    $c" -ForegroundColor White }
                    if (Read-YesNo '  このように直していいですか？ (Y: 直す / N: 直さない)') {
                        Write-TextFileLike -Path $fx.Source -Text $plan.Text -Info $plan.Info
                        $applied = $true
                    }
                }
            }

            if ($applied) {
                Write-Host '    ○ 直しました' -ForegroundColor Green
                Write-Log "修正: $($fx.Label)"
                $count++
            } elseif ($asked) {
                $script:DeclinedFixes[$fx.Label] = $true
                Write-Host '    － 直さずにそのままにしました' -ForegroundColor DarkGray
            }
        } catch {
            $script:DeclinedFixes[$fx.Label] = $true
            Write-Host "    × 直せませんでした（$($_.Exception.Message)）" -ForegroundColor Red
            Write-Log "修正失敗: $($fx.Label) / $($_.Exception.Message)"
        }
    }
    return $count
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
            Write-Host "${Indent}$($it.Name)   （$(Format-Time $it.LastWriteTime) 保存）" -ForegroundColor White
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

function Copy-AnswerFolderToUsb {
    param([string]$AnswerDir, [string]$UsbRoot)

    $name = Split-Path -Leaf $AnswerDir
    $dest = Join-Path $UsbRoot $name
    if (Test-Path -LiteralPath $dest) {
        throw "USB にすでに $name があります．"
    }

    $srcRoot = (Normalize-Path $AnswerDir)
    $srcFiles = @(Get-ChildItem -LiteralPath $AnswerDir -File -Recurse -Force |
        Where-Object { $_.Name -notlike '.incoming_*' -and $_.Name -notlike '.wtest_*' })

    New-Item -ItemType Directory -Path $dest -ErrorAction Stop | Out-Null
    foreach ($f in $srcFiles) {
        $rel = $f.FullName.Substring($srcRoot.Length).TrimStart('\')
        $to = Join-Path $dest $rel
        $toDir = Split-Path -Parent $to
        if (-not (Test-Path -LiteralPath $toDir -PathType Container)) {
            New-Item -ItemType Directory -Path $toDir -Force -ErrorAction Stop | Out-Null
        }
        Copy-Item -LiteralPath $f.FullName -Destination $to -Force -ErrorAction Stop
    }

    # コピー結果をすべて照合する
    foreach ($f in $srcFiles) {
        $rel = $f.FullName.Substring($srcRoot.Length).TrimStart('\')
        $to = Join-Path $dest $rel
        if (-not (Test-Path -LiteralPath $to -PathType Leaf)) {
            throw "USB に $rel がありません．"
        }
        $h1 = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
        $h2 = (Get-FileHash -LiteralPath $to -Algorithm SHA256).Hash
        if ($h1 -ne $h2) {
            throw "USB の $rel が元のファイルと一致しません．"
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
    Write-Host '  いま開いたウィンドウで ' -NoNewline
    Write-Host '青く選ばれているフォルダ' -ForegroundColor Black -BackgroundColor Yellow -NoNewline
    Write-Host ' を，'
    Write-Host '  そのまま USB メモリにドラッグしてください．'
    Write-Host "     フォルダ名： $FolderName" -ForegroundColor Yellow
    Write-Host ''
    Write-Host '  × 中身だけ・ZIP だけ・解答ファイルだけをコピーする（USB の直下にファイルを置くとはじかれます）' -ForegroundColor Red
    Write-Host '  × フォルダを自分で ZIP 圧縮する・名前を変える' -ForegroundColor Red
    Write-Host ''
    Write-Host '  コピーが終わったら，この画面に戻って Enter キー → USB の確認と取り外しをします．' -ForegroundColor Cyan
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
        Label = "USB の $FolderName を消して，回答用フォルダから作り直す"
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

    # 回答用フォルダとの違い（コピーし損ね・古いものをコピーした）
    $srcRoot = Normalize-Path $AnswerDir
    $srcFiles = @(Get-ChildItem -LiteralPath $AnswerDir -File -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike '.incoming_*' -and $_.Name -notlike '.wtest_*' -and -not (Test-IsOsJunk $_.Name $false) })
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
        Add-UsbProblem 'NG' "USB の $FolderName が回答用フォルダと違います（$(@($diff | Select-Object -First 4) -join ' ／ ')）" $rebuild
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

function Complete-UsbSubmission {
    # 確認できた USB を取り出して，提出OK を出す
    param($Usb, [string]$FolderName, [string]$Dest, [string]$ZipName, [object[]]$Warnings = @())

    $destAnswers = @(Get-AnswerFiles $Dest)
    Write-Log "USB 確認OK: $Dest （解答 $($destAnswers.Count) 件）"
    if ($destAnswers.Count -gt 0) {
        Save-SubmissionReceipt -FolderName $FolderName -ZipName $ZipName
    }

    foreach ($w in $Warnings) {
        Write-Host "  [注意] $($w.Text)" -ForegroundColor Yellow
    }

    Write-Host '[処理中] USB を安全に取り外しています（まだ抜かないでください）...' -ForegroundColor Cyan
    $ejected = Invoke-UsbEject -Root $Usb.Root
    Write-Log "USB 取り出し: $ejected"

    Write-Host ''
    Write-Host '==================================================' -ForegroundColor Green
    if ($destAnswers.Count -eq 0) {
        Write-Host '  撮影 ZIP の USB コピーと確認が終わりました（解答0個・回収側では再提出）．' -ForegroundColor Yellow
    } else {
        Write-Host '   提出OK！ USB へのコピーと確認が終わりました   ' -ForegroundColor Black -BackgroundColor Green
    }
    Write-Host '==================================================' -ForegroundColor Green
    Write-Host "  USB の中： $FolderName"
    Write-Host "     ZIP 1個 ／ 解答ファイル $($destAnswers.Count)個" -ForegroundColor Cyan
    Write-Host ''
    if ($ejected) {
        Write-Host '  USB は安全に取り外せる状態です．' -ForegroundColor Green
        Write-Host '  USB メモリを抜いて，手を挙げて TA に渡してください．' -ForegroundColor Yellow
    } else {
        Write-Host '  USB を自動で取り外せませんでした（USB を開いているウィンドウがあるなど）．' -ForegroundColor Yellow
        Write-Host '  USB は挿したまま，手を挙げて TA を呼んでください．' -ForegroundColor Yellow
    }
}

function Invoke-UsbStep {
    # 空の USB が挿されたら，自動でコピー → 確認 → 安全な取り外し まで行う
    param([string]$AnswerDir, [string]$FolderName, [string]$ZipName, [switch]$AllowTaOverride, [switch]$AllowEvidenceOnly)

    # USB の交換・作り直しでは，PC 側の解答にあるエラーは直らない．
    $sid = $FolderName.Substring(0, 8)
    $monthDay = $FolderName.Substring(14, 2) + $FolderName.Substring(17, 2)
    $sourceCheck = Get-SubmissionCheck -AnswerDir $AnswerDir -StudentId $sid -MonthDay $monthDay -SaveDir '' -AllowTaOverride:$AllowTaOverride -AllowEvidenceOnly:$AllowEvidenceOnly
    $sourceErrors = @($sourceCheck.Issues | Where-Object { $_.Level -eq 'NG' })
    if ($sourceErrors.Count -gt 0) {
        Stop-WithError -Title '回答用フォルダに直す必要がある項目があり，USB にコピーできません．' `
            -Detail @($sourceErrors | ForEach-Object { $_.Text }) `
            -Hint @('1_start.bat で撮影を再開し，再提出の手順で解答を直してください．')
    }

    $answerRoot = ''
    try { $answerRoot = [System.IO.Path]::GetPathRoot($AnswerDir) } catch {}

    # キー入力を待たずに USB を見張れるか（できなければ Enter で確認する方式）
    $canPoll = $true
    try { [void][Console]::KeyAvailable } catch { $canPoll = $false }

    Write-Host ''
    Write-Host '==================================================' -ForegroundColor Cyan
    Write-Host '  つぎは USB メモリに提出します' -ForegroundColor Cyan
    Write-Host '==================================================' -ForegroundColor Cyan
    Write-Host '  1. 手を挙げて，TA から「空の USB メモリ」を受け取る'
    Write-Host '  2. USB メモリを PC に挿す'
    Write-Host '     → 自動でコピー・確認・取り外しまで行います（何も押さなくて大丈夫です）' -ForegroundColor Green
    Write-Host ''
    if ($canPoll) {
        Write-Host '  （M キー: 自分でドラッグしてコピーする ／ Q キー: USB に入れずに終わる）' -ForegroundColor DarkGray
        Write-Host '  USB を待っています...' -ForegroundColor Cyan
    }

    $lastSig = '(start)'
    $manual = -not $canPoll

    while ($true) {
        # ---- 待つ（USB の変化 か キー） ----
        if ($manual) {
            Write-Host ''
            Write-Host '  （Q: USB に入れずに終わる）' -ForegroundColor DarkGray
            $ans = (ConvertTo-HalfWidth (Read-Host '  USB を挿して（自分でコピーした場合はコピーが終わってから）Enter')).ToLowerInvariant()
            if ($ans -eq 'q') { $key = 'q' } else { $key = '' }
        } else {
            $key = ''
            try {
                while ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq [ConsoleKey]::M) { $key = 'm' }
                    elseif ($k.Key -eq [ConsoleKey]::Q) { $key = 'q' }
                }
            } catch {}
        }

        if ($key -eq 'q') {
            Write-Host ''
            Write-Host '  USB に入れずに終わります．TA に提出する前に，USB に回答用フォルダが' -ForegroundColor Yellow
            Write-Host "  フォルダごと（$FolderName）入っていることを必ず確かめてください．" -ForegroundColor Yellow
            Write-Log 'USB: 確認せずに終了'
            return $false
        }
        if ($key -eq 'm' -and -not $manual) {
            # 自分でコピーする間は自動で触らない（コピー中に確認・作り直しをしないため）
            $manual = $true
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
            foreach ($u in $mixed) {
                Write-Host ''
                Write-Host "  [!] USB（$($u.Letter)）には，あなたの $FolderName のほかに別のものも入っています．" -ForegroundColor Red
                Write-Host '      他の人に解答が渡らないよう，空ではない USB は提出に使えません．' -ForegroundColor Red
                if (Read-YesNo "  この USB に入っている，あなたの $FolderName を消しますか？ (Y: 消す / N: 消さない)") {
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
            $lastSig = '(mixed)'
            continue
        }

        # ---- 提出フォルダがすでに USB にある（やり直し・自分でコピーした）----
        $result = Test-UsbSubmission -AnswerDir $AnswerDir -FolderName $FolderName -Usbs $usbs -AllowTaOverride:$AllowTaOverride -AllowEvidenceOnly:$AllowEvidenceOnly
        if ($result.State -ne 'none') {
            $ng = @($result.Problems | Where-Object { $_.Level -eq 'NG' })
            $warn = @($result.Problems | Where-Object { $_.Level -eq 'WARN' })
            $rebuild = @($result.Problems | Where-Object { $_.Fix -and $_.Fix.Kind -eq 'usb-rebuild' } | Select-Object -First 1)

            if ($rebuild.Count -gt 0 -and $ng.Count -eq @($ng | Where-Object { $_.Fix -and $_.Fix.Kind -eq 'usb-rebuild' }).Count) {
                # USB の提出フォルダが古い・壊れている → 回答用フォルダから自動で作り直す（このフォルダ以外は触らない）
                Write-Host ''
                Write-Host "  USB（$($result.Drive.Letter)）の $FolderName が回答用フォルダと違うので，作り直します．" -ForegroundColor Cyan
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
                    Write-Host "  [!] 作り直せませんでした: $($_.Exception.Message)" -ForegroundColor Red
                    Write-Host '      手を挙げて TA を呼び，USB を交換してもらってください（提出用ZIPは無事です）．' -ForegroundColor Yellow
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

        # ---- 提出フォルダがまだ無い → 空の USB に自動でコピー ----
        if ($usbs.Count -eq 0) {
            if ($manual) {
                Write-Host '  [!] USB メモリが見つかりません．挿してから 5 秒ほど待って，もう一度 Enter．' -ForegroundColor Yellow
            }
            continue
        }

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
            $needBytes = (@(Get-ChildItem -LiteralPath $AnswerDir -File -Recurse -Force) |
                Measure-Object -Property Length -Sum).Sum
        } catch {}
        if ($needBytes -and $usb.Free -lt ($needBytes + 1MB)) {
            Write-Host ''
            Write-Host '  [!] USB メモリの空き容量が足りません．TA に交換してもらってください．' -ForegroundColor Yellow
            continue
        }

        Write-Host ''
        Write-Host "  空の USB メモリ（$($usb.Letter)）を見つけました．自動でコピーします．" -ForegroundColor Green
        Write-Host '[処理中] USB にコピーしています（抜かないでください）...' -ForegroundColor Cyan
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
            Write-Host '  [!] コピーはしましたが，確認で問題が見つかりました．もう一度確認します...' -ForegroundColor Yellow
            $lastSig = '(retry)'
        } catch {
            Write-Log "USB コピー失敗: $($_.Exception.Message)"
            Write-Host ''
            Write-Host "  [!] USB へのコピーに失敗しました: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host '      手を挙げて TA を呼び，USB を交換してもらってください（提出用ZIPは無事です）．' -ForegroundColor Yellow
            Write-Host '      新しい USB を挿せば，自動で続きをします．' -ForegroundColor Yellow
        }
    }
}

# =========================================================
# ここから本処理
# =========================================================
try {
    Write-Log "===== submit.ps1 $script:ScriptVersion 開始 ====="

    $baseDir = Join-Path $env:LOCALAPPDATA 'Microsoft\CaptureSystem'
    $todayStr = Get-NowText 'yyyy_MM_dd'
    $monthDay = Get-NowText 'MMdd'
    $secureCapturePath = Join-Path $baseDir 'system_core.ps1'

    Write-Host "==================================================" -ForegroundColor Green
    Write-Host "                    提出" -ForegroundColor Green
    Write-Host "==================================================" -ForegroundColor Green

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
        # すでに提出済み（キャプチャ停止済み）か，まだ 1_start.bat を実行していない
        $submitted = @()
        try {
            foreach ($dir in @(Find-AnswerFolders -Roots @(Get-CandidateAnswerRoots) -NamePattern "^([0-9]{8})_($todayStr)$")) {
                $sid = (Split-Path -Leaf $dir).Substring(0, 8)
                $zips = @(Get-ChildItem -LiteralPath $dir -File -Force -Filter '*.zip' -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match ('^' + $sid + '_' + $todayStr + '_[0-9]{6}\.zip$') } |
                    Sort-Object LastWriteTime -Descending)
                if ($zips.Count -gt 0) {
                    $submitted += [pscustomobject]@{ Dir = $dir; Sid = $sid; Zip = $zips[0] }
                }
            }
        } catch {}

        if ($submitted.Count -ne 1) {
            Stop-WithError -Title "本日（$todayStr）のキャプチャが動いていません．" `
                -Hint @('先に 1_start.bat を実行して，キャプチャを起動してください．',
                        '（再提出のときも，まず 1_start.bat を実行してから 2_submit.bat です）')
        }

        $script:CaptureStopped = $true
        $s = $submitted[0]
        $folderName = Split-Path -Leaf $s.Dir
        Write-Host ''
        Write-Host '==================================================' -ForegroundColor Yellow
        Write-Host '  すでに提出用ZIPができています（キャプチャは止まっています）' -ForegroundColor Yellow
        Write-Host '==================================================' -ForegroundColor Yellow
        Write-Host "  学籍番号 $($s.Sid) ／ ZIP は $(Format-Time $s.Zip.LastWriteTime) に作成"
        Write-Host "  場所： $(Get-PlaceLabel $s.Dir) の $folderName"
        Write-FolderContents $s.Dir

        while ($true) {
            [void](Wait-ForEditorsToClose)
            $changed = @(Get-AnswerFiles $s.Dir | Where-Object { $_.LastWriteTime -gt $s.Zip.LastWriteTime.AddSeconds(2) })
            if ($changed.Count -gt 0) {
                Write-Host ''
                Write-Host '  [!] ZIP を作ったあとに，解答ファイルが変更されています：' -ForegroundColor Red
                foreach ($c in $changed) {
                    Write-Host "      $($c.Name)（$(Format-Time $c.LastWriteTime) 保存）" -ForegroundColor Red
                }
                Write-Host '      このままでは提出できません．再提出の手順で出し直してください．' -ForegroundColor Red
                Write-ResubmitGuide
                Write-Log "提出済みフォルダで ZIP 後の変更を検知: $($changed.Name -join ', ')"
                exit 3
            }

            Write-ResubmitGuide
            Write-Host ''
            if (-not (Read-YesNo '  直さずに，USB へのコピーだけをやり直しますか？ (Y: コピーだけ / N: やめる)')) {
                exit 3
            }
            if (Wait-ForEditorsToClose) { continue }

            $retryEvidence = @(Get-AnswerFiles $s.Dir).Count -eq 0
            if ($retryEvidence -and -not (Request-TaEvidenceSubmission)) { exit 3 }
            [void](Invoke-UsbStep -AnswerDir $s.Dir -FolderName $folderName -ZipName $s.Zip.Name -AllowEvidenceOnly:$retryEvidence)
            Write-Host ''
            exit 0
        }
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

    $studentId = $sessionDirs[0].Name.Substring(0, 8)
    $expectedName = "${studentId}_${todayStr}"

    Write-Host "[確認] 学籍番号：$studentId" -ForegroundColor Cyan
    Write-Log "学籍番号: $studentId"

    # -----------------------------------------------------
    # ネットワーク警告状態を確認
    # -----------------------------------------------------
    Assert-CaptureReadyForSubmission $saveDir
    $sessionStatePath = Join-Path $saveDir 'session.dat'

    if (Test-Path -LiteralPath $sessionStatePath -PathType Leaf) {
        Stop-WithError -Title 'インターネット接続の警告状態です．' `
            -Hint @('TA による解除・確認が完了するまで提出できません．')
    }

    # -----------------------------------------------------
    # start.ps1で決定した回答用フォルダを取得（動かされていたら探す）
    # -----------------------------------------------------
    $answerPathFile = Join-Path $saveDir 'answer_dir.txt'

    if (-not (Test-Path -LiteralPath $answerPathFile -PathType Leaf)) {
        Stop-WithError -Title '回答用フォルダの記録がありません．' `
            -Hint @('キャプチャデータは削除しません．')
    }

    $answerDir = ([string](Get-Content -LiteralPath $answerPathFile -Raw)).Trim()
    $problem = Get-AnswerDirProblem -Path $answerDir -ExpectedName $expectedName -BaseDir $baseDir

    if ($problem -eq 'MISSING') {
        Write-Host ''
        Write-Host '[確認] 回答用フォルダが元の場所にありません．探しています...' -ForegroundColor Yellow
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
            if (-not (Read-YesNo '  このフォルダで提出しますか？ (Y: はい / N: いいえ)')) {
                Stop-WithError -Title '回答用フォルダの場所を確認できませんでした．'
            }
            try {
                Add-Content -LiteralPath (Join-Path $saveDir 'answer_moved.log') `
                    -Value "$(Get-NowText 'yyyy-MM-dd HH:mm:ss') submit: $answerDir -> $($found[0])" -Encoding UTF8
            } catch {}
            Write-Log "回答用フォルダの移動を検知: $answerDir -> $($found[0])"
            $answerDir = $found[0]
            try {
                Set-Content -LiteralPath $answerPathFile -Value $answerDir -Encoding UTF8
                Set-Content -LiteralPath (Join-Path $saveDir 'answer_place.txt') -Value $label -Encoding UTF8
            } catch {}
            $problem = ''
        } elseif ($found.Count -gt 1) {
            Stop-WithError -Title '同じ名前の回答用フォルダが複数あります．' `
                -Detail @($found) `
                -Hint @('どれを提出するか TA と確認します．自分では動かさないでください．')
        } else {
            Stop-WithError -Title '回答用フォルダが見つかりません．' `
                -Detail @("元の場所: $answerDir") `
                -Hint @('自分で戻したり作り直したりせず，TA を呼んでください．')
        }
    } elseif ($problem) {
        Stop-WithError -Title '回答用フォルダの場所を確認できません．' `
            -Detail @($problem, $answerDir) `
            -Hint @('別の場所にZIPを勝手に保存しません．')
    }

    $placeLabel = Get-PlaceLabel $answerDir
    Write-Log "回答用フォルダ: $answerDir"

    # -----------------------------------------------------
    # 提出前チェック（まだキャプチャは止めない）
    #   回収で「再提出」になる項目がなくなるまで，画面を閉じずにやり取りを続ける
    # -----------------------------------------------------
    $check = $null
    $taOverride = $false
    $evidenceOnly = $false
    while ($true) {
        [void](Wait-ForEditorsToClose)
        $check = Get-SubmissionCheck -AnswerDir $answerDir -StudentId $studentId -MonthDay $monthDay -SaveDir $saveDir -Deep

        Write-Host ''
        Write-Host '==================================================' -ForegroundColor Cyan
        Write-Host '  提出前の確認   （まだキャプチャは止めていません）' -ForegroundColor Cyan
        Write-Host '==================================================' -ForegroundColor Cyan
        Write-Host '  回答用フォルダ： ' -NoNewline
        Write-Host " $placeLabel " -ForegroundColor Black -BackgroundColor Yellow -NoNewline
        Write-Host " の $expectedName"
        Write-Host '  いまの中身：'
        Write-FolderContents $answerDir
        Show-SubmissionCheck $check

        # 1) 直せるものは1件ずつ「このように直していいですか？」と聞く
        $pending = @($check.Issues | Where-Object { $_.Fix -and -not $script:DeclinedFixes.ContainsKey($_.Fix.Label) })
        if ($pending.Count -gt 0) {
            $fixed = Invoke-SubmissionFixes -Issues $pending -StudentId $studentId -MonthDay $monthDay -AnswerDir $answerDir
            if ($fixed -gt 0) {
                Write-Host ''
                Write-Host '  直したので，もう一度確認します...' -ForegroundColor Cyan
                continue
            }
        }

        $ngItems = @($check.Issues | Where-Object { $_.Level -eq 'NG' })
        Write-Host ''

        if ($ngItems.Count -gt 0) {
            # 2) まだはじかれる → 自分で直してもらい，Enter でもう一度確認（フォルダは O キーで開く）
            Write-Host "  まだ回収ではじかれる項目が $($ngItems.Count) 件あります（上の赤い項目）．" -ForegroundColor Red
            Write-Host '  直して保存し，エディタを閉じたら，' -ForegroundColor Yellow
            Write-Host '  この画面に戻って Enter キー → もう一度確認します（キャプチャは続いています）．' -ForegroundColor Yellow
            $menu = '  （O: 回答用フォルダを開く ／ F: 直す案をもう一度聞く ／ Q: 提出をやめる ／ T: 撮影 ZIP を提出（TA 承認）'
            $usbCheck = Get-SubmissionCheck -AnswerDir $answerDir -StudentId $studentId -MonthDay $monthDay -SaveDir '' -AllowTaOverride
            $canOverride = @($usbCheck.Issues | Where-Object { $_.Level -eq 'NG' }).Count -eq 0
            if ($canOverride) { $menu += ' ／ S: TA の指示でこのまま提出' }
            Write-Host ($menu + '）') -ForegroundColor DarkGray
            $a = (ConvertTo-HalfWidth (Read-Host '  直したら Enter')).ToLowerInvariant()

            if ($a -eq 'o') {
                try {
                    Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') `
                        -ArgumentList ('"{0}"' -f $answerDir) -ErrorAction Stop
                    Write-Host '  回答用フォルダを開きました．直して保存し，エディタを閉じたら，この画面に戻って Enter キー．' -ForegroundColor Green
                } catch {
                    Write-Host "  フォルダを開けませんでした．自分で開いてください： $answerDir" -ForegroundColor Yellow
                }
                [void](Read-Host '  直したら Enter')
            } elseif ($a -eq 'q') {
                if (Read-YesNo '  提出をやめますか？ キャプチャは続きます (Y: やめる / N: 続ける)') {
                    Write-Log "提出前チェックで中止 (NG $($ngItems.Count) 件)"
                    Write-Host ''
                    Write-Host '  提出をやめました．キャプチャは続いています（止めていません）．' -ForegroundColor Green
                    Write-Host '  直したら，もう一度 2_submit.bat を実行してください（1_start.bat は不要）．' -ForegroundColor Green
                    exit 2
                }
            } elseif ($a -eq 't') {
                if (Request-TaEvidenceSubmission) {
                    if (Wait-ForEditorsToClose) { continue }
                    $evidenceOnly = $true
                    break
                }
            } elseif ($a -eq 's') {
                if (-not $canOverride) {
                    Write-Host '  上の赤い項目を直してから提出してください．撮影は続いています．' -ForegroundColor Red
                    continue
                }
                Write-SubmissionAttempt -FolderName $expectedName
                if (Read-YesNo '  本当にこのまま提出しますか？ 回収で再提出になる可能性が高いです (Y/N)') {
                    if (Wait-ForEditorsToClose) { continue }
                    $taOverride = $true
                    Write-Log "NG $($ngItems.Count) 件のまま提出（S）"
                    break
                }
            } elseif ($a -eq 'f') {
                $script:DeclinedFixes = @{}
            }
            continue
        }

        # 3) はじかれる項目なし → 最終確認
        $warnItems = @($check.Issues | Where-Object { $_.Level -eq 'WARN' })
        Write-Host '  ○ 回収ではじかれる項目はありません．' -ForegroundColor Green
        if ($warnItems.Count -gt 0) {
            Write-Host "    （黄色の注意が $($warnItems.Count) 件あります．気になるなら直してから Enter）" -ForegroundColor Yellow
        }
        Write-Host '  ・提出するファイルを保存し，エディタを閉じたことを確認してください．'
        Write-Host '  ・提出するとキャプチャが止まります．止まった後に直すときは 1_start.bat から（再提出）．'
        Write-Host '  （Y: 提出する ／ Enter: もう一度確認する ／ F: 直す案をもう一度聞く ／ Q: やめる ／ T: 撮影 ZIP を提出（TA 承認））' -ForegroundColor DarkGray
        Write-SubmissionAttempt -FolderName $expectedName
        $a = (ConvertTo-HalfWidth (Read-Host '  提出しますか？')).ToLowerInvariant()

        if (@('y', 'yes', 'はい') -contains $a) {
            if (Wait-ForEditorsToClose) { continue }
            break
        } elseif ($a -eq 't') {
            if (Request-TaEvidenceSubmission) {
                if (Wait-ForEditorsToClose) { continue }
                $evidenceOnly = $true
                break
            }
        } elseif ($a -eq 'q' -or $a -eq 'n') {
            Write-Log '提出前チェックで中止'
            Write-Host ''
            Write-Host '  提出をやめました．キャプチャは続いています（止めていません）．' -ForegroundColor Green
            Write-Host '  提出するときは，もう一度 2_submit.bat を実行してください（1_start.bat は不要）．' -ForegroundColor Green
            exit 2
        } elseif ($a -eq 'f') {
            $script:DeclinedFixes = @{}
        }
    }

    $ngItems = @($check.Issues | Where-Object { $_.Level -eq 'NG' })
    $finalCheck = Get-SubmissionCheck -AnswerDir $answerDir -StudentId $studentId -MonthDay $monthDay -SaveDir '' -AllowTaOverride:$taOverride -AllowEvidenceOnly:$evidenceOnly
    $finalErrors = @($finalCheck.Issues | Where-Object { $_.Level -eq 'NG' })
    if ($finalErrors.Count -gt 0) {
        Stop-WithError -Title '回答用フォルダに直す必要がある項目があります．撮影は続いています．' `
            -Detail @($finalErrors | ForEach-Object { $_.Text }) `
            -Hint @('画面の指示に従って解答を直し，もう一度 2_submit.bat を実行してください．')
    }
    $answerFiles = @($finalCheck.AnswerFiles)
    Write-Log "提出前チェック: 解答 $($answerFiles.Count) 件 / NG $($ngItems.Count) 件で提出"

    # -----------------------------------------------------
    # キャプチャ停止 → ZIP作成・配置（失敗時は古いZIPをロールバック）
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
    $newFinalPlaced = $false
    $errorMessage = ''
    $rollbackErrors = New-Object 'System.Collections.Generic.List[string]'
    $backups = New-Object 'System.Collections.Generic.List[object]'
    $oldZipCount = 0
    $backupDir = Join-Path $env:LOCALAPPDATA (
        "Microsoft\CaptureSystemZipHistory\${studentId}_${todayStr}"
    )

    try {
        Assert-CaptureReadyForSubmission $saveDir
        # 画像があることを先に確認し，無ければキャプチャを止めない．
        $images = @(
            Get-ChildItem -LiteralPath $saveDir -File -Recurse -Force -ErrorAction Stop |
            Where-Object { $_.Extension -in @('.jpg', '.jpeg') }
        )
        if ($images.Count -eq 0) {
            throw 'キャプチャ画像が1枚も見つかりません．'
        }

        Stop-CaptureProcess -TargetPaths $targetPaths -SessionDir $saveDir

        if (Test-Path -LiteralPath $sessionStatePath -PathType Leaf) {
            throw 'ネットワーク警告状態を検出しました．提出できません．'
        }

        # 2. 元データを専用の一時フォルダへZIP化
        New-Item -ItemType Directory -Path $tempWorkDir -ErrorAction Stop |
            Out-Null

        Write-Host '[処理中] キャプチャデータをZIPに圧縮しています...' -ForegroundColor Cyan

        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem

        [System.IO.Compression.ZipFile]::CreateFromDirectory(
            $saveDir,
            $tempZip,
            [System.IO.Compression.CompressionLevel]::Optimal,
            $false
        )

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
        Write-Log "ZIP失敗: $errorMessage"
        Write-Host ''
        Write-Host '==================================================' -ForegroundColor Red
        Write-Host '[提出失敗] ZIPの作成・配置に失敗しました．' -ForegroundColor Red
        Write-Host "原因: $errorMessage" -ForegroundColor Yellow
        Write-Host ''
        Write-Host '元のキャプチャデータは削除していません．' -ForegroundColor Green
        Write-Host "-> $saveDir" -ForegroundColor Yellow

        if (Test-Path -LiteralPath $tempZip -PathType Leaf) {
            Write-Host '新規作成した一時ZIPも残しています．' -ForegroundColor Yellow
            Write-Host "-> $tempZip" -ForegroundColor Yellow
        }
        if ($backups.Count -gt 0) {
            Write-Host '以前のZIPの検証済みバックアップ:' -ForegroundColor Yellow
            Write-Host "-> $backupDir" -ForegroundColor Yellow
        }
        if ($rollbackErrors.Count -gt 0) {
            Write-Host '[重要] 古いZIPを完全には元に戻せませんでした．' -ForegroundColor Red
            foreach ($detail in $rollbackErrors) {
                Write-Host "  $detail" -ForegroundColor Red
            }
        } else {
            Write-Host '[復旧] 以前のZIPは元の位置に保持・復元しました．' -ForegroundColor Green
        }

        Write-Host 'この画面を閉じずに，手を挙げて TA を呼んでください．' -ForegroundColor Cyan
        Write-Host '==================================================' -ForegroundColor Red
        exit 1
    }


    # -----------------------------------------------------
    # ZIP正常配置後：今回のキャプチャデータのみ削除
    # -----------------------------------------------------
    Write-Log "ZIP作成: $finalZip"
    $cleanupSucceeded = $true

    try {
        Remove-Item -LiteralPath $saveDir -Recurse -Force -ErrorAction Stop
    } catch {
        $cleanupSucceeded = $false
        Write-Log "元データ整理失敗: $($_.Exception.Message)"
    }

    $answerFilesAfter = @(Get-AnswerFiles $answerDir)

    Write-Host ''
    Write-Host '==================================================' -ForegroundColor Green
    Write-Host '  提出用ZIPができました（キャプチャは止まりました）' -ForegroundColor Green
    Write-Host '==================================================' -ForegroundColor Green
    Write-Host "  回答用フォルダ（$placeLabel）の中身："
    Write-FolderContents $answerDir
    Write-Host "     → ZIP 1個 ／ 解答ファイル $($answerFilesAfter.Count)個" -ForegroundColor Cyan
    if (-not $cleanupSucceeded) {
        Write-Host '  [注意] 元キャプチャデータの整理は未完了です（ZIP は配置済み）．TA に伝えてください．' -ForegroundColor Yellow
    }
    Write-Host '  ※ ここから先，回答用フォルダの中身を変えないでください（変えるなら再提出の手順で）．' -ForegroundColor Yellow

    # -----------------------------------------------------
    # USB メモリへ
    # -----------------------------------------------------
    [void](Invoke-UsbStep -AnswerDir $answerDir -FolderName $expectedName -ZipName $zipName -AllowTaOverride:$taOverride -AllowEvidenceOnly:$evidenceOnly)

    Write-ResubmitGuide
    Write-Host ''
    exit 0

} catch {
    $pos = ''
    try { $pos = $_.InvocationInfo.PositionMessage } catch {}
    Stop-WithError -Title '予期しないエラーが発生しました．' `
        -Detail @($_.Exception.Message, $pos)
}
