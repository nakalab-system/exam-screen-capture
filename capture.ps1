$ErrorActionPreference = 'Stop'

# =========================================================
# 画面キャプチャ本体（start.ps1 から非表示で起動される）
#   版: 2026.12.06e
#   ・バーの文字色は緑
#   ・バーに解答用フォルダの場所を表示し，フォルダが消えたら赤で警告
#   ・C# の部品（Add-Type）が使えない PC では，TA の承認後に簡易モードで撮影する
# =========================================================
$script:CaptureVersion = '2026.12.06e'

function Get-NowText {
    param([string]$Format)
    # 和暦などの設定に左右されないよう，常に西暦（InvariantCulture）で整形する
    try {
        return (Get-Date).ToString(
            $Format,
            [System.Globalization.CultureInfo]::InvariantCulture
        )
    } catch {
        return (Get-Date -Format $Format)
    }
}

$script:saveDir = ''
$script:statusFile = ''
$script:captureStartTicks = [Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().Ticks

function Write-Status {
    param([string[]]$Lines)
    if (-not $script:statusFile) { return }
    $tempStatus = "$($script:statusFile).$PID.tmp"
    try {
        $all = @("TIME=$(Get-NowText 'yyyy-MM-dd HH:mm:ss')", "VERSION=$script:CaptureVersion", "PID=$PID", "START_TICKS=$script:captureStartTicks") +
            @($Lines -replace '[\r\n]+', ' ')
        if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
            Set-Content -LiteralPath $script:statusFile -Value $all -Encoding UTF8
            return
        }

        Set-Content -LiteralPath $tempStatus -Value $all -Encoding UTF8
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                if ([IO.File]::Exists($script:statusFile)) {
                    [IO.File]::Replace($tempStatus, $script:statusFile, [NullString]::Value)
                } else {
                    [IO.File]::Move($tempStatus, $script:statusFile)
                }
                break
            } catch [IO.IOException] {
                if ($attempt -eq 3) { throw }
                Start-Sleep -Milliseconds 50
            }
        }
    } catch {
        try {
            "[$(Get-NowText 'HH:mm:ss')] 状態ファイル更新失敗: $_" |
                Out-File -LiteralPath (Join-Path $env:TEMP 'capture_debug.log') -Append -Encoding UTF8
        } catch {}
    } finally {
        Remove-Item -LiteralPath $tempStatus -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------
# Win32 部品（DPI対応・クリック透過）．使えなくても続行する
# ---------------------------------------------------------
$script:hasWin32 = $false
$script:win32Error = ''

$win32 = @"
using System;
using System.Runtime.InteropServices;
public class DpiAware {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool IsProcessDPIAware();
}
// The status bar must leave keyboard focus in the start console.
public sealed class CaptureStatusBarForm : System.Windows.Forms.Form {
    protected override bool ShowWithoutActivation { get { return true; } }

    protected override System.Windows.Forms.CreateParams CreateParams {
        get {
            var parameters = base.CreateParams;
            parameters.ExStyle |= Win32.WS_EX_NOACTIVATE;
            return parameters;
        }
    }

    protected override void WndProc(ref System.Windows.Forms.Message message) {
        const int WM_MOUSEACTIVATE = 0x0021;
        const int MA_NOACTIVATEANDEAT = 4;
        if (message.Msg == WM_MOUSEACTIVATE) {
            message.Result = new IntPtr(MA_NOACTIVATEANDEAT);
            return;
        }
        base.WndProc(ref message);
    }
}
public class Win32 {
    public const int WS_EX_NOACTIVATE = 0x08000000;
    public const int WS_EX_LAYERED = 0x80000;
    public const int WS_EX_TRANSPARENT = 0x20;
    public const int GWL_EXSTYLE = -20;
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hwnd, int index);
    [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hwnd, int index, int newStyle);
    [DllImport("user32.dll")] public static extern bool SetLayeredWindowAttributes(IntPtr hwnd, uint crKey, byte bAlpha, uint dwFlags);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    public const int LWA_ALPHA = 0x2;
}
"@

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

function Initialize-Win32 {
    try {
        if (-not ('Win32' -as [type])) {
            Add-Type -TypeDefinition $win32 -ReferencedAssemblies @(
                'System.dll', 'System.Windows.Forms.dll', 'System.Drawing.dll'
            )
        }
        if (-not [DpiAware]::SetProcessDPIAware() -and -not [DpiAware]::IsProcessDPIAware()) {
            throw 'ディスプレイの DPI 対応を有効にできませんでした．'
        }
        $script:hasWin32 = $true
    } catch {
        $script:hasWin32 = $false
        $script:win32Error = $_.Exception.Message
    }
}

try {
    $KEY_FILENAME = "TA_unlock.key"
    $PFX_FILENAME = "ta_unlock.pfx"
    $ALLOWED_CERT_THUMBPRINT = "78B8D5AB594E14DEA918FB22BC126953D26407AC"

    function Normalize-Thumbprint {
        param([string]$s)
        if ([string]::IsNullOrWhiteSpace($s)) { return "" }
        return (($s -replace "[^0-9A-Fa-f]", "").ToUpper())
    }

    function Test-InternetConnectivity {
        if (-not [System.Net.NetworkInformation.NetworkInterface]::GetIsNetworkAvailable()) {
            return $false
        }

        $okGw   = $false
        $okDns  = $false

        try {
            $gw = (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
                   Sort-Object RouteMetric | Select-Object -First 1).NextHop
            if ($gw) {
                $ping  = New-Object System.Net.NetworkInformation.Ping
                $reply = $ping.Send($gw, 1000)
                if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                    $okGw = $true
                }
            }
        } catch {}

        try {
            $profile = Get-NetConnectionProfile -ErrorAction Stop |
                       Where-Object { $_.IPv4Connectivity -eq 'Internet' -or $_.IPv6Connectivity -eq 'Internet' }
            if ($profile) { $okDns = $true }
        } catch {}

        return ($okGw -or $okDns)
    }

    function Get-TaPfxPaths {
        foreach ($drive in [IO.DriveInfo]::GetDrives()) {
            try {
                if ($drive.DriveType -ne 'Removable' -or -not $drive.IsReady) { continue }
                $root = $drive.RootDirectory.FullName
                $pfx = Join-Path $root $PFX_FILENAME
                if ((Test-Path -LiteralPath (Join-Path $root $KEY_FILENAME) -PathType Leaf) -and
                    (Test-Path -LiteralPath $pfx -PathType Leaf)) { $pfx }
            } catch {}
        }
    }

    function Find-AuthorizedTaPfx {
        param([string]$Pin)
        if ([string]::IsNullOrEmpty($Pin)) { return }
        foreach ($path in @(Get-TaPfxPaths)) {
            try {
                $cert = [Security.Cryptography.X509Certificates.X509Certificate2]::new($path, $Pin)
                try {
                    if ($cert.HasPrivateKey -and (Normalize-Thumbprint $cert.Thumbprint) -eq $ALLOWED_CERT_THUMBPRINT) { return $path }
                } finally {
                    $cert.Dispose()
                }
            } catch {}
        }
    }

    $script:lockScreenOpen = $false
    $SESSION_STATE_FILENAME = "session.dat"

    function Show-LockScreen {
        param([string]$Reason = "インターネット接続")
        if ($script:lockScreenOpen) { return }
        $script:lockScreenOpen = $true
        $script:isLocked = $true

        try {
            "$(Get-NowText 'yyyy-MM-dd HH:mm:ss') $Reason" | Out-File -LiteralPath $script:sessionStatePath -Encoding UTF8 -Force
        } catch {}

        try {
            $lockForm = New-Object System.Windows.Forms.Form
            $lockForm.Size = New-Object System.Drawing.Size(980, 600)
            $lockForm.StartPosition = "CenterScreen"
            $lockForm.FormBorderStyle = "None"
            $lockForm.TopMost = $true
            $lockForm.BackColor = [System.Drawing.Color]::MidnightBlue
            $lockForm.ShowInTaskbar = $false
            $lockForm.Opacity = 1.0
            $lockForm.KeyPreview = $true
            $lockForm.Tag = ''

            $lblTitle = New-Object System.Windows.Forms.Label
            $lblTitle.Text = "【警告】${Reason}を検知しました"
            $lblTitle.Font = New-Object System.Drawing.Font("Meiryo UI", 28, [System.Drawing.FontStyle]::Bold)
            $lblTitle.ForeColor = [System.Drawing.Color]::Yellow
            $lblTitle.AutoSize = $true
            $lblTitle.MaximumSize = New-Object System.Drawing.Size(880, 0)
            $lblTitle.Location = New-Object System.Drawing.Point(45, 40)
            $lockForm.Controls.Add($lblTitle)

            $lblMsgStudent = New-Object System.Windows.Forms.Label
            $lblMsgStudent.Text = "ただちにTA（試験監督）を呼んでください．`r`n※TAが到着するまで，PCには一切触れないでください．"
            $lblMsgStudent.Font = New-Object System.Drawing.Font("Meiryo UI", 18, [System.Drawing.FontStyle]::Bold)
            $lblMsgStudent.ForeColor = [System.Drawing.Color]::White
            $lblMsgStudent.AutoSize = $true
            $lblMsgStudent.MaximumSize = New-Object System.Drawing.Size(880, 0)
            $lblMsgStudent.Location = New-Object System.Drawing.Point(50, 140)
            $lockForm.Controls.Add($lblMsgStudent)

            $lblMsgTa = New-Object System.Windows.Forms.Label
            $lblMsgTa.Text = "【TA用操作ガイド】`r`n・「背景を透かす」を長押しすると，背後の画面状況（不正の有無など）を確認できます．`r`n・PC をオフラインにし，Bluetooth をオフにして生成AIを閉じてから警告を解除してください．"
            $lblMsgTa.Font = New-Object System.Drawing.Font("Meiryo UI", 12, [System.Drawing.FontStyle]::Regular)
            $lblMsgTa.ForeColor = [System.Drawing.Color]::LightYellow
            $lblMsgTa.AutoSize = $true
            $lblMsgTa.MaximumSize = New-Object System.Drawing.Size(880, 0)
            $lblMsgTa.Location = New-Object System.Drawing.Point(50, 240)
            $lockForm.Controls.Add($lblMsgTa)

            $lblStatus = New-Object System.Windows.Forms.Label
            $lblStatus.Text = "状態: TA用USB待機中"
            $lblStatus.Font = New-Object System.Drawing.Font("Meiryo UI", 12, [System.Drawing.FontStyle]::Regular)
            $lblStatus.ForeColor = [System.Drawing.Color]::LightGray
            $lblStatus.AutoSize = $true
            $lblStatus.MaximumSize = New-Object System.Drawing.Size(880, 0)
            $lblStatus.Location = New-Object System.Drawing.Point(50, 360)
            $lockForm.Controls.Add($lblStatus)

            $lblPin = New-Object System.Windows.Forms.Label
            $lblPin.Text = "PIN :"
            $lblPin.Font = New-Object System.Drawing.Font("Meiryo UI", 16, [System.Drawing.FontStyle]::Bold)
            $lblPin.ForeColor = [System.Drawing.Color]::White
            $lblPin.AutoSize = $true
            $lblPin.Location = New-Object System.Drawing.Point(50, 440)
            $lockForm.Controls.Add($lblPin)

            $tbPin = New-Object System.Windows.Forms.TextBox
            $tbPin.Font = New-Object System.Drawing.Font("Meiryo UI", 16, [System.Drawing.FontStyle]::Regular)
            $tbPin.Size = New-Object System.Drawing.Size(250, 35)
            $tbPin.Location = New-Object System.Drawing.Point(180, 437)
            $tbPin.UseSystemPasswordChar = $true
            $lockForm.Controls.Add($tbPin)

            $btnSubmit = New-Object System.Windows.Forms.Button
            $btnSubmit.Text = "TA解除を実行"
            $btnSubmit.Font = New-Object System.Drawing.Font("Meiryo UI", 14, [System.Drawing.FontStyle]::Bold)
            $btnSubmit.Size = New-Object System.Drawing.Size(200, 40)
            $btnSubmit.Location = New-Object System.Drawing.Point(450, 435)
            $btnSubmit.BackColor = [System.Drawing.Color]::White
            $btnSubmit.ForeColor = [System.Drawing.Color]::Black
            $lockForm.Controls.Add($btnSubmit)

            $btnPeek = New-Object System.Windows.Forms.Button
            $btnPeek.Text = "背景透過"
            $btnPeek.Font = New-Object System.Drawing.Font("Meiryo UI", 12, [System.Drawing.FontStyle]::Bold)
            $btnPeek.Size = New-Object System.Drawing.Size(240, 40)
            $btnPeek.Location = New-Object System.Drawing.Point(670, 435)
            $btnPeek.BackColor = [System.Drawing.Color]::Gray
            $btnPeek.ForeColor = [System.Drawing.Color]::White
            $lockForm.Controls.Add($btnPeek)

            $btnPeek.Add_MouseDown({ $lockForm.Opacity = 0.1 })
            $btnPeek.Add_MouseUp({   $lockForm.Opacity = 1.0 })
            $btnPeek.Add_MouseLeave({ $lockForm.Opacity = 1.0 })

            $taControls = @($lblPin, $tbPin, $lblMsgTa, $btnSubmit, $btnPeek)
            foreach ($control in $taControls) { $control.Visible = $false }
            $lockForm.AcceptButton = $null

            $lockForm.Add_KeyDown({
                param($sender, $eventArgs)
                if ($eventArgs.Control -and $eventArgs.Shift -and -not $eventArgs.Alt -and
                    $eventArgs.KeyCode -eq [Windows.Forms.Keys]::F12 -and -not $script:unlockBusy) {
                    $eventArgs.SuppressKeyPress = $true
                    if ($lockForm.Tag) { return }
                    if (-not @(Get-TaPfxPaths).Count) {
                        $lblStatus.Text = 'TA 用 USB を確認してください．'
                        return
                    }
                    $lblPin.Visible = $true
                    $tbPin.Visible = $true
                    $btnSubmit.Text = '認証する'
                    $btnSubmit.Visible = $true
                    $lockForm.AcceptButton = $btnSubmit
                    $lblStatus.Text = 'TA 用 PIN を入力してください．'
                    [void]$tbPin.Focus()
                }
            })

            $script:unlockBusy = $false

            $btnSubmit.Add_Click({
                if ($script:unlockBusy) { return }

                $script:unlockBusy = $true
                $btnSubmit.Enabled = $false

                try {
                    if (-not $lockForm.Tag) {
                        $lockForm.Tag = [string](Find-AuthorizedTaPfx -Pin $tbPin.Text)
                        $tbPin.Clear()
                        if (-not $lockForm.Tag) {
                            $lblStatus.Text = 'TA 用 USB と PIN を確認してください．'
                            $lblStatus.ForeColor = [Drawing.Color]::LightPink
                            [void]$tbPin.Focus()
                            return
                        }

                        $lblPin.Visible = $false
                        $tbPin.Visible = $false
                        $lblMsgTa.Visible = $true
                        $btnPeek.Visible = $true
                        $btnSubmit.Text = '警告を解除する'
                        $lblStatus.Text = 'TA の認証を確認しました．'
                        $lblStatus.ForeColor = [Drawing.Color]::LightGreen
                        return
                    }

                    if ($lockForm.Tag -notin @(Get-TaPfxPaths)) {
                        $lockForm.Tag = ''
                        foreach ($control in $taControls) { $control.Visible = $false }
                        $lockForm.AcceptButton = $null
                        $lblStatus.Text = 'TA 用 USB を確認してから認証し直してください．'
                        return
                    }
                    if (Test-InternetConnectivity) {
                        $lblStatus.Text = 'PC をオフラインにしてから解除してください．'
                        $lblStatus.ForeColor = [Drawing.Color]::LightPink
                        return
                    }
                    if ((Get-ExamBluetoothState) -eq 'On' -or @(Get-ExamAiApplications).Count -gt 0) {
                        $lblStatus.Text = 'Bluetooth をオフにし，生成AIを閉じてから解除してください．'
                        $lblStatus.ForeColor = [Drawing.Color]::LightPink
                        return
                    }
                    $script:isLocked = $false
                    $lockForm.Close()
                } catch {
                    $lblStatus.Text = '解除を確認できません．TA が状態を確認してください．'
                    $lblStatus.ForeColor = [Drawing.Color]::LightPink
                } finally {
                    $script:unlockBusy = $false
                    $btnSubmit.Enabled = $true
                }
            })

            $lockForm.Add_FormClosing({
                if ($script:isLocked) { $_.Cancel = $true }
            })

            $lockForm.Add_Shown({
                $lockForm.Activate()
                [void]$lockForm.Focus()
                if ($script:hasWin32) {
                    try { [void][Win32]::SetForegroundWindow($lockForm.Handle) } catch {}
                }
            })

            [void]$lockForm.ShowDialog()
            if (-not $script:isLocked) {
                $networkLog = Join-Path $script:saveDir 'network_warning.log'
                if (Test-Path -LiteralPath $networkLog -PathType Leaf) {
                    try {
                        $ackHash = (Get-FileHash -LiteralPath $networkLog -Algorithm SHA256 -ErrorAction Stop).Hash
                        Set-Content -LiteralPath (Join-Path $script:saveDir 'network_warning_ack.txt') -Value $ackHash -Encoding ASCII -ErrorAction Stop
                    } catch {}
                }
                Remove-Item -LiteralPath $script:sessionStatePath -Force -ErrorAction SilentlyContinue
            }
        } finally {
            $script:lockScreenOpen = $false
        }
    }


    # -----------------------------------------------------
    # 今日のセッションフォルダを探す（日付は必ず西暦）
    # -----------------------------------------------------
    $script:baseDir  = "$env:LOCALAPPDATA\Microsoft\CaptureSystem"
    $todayStr        = Get-NowText 'yyyy_MM_dd'
    $targetFolder    = $null
    $foundStudentId  = ""

    $allFolders = @(Get-ChildItem -Path $script:baseDir -Directory -Force -ErrorAction SilentlyContinue)

    foreach ($f in $allFolders) {
        if ($f.Name -match "^([0-9]{8})_($todayStr)$") {
            $sid = $matches[1]
            if (Test-Path (Join-Path -Path $f.FullName -ChildPath "student_id.txt")) {
                $targetFolder   = $f
                $foundStudentId = $sid
                break
            }
        }
    }

    if (-not $targetFolder) {
        throw "本日（$todayStr）のセッションフォルダが見つかりません．"
    }

    $script:saveDir    = $targetFolder.FullName
    $script:statusFile = Join-Path $script:saveDir 'capture_status.txt'
    $script:sessionStatePath = Join-Path $script:saveDir $SESSION_STATE_FILENAME
    if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
        throw 'PowerShell が制限モードのため，キャプチャを実行できません．TA を呼んでください．'
    }
    Write-Status @('STATE=STARTING')

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    Initialize-Win32

    $script:studentId  = $foundStudentId
    $script:exitMarker = Join-Path $env:LOCALAPPDATA "Microsoft\CaptureSystemSubmissionHistory\$($targetFolder.Name)\exit.confirmed"
    $script:imageNamePattern = '^' + [regex]::Escape($script:studentId) + '_([0-9]{3,})_([0-9]{6})\.jpg$'
    [int]$script:captureCount = 0
    $script:lastCaptureTime = $null
    $lastCaptureStamp = ''
    foreach ($image in @(Get-ChildItem -LiteralPath $script:saveDir -File -Filter '*.jpg' -ErrorAction SilentlyContinue)) {
        if ($image.Name -match $script:imageNamePattern -and [int]$Matches[1] -gt $script:captureCount) {
            $script:captureCount = [int]$Matches[1]
            $lastCaptureStamp = $Matches[2]
        }
    }
    $restoredTime = [datetime]::MinValue
    if ($lastCaptureStamp -and [datetime]::TryParseExact($lastCaptureStamp, 'HHmmss',
            [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::NoCurrentDateDefault,
            [ref]$restoredTime)) {
        $script:lastCaptureTime = $restoredTime
    }
    $script:examChallenge = ''
    $examPath = Join-Path $script:saveDir 'capture_exam_session.json'
    if (Test-Path -LiteralPath $examPath -PathType Leaf) {
        $exam = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($examPath)) -ErrorAction Stop
        if ($exam.version -ne 1 -or $exam.challenge -cnotmatch '^[0-9A-F]{16}$' -or
            $exam.exam_date -ne (Get-NowText 'yyyy-MM-dd')) {
            throw '試験コード設定を確認できません．'
        }
        $script:examChallenge = [string]$exam.challenge
    }
    # 試験コードはバーの末尾に出す（学籍番号と時刻は先頭のまま．試験後の検査はその部分を読む）．
    # 未設定のときも「未設定」と出し，表示がないことを正常に見せない．
    $script:examBarSuffix = ' ｜ 試験コード: 未設定'
    if ($script:examChallenge) { $script:examBarSuffix = " ｜ 試験コード: $script:examChallenge" }

    # -----------------------------------------------------
    # 解答用フォルダの場所（start.ps1 が記録したもの）
    # -----------------------------------------------------
    $script:answerDirFile   = Join-Path $script:saveDir 'answer_dir.txt'
    $script:answerPlaceFile = Join-Path $script:saveDir 'answer_place.txt'
    $script:answerDir       = ''
    $script:placeLabel      = ''
    $script:folderMissing   = $false

    function Update-AnswerInfo {
        try {
            if (Test-Path -LiteralPath $script:answerDirFile -PathType Leaf) {
                $script:answerDir = ([string](Get-Content -LiteralPath $script:answerDirFile -Raw)).Trim()
            }
        } catch {}
        try {
            if (Test-Path -LiteralPath $script:answerPlaceFile -PathType Leaf) {
                $script:placeLabel = ([string](Get-Content -LiteralPath $script:answerPlaceFile -Raw)).Trim()
            }
        } catch {}
        if (-not $script:placeLabel) { $script:placeLabel = '解答用フォルダ' }
    }
    Update-AnswerInfo

    $script:answerNoticeUntil = [datetime]::MinValue
    $script:nextFolderNoticeCheck = [datetime]::MinValue
    $script:shownAnswerNotice = ''
    $script:answerNoticePath = Join-Path $script:saveDir 'answer_open_notice.flag'
    $script:answerNoticeReceipt = Join-Path $script:saveDir 'answer_open_notice.shown'

    function Update-AnswerOpenNotice {
        param([datetime]$Now)
        if ($script:examBarWarning -or $script:folderMissing) { return }
        try {
            if (-not [IO.File]::Exists($script:answerNoticePath)) { return }
            $written = [IO.File]::GetLastWriteTimeUtc($script:answerNoticePath)
            if ($written -lt $Now.ToUniversalTime().AddSeconds(-30)) { return }
            $token = [IO.File]::ReadAllText($script:answerNoticePath)
            if ($token -cnotmatch '^[0-9a-f]{32}$' -or $token -ceq $script:shownAnswerNotice) { return }

            $script:answerNoticeUntil = $Now.AddSeconds(5)
            Update-CaptureBar -Now $Now
            if (-not $script:barForm.Visible) { $script:barForm.Visible = $true }
            if ($script:hasWin32) {
                [void][Win32]::SetLayeredWindowAttributes($script:barForm.Handle, 0, 255, [Win32]::LWA_ALPHA)
            }
            $script:barForm.Refresh()
            $script:shownAnswerNotice = $token
            [IO.File]::WriteAllText($script:answerNoticeReceipt, $token)
        } catch {
            # 書き込みの途中で読んだ場合などには，次のタイマーで再確認する．
        }
    }

    function Get-BarText {
        param([datetime]$Now)
        if ($script:examBarWarning) {
            return "[$($script:studentId)] $script:examBarWarning （$($script:captureCount)枚）"
        }
        if ($script:folderMissing) {
            return ("[{0}] ！解答用フォルダが元の場所にありません → 手を挙げてTAへ（撮影は継続中 {1}枚）" -f
                $script:studentId, $script:captureCount)
        }
        if ($Now -lt $script:answerNoticeUntil) {
            return "[$($script:studentId)] 解答用フォルダを開きました．"
        }
        $timeText = '--:--:--'
        if ($null -ne $script:lastCaptureTime) {
            $timeText = $script:lastCaptureTime.ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
        }
        $place = $script:placeLabel
        $text = "[{0}] 試験中: {1}枚 ({2}) ｜ 保存先: {3}{4}" -f $script:studentId, $script:captureCount, $timeText, $place, $script:examBarSuffix
        # 画面の幅に収まらないときは，保存先の名前だけを短くする（学籍番号・枚数・時刻・試験コードは削らない）．
        try {
            $limit = [Windows.Forms.Screen]::PrimaryScreen.Bounds.Width - 40
            while ($place.Length -gt 6 -and [Windows.Forms.TextRenderer]::MeasureText($text, $script:barFont).Width -gt $limit) {
                $place = $place.Substring(0, $place.Length - 2) + '…'
                $place = $place.Replace('……', '…')
                $text = "[{0}] 試験中: {1}枚 ({2}) ｜ 保存先: {3}{4}" -f $script:studentId, $script:captureCount, $timeText, $place, $script:examBarSuffix
            }
            if ([Windows.Forms.TextRenderer]::MeasureText($text, $script:barFont).Width -gt $limit) {
                # それでも収まらなければ保存先の欄を省く（保存先は起動画面と提出画面にも出る）．
                $text = "[{0}] 試験中: {1}枚 ({2}){3}" -f $script:studentId, $script:captureCount, $timeText, $script:examBarSuffix
            }
        } catch {}
        return $text
    }

    # -----------------------------------------------------
    # 上部のバー
    # -----------------------------------------------------
    $script:barFont = New-Object System.Drawing.Font("Meiryo UI", 9, [System.Drawing.FontStyle]::Bold)

    if ('CaptureStatusBarForm' -as [type]) {
        $script:barForm = New-Object CaptureStatusBarForm
    } else {
        $script:barForm = New-Object System.Windows.Forms.Form
    }
    # このフォームは文字の実測値から高さを決める．表示時にフォーム側で再拡大しない．
    $script:barForm.AutoScaleMode   = 'None'
    $script:barForm.FormBorderStyle = 'None'
    $fontHeight = [Windows.Forms.TextRenderer]::MeasureText('あ', $script:barFont).Height
    $script:barForm.Height = [Math]::Max(24, $fontHeight + 8)
    $script:barForm.TopMost         = $true
    $script:barForm.ShowInTaskbar   = $false
    $script:barForm.StartPosition   = "Manual"
    $script:barForm.BackColor       = [System.Drawing.Color]::Black

    $script:label = New-Object System.Windows.Forms.Label
    $script:label.ForeColor  = [System.Drawing.Color]::Lime
    $script:label.Dock       = "Fill"
    $script:label.TextAlign  = "MiddleCenter"
    $script:label.Font       = $script:barFont
    $script:barForm.Controls.Add($script:label)

    function Update-CaptureBar {
        param([datetime]$Now)

        $text = Get-BarText -Now $Now
        if ($script:label.Text -ceq $text) { return }
        if ($script:examBarWarning -or $script:folderMissing) {
            $script:barForm.BackColor = [Drawing.Color]::DarkRed
            $script:label.ForeColor = [Drawing.Color]::Yellow
        } else {
            $script:barForm.BackColor = [Drawing.Color]::Black
            $script:label.ForeColor = [Drawing.Color]::Lime
        }
        $bounds = [Windows.Forms.Screen]::PrimaryScreen.Bounds
        $textWidth = [Windows.Forms.TextRenderer]::MeasureText($text, $script:barFont).Width
        $width = [Math]::Min($bounds.Width, $textWidth + 30)
        $script:barForm.Width = $width
        $script:barForm.Left = $bounds.Left + [int](($bounds.Width - $width) / 2)
        $script:barForm.Top = $bounds.Top
        $script:label.Text = $text
    }

    Update-CaptureBar -Now (Get-Date)

    $script:barForm.Add_FormClosing({ $_.Cancel = $true })

    if ($script:hasWin32) {
        $originalStyle = $null
        try {
            $handle = $script:barForm.Handle
            $originalStyle = [Win32]::GetWindowLong($handle, [Win32]::GWL_EXSTYLE)
            $barFlags = [Win32]::WS_EX_LAYERED -bor [Win32]::WS_EX_TRANSPARENT -bor [Win32]::WS_EX_NOACTIVATE
            [void][Win32]::SetWindowLong($handle, [Win32]::GWL_EXSTYLE, ($originalStyle -bor $barFlags))
            $currentStyle = [Win32]::GetWindowLong($handle, [Win32]::GWL_EXSTYLE)
            if (($currentStyle -band $barFlags) -ne $barFlags -or
                -not [Win32]::SetLayeredWindowAttributes($handle, 0, 210, [Win32]::LWA_ALPHA)) {
                throw '撮影用バーのクリック透過を設定できませんでした．'
            }
        } catch {
            $script:hasWin32 = $false
            $script:win32Error = $_.Exception.Message
            if ($null -ne $originalStyle) {
                try { [void][Win32]::SetWindowLong($handle, [Win32]::GWL_EXSTYLE, $originalStyle) } catch {}
            }
        }
    }

    $captureMode = 'NORMAL'
    $win32Status = 'OK'
    if (-not $script:hasWin32) {
        $captureMode = 'LIMITED'
        $win32Status = "NG: $script:win32Error"
        Write-Status @('STATE=NEEDS_TA', 'MODE=LIMITED', "WIN32=$win32Status")
        if (-not [Console]::IsInputRedirected) {
            throw '簡易モードの承認は 1_start.bat から行ってください．'
        }
        # The launching process passes the PIN through redirected standard input.
        $approvalPin = [Console]::In.ReadLine()
        try {
            if (-not (Find-AuthorizedTaPfx -Pin $approvalPin) -or
                (Test-Path -LiteralPath $script:sessionStatePath) -or (Test-InternetConnectivity)) {
                throw '簡易モードでの撮影に必要な TA の承認が確認できませんでした．'
            }
        } finally {
            $approvalPin = $null
        }
        Write-Status @('STATE=STARTING', 'MODE=LIMITED', "WIN32=$win32Status")

        # 半透明にし，マウスが乗ったら数秒だけ隠す
        $script:barForm.Opacity = 0.82
    }
    $script:barForm.Show()
    $script:barForm.Refresh()

    $script:hideUntil = [datetime]::MinValue
    $hoverTimer = New-Object System.Windows.Forms.Timer
    $hoverTimer.Interval = 100
    $hoverTimer.Add_Tick({
        $now = Get-Date
        if ($now -ge $script:nextFolderNoticeCheck) {
            $script:nextFolderNoticeCheck = $now.AddMilliseconds(250)
            Update-AnswerOpenNotice -Now $now
        }
        $pt      = [System.Windows.Forms.Cursor]::Position
        $isHover = ($pt.X -ge $script:barForm.Left -and $pt.X -le ($script:barForm.Left + $script:barForm.Width) -and
                    $pt.Y -ge $script:barForm.Top  -and $pt.Y -le ($script:barForm.Top  + $script:barForm.Height))
        $showAnswerNotice = $now -lt $script:answerNoticeUntil -and -not $script:examBarWarning -and -not $script:folderMissing
        if ($script:hasWin32) {
            [void][Win32]::SetWindowPos($script:barForm.Handle, -1, 0, 0, 0, 0, 19)
            if ($showAnswerNotice) {
                [void][Win32]::SetLayeredWindowAttributes($script:barForm.Handle, 0, 255, [Win32]::LWA_ALPHA)
            } elseif ($isHover) {
                [void][Win32]::SetLayeredWindowAttributes($script:barForm.Handle, 0, 10,  [Win32]::LWA_ALPHA)
            } else {
                [void][Win32]::SetLayeredWindowAttributes($script:barForm.Handle, 0, 210, [Win32]::LWA_ALPHA)
            }
        } else {
            if ($showAnswerNotice) {
                if (-not $script:barForm.Visible) { $script:barForm.Visible = $true }
            } elseif ($isHover -and $script:barForm.Visible) {
                $script:barForm.Visible = $false
                $script:hideUntil = $now.AddSeconds(3)
            } elseif (-not $script:barForm.Visible -and $now -ge $script:hideUntil) {
                $script:barForm.Visible = $true
                $script:barForm.TopMost = $true
            }
        }
    })
    $hoverTimer.Start()

    # -----------------------------------------------------
    # 撮影（1〜59秒のランダム間隔）
    # -----------------------------------------------------
    function Draw-CaptureExamStamp {
        param($Graphics, [int]$ScreenWidth, [int]$ScreenHeight, [string]$Name)
        $encoder = [Text.Encoding]::ASCII
        $hasher = [Security.Cryptography.SHA256]::Create()
        try {
            $digest = [BitConverter]::ToString($hasher.ComputeHash($encoder.GetBytes("$script:examChallenge|$Name"))).Replace('-', '')
        } finally {
            $hasher.Dispose()
        }
        $hex = 'D3' + $digest.Substring(0, 12) + '2C'
        $Graphics.FillRectangle([Drawing.Brushes]::Black, 0, $ScreenHeight, $ScreenWidth, 28)
        for ($i = 0; $i -lt $hex.Length; $i++) {
            $value = [Convert]::ToInt32([string]$hex[$i], 16)
            for ($bit = 0; $bit -lt 4; $bit++) {
                if ($value -band (8 -shr $bit)) {
                    $x = 8 + (4 * $i + $bit) * 5
                    $Graphics.FillRectangle([Drawing.Brushes]::White, $x, $ScreenHeight + 10, 5, 12)
                }
            }
        }
        $Graphics.DrawString("試験コード: $script:examChallenge", $script:barFont, [Drawing.Brushes]::White,
            [single]340, [single]($ScreenHeight + 5))
    }

    function Save-CaptureImage {
        param([datetime]$Now)

        $minX = 0; $minY = 0; $maxX = 0; $maxY = 0
        foreach ($screen in [System.Windows.Forms.Screen]::AllScreens) {
            if ($screen.Bounds.X -lt $minX) { $minX = $screen.Bounds.X }
            if ($screen.Bounds.Y -lt $minY) { $minY = $screen.Bounds.Y }
            if (($screen.Bounds.X + $screen.Bounds.Width) -gt $maxX) { $maxX = ($screen.Bounds.X + $screen.Bounds.Width) }
            if (($screen.Bounds.Y + $screen.Bounds.Height) -gt $maxY) { $maxY = ($screen.Bounds.Y + $screen.Bounds.Height) }
        }
        $totalW = $maxX - $minX; $totalH = $maxY - $minY

        if ($totalW -eq 0 -or $totalH -eq 0) {
            $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
            $totalW = $bounds.Width; $totalH = $bounds.Height
            $minX = $bounds.X; $minY = $bounds.Y
        }

        $boundsSize = New-Object System.Drawing.Size($totalW, $totalH)
        $height = $totalH
        if ($script:examChallenge) {
            if ($totalW -lt 328) { throw '試験コードを撮影画像に記録できる画面幅がありません．' }
            $height += 28
        }
        $bmp = New-Object System.Drawing.Bitmap($totalW, $height)
        $graphics = $null
        $tempPath = $null
        try {
            $graphics = [System.Drawing.Graphics]::FromImage($bmp)
            $graphics.CopyFromScreen($minX, $minY, 0, 0, $boundsSize)

            $nextCount = $script:captureCount + 1
            $timestamp = $Now.ToString('HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
            $fileName = '{0}_{1:D3}_{2}.jpg' -f $script:studentId, $nextCount, $timestamp
            $filePath = Join-Path $script:saveDir $fileName
            if ($script:examChallenge) {
                Draw-CaptureExamStamp -Graphics $graphics -ScreenWidth $totalW -ScreenHeight $totalH -Name $fileName
            }
            $tempPath = Join-Path $script:saveDir ('.capture_' + [guid]::NewGuid().ToString('N') + '.partial')
            $bmp.Save($tempPath, [System.Drawing.Imaging.ImageFormat]::Jpeg)
            [IO.File]::Move($tempPath, $filePath)
            $script:captureCount = $nextCount
            $script:lastCaptureTime = $Now
        } finally {
            if ($graphics) { $graphics.Dispose() }
            $bmp.Dispose()
            if ($tempPath -and [IO.File]::Exists($tempPath)) {
                Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
            }
        }
    }

    $captureTimer = New-Object System.Windows.Forms.Timer
    $captureTimer.Interval = 1000
    $captureTimer.Add_Tick({
        $now = Get-Date
        Stop-WhenCaptureEnds -Now $now
        if ($now -ge $script:nextCaptureTime) {
            try {
                Save-CaptureImage -Now $now
            } catch {
                try {
                    "Capture Error at $(Get-NowText 'yyyy-MM-dd HH:mm:ss'): $_" | Out-File "$script:saveDir\capture_error.log" -Append -Encoding UTF8
                } catch {}
            }
            $script:nextCaptureTime = $now.AddSeconds((Get-Random -Minimum 1 -Maximum 60))
        }
        Update-CaptureBar -Now $now
    })

    # -----------------------------------------------------
    # 解答用フォルダが元の場所にあるか（5秒ごと）
    # -----------------------------------------------------
    $folderTimer = New-Object System.Windows.Forms.Timer
    $folderTimer.Interval = 5000
    $folderTimer.Add_Tick({
        try {
            Update-AnswerInfo
            $missing = $false
            if ($script:answerDir) {
                $missing = -not (Test-Path -LiteralPath $script:answerDir -PathType Container)
            }
            if ($missing -and -not $script:folderMissing) {
                try {
                    "[$(Get-NowText 'HH:mm:ss')] 解答用フォルダが見つからない: $script:answerDir" | Out-File "$script:saveDir\folder_warning.log" -Append -Encoding UTF8
                } catch {}
            }
            $script:folderMissing = $missing
            Update-CaptureBar -Now (Get-Date)
        } catch {}
    })
    $folderTimer.Start()

    # -----------------------------------------------------
    # ネットワーク監視
    # -----------------------------------------------------
    $script:nextPingTime = Get-Date
    $networkTimer = New-Object System.Windows.Forms.Timer
    $networkTimer.Interval = 500
    $networkTimer.Add_Tick({
        $now = Get-Date
        if ($now -ge $script:nextPingTime -and -not $script:lockScreenOpen) {
            try {
                if (Test-InternetConnectivity) {
                    try {
                        "[$(Get-NowText 'HH:mm:ss')] インターネット接続を検知" | Out-File "$script:saveDir\network_warning.log" -Append -Encoding UTF8
                    } catch {}
                    Show-LockScreen
                }
            } catch {}
            $script:nextPingTime = (Get-Date).AddSeconds((Get-Random -Minimum 1 -Maximum 11))
        }
    })
    $script:examBarWarning = ''
    $script:examViolationSince = @{}
    $script:examPolicyClock = [Diagnostics.Stopwatch]::StartNew()
    $examPolicyTimer = New-Object System.Windows.Forms.Timer
    $examPolicyTimer.Interval = 1000
    $examPolicyTimer.Add_Tick({
        if ($script:lockScreenOpen) { return }
        try {
            $bluetooth = Get-ExamBluetoothState
            if ($bluetooth -eq 'Unknown' -and -not $script:examRadioWarningLogged) {
                $script:examRadioWarningLogged = $true
                "[$(Get-NowText 'HH:mm:ss')] Bluetooth の状態を自動確認できません" |
                    Out-File (Join-Path $script:saveDir 'exam_policy_warning.log') -Append -Encoding UTF8 -ErrorAction SilentlyContinue
            }
            $active = [ordered]@{
                '生成AI' = @(Get-ExamAiApplications).Count -gt 0
                'Bluetooth' = $bluetooth -eq 'On'
            }
            $time = $script:examPolicyClock.Elapsed.TotalSeconds
            $messages = @()
            $overdue = @()
            foreach ($reason in $active.Keys) {
                if (-not $active[$reason]) {
                    $script:examViolationSince.Remove($reason)
                    continue
                }
                if (-not $script:examViolationSince.ContainsKey($reason)) { $script:examViolationSince[$reason] = $time }
                if ($reason -eq '生成AI') { $messages += '生成AIを閉じてください' }
                else { $messages += 'Bluetooth をオフにしてください' }
                if (($time - $script:examViolationSince[$reason]) -ge 30) { $overdue += $reason }
            }
            $script:examBarWarning = $messages -join ' ／ '
            Update-CaptureBar -Now (Get-Date)
            if ($overdue.Count) {
                $reason = $overdue -join '・'
                "[$(Get-NowText 'HH:mm:ss')] 30秒以上継続: $reason" |
                    Out-File (Join-Path $script:saveDir 'exam_policy_warning.log') -Append -Encoding UTF8 -ErrorAction SilentlyContinue
                Show-LockScreen -Reason $reason
                $script:examViolationSince.Clear()
            }
        } catch {}
    })

    function Stop-WhenCaptureEnds {
        param([datetime]$Now)
        $dateText = $Now.ToString('yyyy_MM_dd', [System.Globalization.CultureInfo]::InvariantCulture)
        $dateRolledOver = [string]::CompareOrdinal($dateText, $todayStr) -gt 0
        $exitConfirmed = [IO.File]::Exists($script:exitMarker)
        if (-not $dateRolledOver -and -not $exitConfirmed) { return }

        $reason = 'DATE_ROLLOVER'
        $deleteImages = $dateRolledOver
        if ($exitConfirmed -and -not $dateRolledOver) {
            $reason = 'EXIT_CONFIRMED'
            try {
                $exitRequest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($script:exitMarker)) -ErrorAction Stop
                $deleteImages = $exitRequest.delete_images -eq $true
            } catch {}
        }
        $cleanupErrors = @()
        foreach ($file in @('capture_pid.txt', 'answer_open_notice.flag', 'answer_open_notice.shown')) {
            $path = Join-Path $script:saveDir $file
            if ([IO.File]::Exists($path)) {
                Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue -ErrorVariable +cleanupErrors
            }
        }
        $temporary = @(Get-ChildItem -LiteralPath $script:saveDir -File -Force -ErrorAction SilentlyContinue -ErrorVariable +cleanupErrors |
            Where-Object {
                -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
                ($_.Name -match '^\.capture_[a-f0-9]{32}\.partial$' -or ($deleteImages -and $_.Name -match $script:imageNamePattern))
            })
        foreach ($file in $temporary) {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue -ErrorVariable +cleanupErrors
        }
        Write-Status @('STATE=STOPPED', "REASON=$reason", "CLEANUP_ERRORS=$($cleanupErrors.Count)")
        # TA のモーダル画面が開いていても撮影プロセスは終了する．
        [Environment]::Exit(0)
    }

    # 画像を実際に保存できたことを確認してから，起動完了を知らせる．
    $firstCaptureTime = Get-Date
    Stop-WhenCaptureEnds -Now $firstCaptureTime
    Save-CaptureImage -Now $firstCaptureTime
    Update-CaptureBar -Now $firstCaptureTime
    $script:nextCaptureTime = $firstCaptureTime.AddSeconds((Get-Random -Minimum 1 -Maximum 60))
    $captureTimer.Start()
    $networkTimer.Start()
    $examPolicyTimer.Start()
    Write-Status @('STATE=RUNNING', "MODE=$captureMode", "WIN32=$win32Status", 'SNAPSHOT=ATOMIC', 'FOLDER_NOTICE=ACK')

    [System.Windows.Forms.Application]::Run($script:barForm)

} catch {
    $msg = "$($_.Exception.Message)"
    try {
        (Get-NowText 'yyyy-MM-dd HH:mm:ss') + " Fatal: $msg" | Out-File "$env:TEMP\capture_debug.log" -Append -Encoding UTF8
    } catch {}
    Write-Status @('STATE=FATAL', "ERROR=$msg")
    exit 1
}
