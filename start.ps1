#requires -Version 5.1
# =========================================================
# 画面キャプチャ システム起動（1_start.bat から呼ばれる）
#   版: 2026.12.02
# =========================================================
$ErrorActionPreference = 'Stop'

# 解答ファイルの拡張子（表示用）．どの試験でも .py と .cpp の両方に対応する
$AnswerExtText = '.py / .cpp'

$script:ScriptVersion = '2026.12.02m'

# ---------------------------------------------------------
# PowerShell が制限モードだと，キャプチャは動かせない（最初に確認）
# ---------------------------------------------------------
if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Write-Host ''
    Write-Host '==================================================' -ForegroundColor Red
    Write-Host '[起動できません] PowerShell が制限モードになっています．' -ForegroundColor Red
    Write-Host "  LanguageMode = $($ExecutionContext.SessionState.LanguageMode)" -ForegroundColor Yellow
    Write-Host '  （会社・学校の管理設定やセキュリティソフトによる制限の可能性）' -ForegroundColor Yellow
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

# 起動ログ（最初は TEMP，セッションフォルダが決まったらそちらにも書く）
$script:TempLog = Join-Path $env:TEMP 'CaptureSystem_start.log'
$script:SessionLog = ''
$script:Warnings = @()

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-NowText 'yyyy-MM-dd HH:mm:ss'), $Message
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

function Read-YesNo {
    param([string]$Prompt)
    while ($true) {
        $answer = (ConvertTo-HalfWidth (Read-Host $Prompt)).ToLowerInvariant()
        if (@('y', 'yes', 'はい') -contains $answer) { return $true }
        if (@('n', 'no', 'いいえ', 'ん') -contains $answer) { return $false }
        Write-Host '  Y か N を入力して Enter キーを押してください．' -ForegroundColor Yellow
    }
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

    Write-Host ''
    Write-Host '---- TA 用の診断情報 ----' -ForegroundColor DarkGray
    foreach ($l in $lines) {
        Write-Host "  $l" -ForegroundColor DarkGray
        Write-Log "DIAG: $l"
    }
    Write-Host "  起動ログ           : $script:TempLog" -ForegroundColor DarkGray
    if ($script:SessionLog) {
        Write-Host "                       $script:SessionLog" -ForegroundColor DarkGray
    }
}

function Stop-WithError {
    # 原因を画面に出したまま終了する（bat 側が一時停止して画面を残す）
    param(
        [string]$Title,
        [string[]]$Detail = @(),
        [string[]]$Hint = @()
    )
    Write-Log "FATAL: $Title / $($Detail -join ' / ')"

    Write-Host ''
    Write-Host '==================================================' -ForegroundColor Red
    Write-Host "[起動できません] $Title" -ForegroundColor Red
    Write-Host '==================================================' -ForegroundColor Red
    foreach ($d in $Detail) {
        if ($d) { Write-Host "  原因: $d" -ForegroundColor Yellow }
    }
    foreach ($h in $Hint) {
        if ($h) { Write-Host "  $h" -ForegroundColor Yellow }
    }
    if ($script:Warnings.Count -gt 0) {
        Write-Host '  （ほかに出ていた注意）' -ForegroundColor Yellow
        foreach ($w in $script:Warnings) {
            Write-Host "   - $w" -ForegroundColor Yellow
        }
    }
    Write-Host ''
    Write-Host 'この画面を閉じずに，手を挙げて TA を呼んでください．' -ForegroundColor Cyan
    Write-Diagnostics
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
# 回答用フォルダの候補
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
    # 回答用フォルダの場所を，1年生にもわかる一言にする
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
        $sid = $dirName.Substring(0, 8)

        $zips = Get-ChildItem -LiteralPath $dirPath `
            -Filter "${sid}_${TodayStr}_*.zip" `
            -File -Force -ErrorAction SilentlyContinue

        foreach ($zip in $zips) {
            [pscustomobject]@{
                StudentId = $sid
                ZipPath   = $zip.FullName
                AnswerDir = $dirPath
                Updated   = $zip.LastWriteTime
            }
        }
    }
}

# =========================================================
# インターネット接続確認
# =========================================================
function Test-InternetConnectivity {
    if (-not [System.Net.NetworkInformation.NetworkInterface]::GetIsNetworkAvailable()) {
        return $false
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

function Wait-CaptureReady {
    param([System.Diagnostics.Process]$Process, [string]$StatusPath)

    $startupTimer = [System.Diagnostics.Stopwatch]::StartNew()
    $taPromptShown = $false
    while ($true) {
        $info = Read-StatusFile $StatusPath
        if ([string]$info['PID'] -ne [string]$Process.Id) { $info = @{} }

        if ($info['STATE'] -eq 'FATAL') { return $info }

        $Process.Refresh()
        if ($Process.HasExited) {
            return @{ STATE = 'EXITED'; EXITCODE = $Process.ExitCode }
        }
        if ($info['STATE'] -eq 'RUNNING' -and @('NORMAL', 'LIMITED') -contains $info['MODE']) {
            return $info
        }

        if ($info['STATE'] -eq 'NEEDS_TA') {
            $startupTimer.Restart()
            if (-not $taPromptShown) {
                Write-Host '  一部の機能が使えません．手を挙げて TA を呼んでください．' -ForegroundColor Yellow
                Write-Host '  TA は確認画面で TA 用 USB と PIN を使って制限モードを承認してください．' -ForegroundColor Cyan
                $taPromptShown = $true
            }
        } elseif ($startupTimer.Elapsed.TotalSeconds -ge 20) {
            return @{ STATE = 'UNVERIFIED' }
        }
        Start-Sleep -Milliseconds 500
    }
}

# =========================================================
# ここから本処理
# =========================================================
try {
    Write-Log "===== start.ps1 $script:ScriptVersion 開始 (場所: $PSScriptRoot) ====="

    Write-Host "==================================================" -ForegroundColor Green
    Write-Host "         画面キャプチャ システム起動" -ForegroundColor Green
    Write-Host "==================================================" -ForegroundColor Green

    $baseDir = Join-Path $env:LOCALAPPDATA 'Microsoft\CaptureSystem'
    $todayStr = Get-NowText 'yyyy_MM_dd'

    $studentId = ''
    $saveDir = ''
    $answerDir = ''
    $pendingRestoreZip = ''
    $answerPathProblem = $false
    $answerMovedFrom = ''

    try {
        $cal = (Get-Culture).DateTimeFormat.Calendar.GetType().Name
        if ($cal -ne 'GregorianCalendar') {
            Write-Log "地域設定の暦が $cal のため，西暦に直して使用"
        }
    } catch {}

    # -----------------------------------------------------
    # オフライン確認（この確認ができなくてもキャプチャは起動する）
    # -----------------------------------------------------
    Write-Host "`n[準備] ネットワーク接続状態を確認しています..." -ForegroundColor Cyan

    $networkCheckOk = $true
    while ($true) {
        $online = $false
        try {
            $online = Test-InternetConnectivity
        } catch {
            $networkCheckOk = $false
            Add-Warning "ネットワークの確認ができませんでした（$($_.Exception.Message)）．Wi-Fi が切れていることを目で確認してください．"
            break
        }

        if ($online) {
            Write-Host "`n==========================================" -ForegroundColor Red
            Write-Host "【警告】インターネット接続が検出されました！" -ForegroundColor Red
            Write-Host "==========================================" -ForegroundColor Red
            Write-Host "PCを完全にオフラインにしてください．" -ForegroundColor Yellow
            Write-Host "Wi-Fiを切断し，Enterキーを押してください．" -ForegroundColor Cyan

            Read-Host | Out-Null
        } else {
            Write-Host "[OK] オフライン環境を確認しました．`n" -ForegroundColor Green
            break
        }
    }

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

        Write-Host "[検知] 本日のキャプチャデータが見つかりました（学籍番号 $studentId）．" -ForegroundColor Green
        Write-Host "既存データを引き継いで再開します．" -ForegroundColor Green

        if (Test-Path -LiteralPath (Join-Path $saveDir 'session.dat')) {
            Stop-WithError -Title 'ネットワーク警告状態が残っています．' `
                -Hint @('TA による解除・確認を受けてください．')
        }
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
        while ($true) {
            $inputId = ConvertTo-HalfWidth (Read-Host '学籍番号を入力して Enter（半角数字8桁）')
            $inputId = $inputId -replace '\s', ''

            if ($inputId -notmatch '^[0-9]{8}$') {
                Write-Host "  エラー：学籍番号は数字8桁です．もう一度入力してください．" -ForegroundColor Red
                continue
            }

            Write-Host ''
            Write-Host "  学籍番号： $inputId" -ForegroundColor Yellow
            if (Read-YesNo '  この番号で正しいですか？ 正しければ Y，やり直すなら N を入力して Enter') {
                $studentId = $inputId
                break
            }
        }
    }
    Write-Log "学籍番号: $studentId"

    # -----------------------------------------------------
    # キャプチャ保存用フォルダ（ここが作れないと撮影できない）
    # -----------------------------------------------------
    if (-not $saveDir) {
        $saveDir = Join-Path $baseDir "${studentId}_${todayStr}"
    }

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
    # 回答用フォルダの決定
    # -----------------------------------------------------
    $answerPathFile = Join-Path $saveDir 'answer_dir.txt'
    $expectedFolderName = "${studentId}_${todayStr}"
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
                    Write-Log "回答用フォルダの移動を検知: $recordedPath -> $answerDir"
                } else {
                    $answerPathProblem = $true
                    Write-Log "前回の回答用フォルダを利用できない: $recordedPath （候補 $($moved.Count) 件）"

                    Write-Host "[警告] 前回の回答用フォルダが見つかりません．" -ForegroundColor Red
                    Write-Host "-> $recordedPath" -ForegroundColor Yellow
                    if ($moved.Count -gt 1) {
                        Write-Host "同じ名前のフォルダが複数あります:" -ForegroundColor Yellow
                        foreach ($m in $moved) { Write-Host "   $m" -ForegroundColor Yellow }
                    }
                    Write-Host "保存先を勝手に変えないため，TAに確認してください（撮影は始めます）．" -ForegroundColor Yellow
                }
            }
        }

        # 既存の回答用フォルダを優先して探す
        if (-not $answerDir -and -not $answerPathProblem) {
            foreach ($root in $candidateRoots) {
                $candidate = Join-Path $root $expectedFolderName

                if (Test-Path -LiteralPath $candidate -PathType Container) {
                    if (Test-WritableFolder $candidate) {
                        $answerDir = $candidate
                    } else {
                        $answerPathProblem = $true

                        Write-Host "[警告] 既存の回答用フォルダに書き込めません．" -ForegroundColor Red
                        Write-Host "-> $candidate" -ForegroundColor Yellow
                    }

                    break
                }
            }
        }

        # 新規作成
        if (-not $answerDir -and -not $answerPathProblem) {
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
            Write-Host "[警告] 回答用フォルダに書き込めません．" -ForegroundColor Red
            Write-Log "書き込めない: $answerDir"
            $answerDir = ''
        }
    } catch {
        Add-Warning "回答用フォルダの準備中にエラー（$($_.Exception.Message)）．"
        $answerDir = ''
    }

    $placeLabel = ''
    if ($answerDir) {
        $placeLabel = Get-PlaceLabel $answerDir
        try {
            Set-Content -LiteralPath $answerPathFile -Value $answerDir -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $saveDir 'answer_place.txt') -Value $placeLabel -Encoding UTF8
        } catch {
            Add-Warning "回答用フォルダの記録に失敗しました（$($_.Exception.Message)）．"
        }
        Write-Log "回答用フォルダ: $answerDir （$placeLabel）"
    }

    # -----------------------------------------------------
    # ZIPから復元する．元ZIPの削除は撮影再開を確認してから行う．
    # -----------------------------------------------------
    $restoredCapture = $false
    if ($pendingRestoreZip) {
        Write-Host "[処理中] 前回のZIPから画像を復元しています..." -ForegroundColor Cyan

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
                ForEach-Object {
                    Copy-Item -LiteralPath $_.FullName `
                        -Destination $saveDir `
                        -Recurse -Force -ErrorAction Stop
                }

            $restoredCapture = $true
            Write-Host '[復元] ZIP から撮影データを復元しました．' -ForegroundColor Green
            Write-Log "ZIP復元: $pendingRestoreZip"
        } catch {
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
    $originCapturePath = Join-Path $PSScriptRoot 'capture.ps1'
    $secureCapturePath = Join-Path $baseDir 'system_core.ps1'
    $pidFile = Join-Path $saveDir 'capture_pid.txt'
    $scriptRecordFile = Join-Path $saveDir 'capture_script.txt'
    $statusFile = Join-Path $saveDir 'capture_status.txt'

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
                -Hint @('CaptureWindows フォルダの中身がそろっているか確認してください．')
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
            Add-Warning "キャプチャ本体を AppData にコピーできなかったため，CaptureWindows の capture.ps1 を直接使います（$($_.Exception.Message)）．"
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
        $captureStartInfo.CreateNoWindow = $true

        $captureProcess = $null
        try {
            $captureProcess = [System.Diagnostics.Process]::Start($captureStartInfo)
            if (-not $captureProcess) { throw '撮影用プロセスを起動できませんでした．' }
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

    $statusInfo = Wait-CaptureReady -Process $captureProcess -StatusPath $statusFile
    switch ($statusInfo['STATE']) {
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

    if ($restoredCapture -and $answerDir -and $statusInfo['STATE'] -eq 'RUNNING') {
        try {
            Remove-Item -LiteralPath $pendingRestoreZip -Force -ErrorAction Stop
            Write-Host '  [再提出] 引き継いだ前回の ZIP を削除しました．' -ForegroundColor Green
            Write-Log "再開後に前回の ZIP を削除: $pendingRestoreZip"
        } catch {
            Add-Warning "前回の ZIP を削除できませんでした（$($_.Exception.Message)）．次回の提出時に整理します．"
        }
    }

    try {
        attrib +h $baseDir | Out-Null
    } catch {}

    # -----------------------------------------------------
    # 最終案内
    # -----------------------------------------------------
    if ($script:Warnings.Count -gt 0) {
        Write-Host ''
        Write-Host '[注意] 起動時の注意事項（撮影は続いています）' -ForegroundColor Yellow
        foreach ($w in $script:Warnings) {
            Write-Host "  - $w" -ForegroundColor Yellow
        }
        Write-Host '  気になる場合は TA にこの画面を見せてください．' -ForegroundColor Yellow
    }

    Write-Host ''
    Write-Host '==================================================' -ForegroundColor Green
    Write-Host '  準備完了！ キャプチャを開始しました' -ForegroundColor Green
    Write-Host '==================================================' -ForegroundColor Green
    if ($captureMode -eq 'LIMITED') {
        Write-Host '  【TA 確認済み・制限モード】画面キャプチャは続いています．' -ForegroundColor Yellow
        Write-Host '  バーのクリック透過や DPI 対応の一部を制限しています．' -ForegroundColor Yellow
    }
    Write-Host ''

    if ($answerDir) {
        if ($restoredCapture) {
            Write-Host '  【再提出】 前回の提出の続きからキャプチャを再開しました．' -ForegroundColor Cyan
            Write-Host '     1. 回答用フォルダのファイルを直して保存する' -ForegroundColor Cyan
            Write-Host '     2. 2_submit.bat を実行 → 新しい空の USB で提出' -ForegroundColor Cyan
            Write-Host '     （次の提出時に新しい ZIP が作られます）' -ForegroundColor DarkGray
            Write-Host ''
        }
        if ($answerMovedFrom) {
            Write-Host '  ※ 回答用フォルダが動かされていたので，見つかった場所を使います．' -ForegroundColor Yellow
            Write-Host '     これ以上は動かさないでください．' -ForegroundColor Yellow
            Write-Host ''
        }
        Write-Host '  解答フォルダは ' -NoNewline
        Write-Host "【 $placeLabel 】" -ForegroundColor Black -BackgroundColor Yellow -NoNewline
        Write-Host ' の中にあります'
        Write-Host "     フォルダ名： $expectedFolderName" -ForegroundColor Yellow
        Write-Host '     （この画面を閉じると，そのフォルダが開きます）'
        Write-Host ''
        Write-Host "  ・解答ファイル（$AnswerExtText）は，提出前にこのフォルダへ入れます"
        Write-Host '  ・このフォルダは 移動しない／名前を変えない'
        Write-Host '  ・画面の上に 緑色のバー が出ていればOK'
        Write-Host "       [$studentId] 試験中: ○枚 (時刻) ｜ 保存先: $placeLabel" -ForegroundColor Green
        Write-Host '  ・提出は 2_submit.bat．提出した後に直すときは，もう一度 1_start.bat から'
        Write-Host ''
        Write-Host "  （TA用）$answerDir" -ForegroundColor DarkGray
    } else {
        Write-Host '  [注意] 解答フォルダを用意できませんでした．' -ForegroundColor Red
        Write-Host '  撮影は続いています．手を挙げて TA を呼んでください．' -ForegroundColor Yellow
    }
    Write-Host ''
    Write-Host '  （この画面を閉じても，キャプチャは続きます）' -ForegroundColor DarkGray
    Write-Log "起動完了 (警告 $($script:Warnings.Count) 件)"

    # 案内を読んでもらってから，本人の Enter で解答フォルダを開く（急にウィンドウが出ないように）
    if ($answerDir) {
        [void](Read-Host '  Enterを押すとこの画面を閉じて解答フォルダを開きます．')
        try {
            Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') `
                -ArgumentList ('"{0}"' -f $answerDir) -ErrorAction Stop
        } catch {
            Write-Host "  フォルダを開けませんでした．自分で開いてください： $answerDir" -ForegroundColor Yellow
            [void](Read-Host '  Enterを押すとこの画面を閉じます．')
        }
    } else {
        [void](Read-Host '  Enterを押すとこの画面を閉じます．')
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
}
