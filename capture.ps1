param(
    # 診断用：起動に必要な部品が使えるかだけ確認して終了する（start.ps1 が失敗時に使う）
    [switch]$SelfTest
)
$ErrorActionPreference = 'Stop'

# =========================================================
# 画面キャプチャ本体（start.ps1 から非表示で起動される）
#   版: 2026.12.02e
#   ・バーの文字色は緑（旧版は水色）
#   ・バーに回答用フォルダの場所を表示し，フォルダが消えたら赤で警告
#   ・C# の部品（Add-Type）が使えない PC では，TA の承認後に簡易モードで撮影する
# =========================================================
$script:CaptureVersion = '2026.12.02j'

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

function Write-Status {
    param([string[]]$Lines)
    if (-not $script:statusFile) { return }
    $tempStatus = "$($script:statusFile).$PID.tmp"
    try {
        $all = @("TIME=$(Get-NowText 'yyyy-MM-dd HH:mm:ss')", "VERSION=$script:CaptureVersion", "PID=$PID") +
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

# ---------------------------------------------------------
# 診断モード
# ---------------------------------------------------------
if ($SelfTest) {
    Write-Output "LanguageMode=$($ExecutionContext.SessionState.LanguageMode)"
    if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') { exit 1 }
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        Write-Output 'Forms=OK'
    } catch {
        Write-Output "Forms=NG: $($_.Exception.Message)"
    }
    Initialize-Win32
    if ($script:hasWin32) {
        Write-Output 'Win32=OK'
    } else {
        Write-Output "Win32=NG: $script:win32Error"
    }
    try {
        $bmpT = New-Object System.Drawing.Bitmap(16, 16)
        $gT = [System.Drawing.Graphics]::FromImage($bmpT)
        $gT.CopyFromScreen(0, 0, 0, 0, (New-Object System.Drawing.Size(16, 16)))
        $gT.Dispose(); $bmpT.Dispose()
        Write-Output 'ScreenCopy=OK'
    } catch {
        Write-Output "ScreenCopy=NG: $($_.Exception.Message)"
    }
    exit 0
}

try {
    $KEY_FILENAME = "TA_unlock.key"
    $PFX_FILENAME = "ta_unlock.pfx"
    $ALLOWED_CERT_THUMBPRINT = "78B8D5AB594E14DEA918FB22BC126953D26407AC"
    $REQUIRE_PIN = $true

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

    function Test-TaUsbUnlock {
        param([string]$Pin)
        try {
            $target = Normalize-Thumbprint $ALLOWED_CERT_THUMBPRINT
            if ([string]::IsNullOrWhiteSpace($target)) { return $false }

            $drives = [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Removable' -and $_.IsReady }
            foreach ($d in $drives) {
                $root    = $d.RootDirectory.FullName
                $keyPath = Join-Path $root $KEY_FILENAME
                $pfxPath = Join-Path $root $PFX_FILENAME

                if (-not (Test-Path $keyPath)) { continue }
                if (-not (Test-Path $pfxPath)) { continue }

                $cert = $null
                try {
                    $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($pfxPath, $Pin)
                    $tp = Normalize-Thumbprint $cert.Thumbprint
                    if ($cert.HasPrivateKey -and $tp -eq $target) { return $true }
                } catch {
                    continue
                } finally {
                    if ($cert) { $cert.Dispose() }
                }
            }
        } catch {}
        return $false
    }

    function Request-LimitedModeApproval {
        $approvalForm = New-Object System.Windows.Forms.Form
        try {
            $approvalForm.Text = 'キャプチャの簡易モード（TA の承認が必要）'
            $approvalForm.ClientSize = New-Object System.Drawing.Size(590, 190)
            $approvalForm.StartPosition = 'CenterScreen'
            $approvalForm.FormBorderStyle = 'FixedDialog'
            $approvalForm.MaximizeBox = $false
            $approvalForm.MinimizeBox = $false
            $approvalForm.TopMost = $true

            $message = New-Object System.Windows.Forms.Label
            $message.Location = New-Object System.Drawing.Point(18, 18)
            $message.Size = New-Object System.Drawing.Size(554, 72)
            $message.Text = "撮影用バーの一部の機能が使えません．手を挙げて TA を呼んでください．`r`n" +
                "TA は PC がオフラインであることを確認してから，TA 用 USB を挿し，PIN を入力してください．`r`n" +
                '承認後は，撮影した画像に画面全体が写っていることを確認してください．'
            $approvalForm.Controls.Add($message)

            $pinBox = New-Object System.Windows.Forms.TextBox
            $pinBox.Location = New-Object System.Drawing.Point(18, 95)
            $pinBox.Width = 150
            $pinBox.UseSystemPasswordChar = $true
            $approvalForm.Controls.Add($pinBox)

            $approveButton = New-Object System.Windows.Forms.Button
            $approveButton.Text = 'TA 承認'
            $approveButton.Location = New-Object System.Drawing.Point(182, 92)
            $approveButton.Size = New-Object System.Drawing.Size(120, 29)
            $approvalForm.Controls.Add($approveButton)
            $approvalForm.AcceptButton = $approveButton

            $resultLabel = New-Object System.Windows.Forms.Label
            $resultLabel.Location = New-Object System.Drawing.Point(18, 137)
            $resultLabel.Size = New-Object System.Drawing.Size(554, 38)
            $resultLabel.ForeColor = [System.Drawing.Color]::DarkRed
            $approvalForm.Controls.Add($resultLabel)

            $approveButton.Add_Click({
                try {
                    if ([string]::IsNullOrWhiteSpace($pinBox.Text) -or -not (Test-TaUsbUnlock -Pin $pinBox.Text)) {
                        $resultLabel.Text = 'TA 用 USB と PIN を確認してください．'
                        return
                    }
                    if ((Test-Path -LiteralPath $script:sessionStatePath) -or (Test-InternetConnectivity)) {
                        $resultLabel.Text = 'PC をオフラインにし，ネットワークの警告を確認してください．'
                        return
                    }
                    $approvalForm.DialogResult = [System.Windows.Forms.DialogResult]::OK
                } catch {
                    $resultLabel.Text = '承認を確認できませんでした．TA が状態を確認してください．'
                } finally {
                    $pinBox.Clear()
                }
            })

            return ($approvalForm.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK)
        } finally {
            $approvalForm.Dispose()
        }
    }

    $script:lockScreenOpen = $false
    $SESSION_STATE_FILENAME = "session.dat"

    function Show-LockScreen {
        if ($script:lockScreenOpen) { return }
        $script:lockScreenOpen = $true
        $script:isLocked = $true

        try {
            (Get-NowText 'yyyy-MM-dd HH:mm:ss') | Out-File -LiteralPath $script:sessionStatePath -Encoding UTF8 -Force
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

            $lblTitle = New-Object System.Windows.Forms.Label
            $lblTitle.Text = "【警告】インターネット接続を検知しました"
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
            $lblMsgTa.Text = "【TA用操作ガイド】`r`n・「背景を透かす」を長押しすると，背後の画面状況（不正の有無など）を確認できます．`r`n・Wi-Fi切断後にPIN解除をしてください．"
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

            $lockForm.AcceptButton = $btnSubmit

            $script:unlockBusy = $false

            $btnSubmit.Add_Click({
                if ($script:unlockBusy) { return }

                if ($REQUIRE_PIN -and [string]::IsNullOrWhiteSpace($tbPin.Text)) {
                    $lblStatus.Text = "状態: PINを入力してください"
                    return
                }

                $script:unlockBusy      = $true
                $btnSubmit.Enabled      = $false
                $tbPin.Enabled          = $false

                try {
                    $lblStatus.Text      = "状態: 検証中..."
                    $lblStatus.ForeColor = [System.Drawing.Color]::Yellow
                    [System.Windows.Forms.Application]::DoEvents()

                    if (Test-TaUsbUnlock -Pin $tbPin.Text) {
                        if (Test-InternetConnectivity) {
                            $lblStatus.Text = '状態: PC をオフラインにしてから解除してください．'
                            $lblStatus.ForeColor = [System.Drawing.Color]::LightPink
                            return
                        }
                        $lblStatus.Text      = "状態: 解除成功"
                        $lblStatus.ForeColor = [System.Drawing.Color]::LimeGreen
                        $script:isLocked     = $false
                        Start-Sleep -Milliseconds 500
                        $lockForm.Close()
                    } else {
                        $lblStatus.Text      = "状態: 解除失敗（USBが挿入されていないか，PINが間違っています）"
                        $lblStatus.ForeColor = [System.Drawing.Color]::LightPink
                        $tbPin.Text          = ""
                    }
                } catch {
                    $lblStatus.Text = '状態: 解除を確認できません．TA が状態を確認してください．'
                    $lblStatus.ForeColor = [System.Drawing.Color]::LightPink
                } finally {
                    $script:unlockBusy  = $false
                    $btnSubmit.Enabled  = $true
                    $tbPin.Enabled      = $true
                    $tbPin.Focus()
                }
            })

            $lockForm.Add_FormClosing({
                if ($script:isLocked) { $_.Cancel = $true }
            })

            $lockForm.Add_Shown({
                $lockForm.Activate()
                if ($script:hasWin32) {
                    try { [void][Win32]::SetForegroundWindow($lockForm.Handle) } catch {}
                }
                $tbPin.Select()
                $tbPin.Focus()
            })

            [void]$lockForm.ShowDialog()
            if (-not $script:isLocked) {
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
    [int]$script:captureCount = @(Get-ChildItem -Path $script:saveDir -Filter "${script:studentId}_*.jpg" -File -ErrorAction SilentlyContinue).Count

    # -----------------------------------------------------
    # 回答用フォルダの場所（start.ps1 が記録したもの）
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
        if (-not $script:placeLabel) { $script:placeLabel = '回答用フォルダ' }
    }
    Update-AnswerInfo

    function Get-BarText {
        param([datetime]$Now)
        $timeText = $Now.ToString('HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
        if ($script:folderMissing) {
            return ("[{0}] ！回答用フォルダが元の場所にありません → 手を挙げてTAへ（撮影は継続中 {1}枚）" -f
                $script:studentId, $script:captureCount)
        }
        return ("[{0}] 試験中: {1}枚 ({2}) ｜ 保存先: {3}" -f
            $script:studentId, $script:captureCount, $timeText, $script:placeLabel)
    }

    # -----------------------------------------------------
    # 上部のバー
    # -----------------------------------------------------
    $textFont = New-Object System.Drawing.Font("Meiryo UI", 9, [System.Drawing.FontStyle]::Bold)

    if ('CaptureStatusBarForm' -as [type]) {
        $script:barForm = New-Object CaptureStatusBarForm
    } else {
        $script:barForm = New-Object System.Windows.Forms.Form
    }
    $script:barForm.FormBorderStyle = "None"
    $script:barForm.TopMost         = $true
    $script:barForm.ShowInTaskbar   = $false
    $script:barForm.StartPosition   = "Manual"
    $script:barForm.BackColor       = [System.Drawing.Color]::Black

    $script:label = New-Object System.Windows.Forms.Label
    # 新版は緑（旧版は水色）．見た目で新旧を見分けられるようにする
    $script:label.ForeColor  = [System.Drawing.Color]::Lime
    $script:label.Dock       = "Fill"
    $script:label.TextAlign  = "MiddleCenter"
    $script:label.Font       = $textFont
    $script:barForm.Controls.Add($script:label)

    $script:barWidthKey = ''
    function Set-BarLayout {
        # 文字数が変わる状態（通常／警告）に合わせて幅を決め直す
        $key = "$($script:folderMissing)|$($script:placeLabel)"
        if ($key -eq $script:barWidthKey) { return }
        $script:barWidthKey = $key

        if ($script:folderMissing) {
            $dummy = "  [$($script:studentId)] ！回答用フォルダが元の場所にありません → 手を挙げてTAへ（撮影は継続中 9999枚）  "
            $script:barForm.BackColor = [System.Drawing.Color]::DarkRed
            $script:label.ForeColor   = [System.Drawing.Color]::Yellow
        } else {
            $dummy = "  [$($script:studentId)] 試験中: 9999枚 (23:59) ｜ 保存先: $($script:placeLabel)  "
            $script:barForm.BackColor = [System.Drawing.Color]::Black
            $script:label.ForeColor   = [System.Drawing.Color]::Lime
        }
        $size  = [System.Windows.Forms.TextRenderer]::MeasureText($dummy, $textFont)
        $width = $size.Width + 30
        $screenW = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Width
        $script:barForm.Size     = New-Object System.Drawing.Size($width, 22)
        $script:barForm.Location = New-Object System.Drawing.Point(([int]($screenW / 2) - [int]($width / 2)), 0)
    }

    Set-BarLayout
    $script:label.Text = Get-BarText -Now (Get-Date)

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
        if (-not (Request-LimitedModeApproval)) {
            throw '簡易モードでの撮影に必要な TA の承認が確認できませんでした．'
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
        $pt      = [System.Windows.Forms.Cursor]::Position
        $isHover = ($pt.X -ge $script:barForm.Left -and $pt.X -le ($script:barForm.Left + $script:barForm.Width) -and
                    $pt.Y -ge $script:barForm.Top  -and $pt.Y -le ($script:barForm.Top  + $script:barForm.Height))
        if ($script:hasWin32) {
            [void][Win32]::SetWindowPos($script:barForm.Handle, -1, 0, 0, 0, 0, 19)
            if ($isHover) {
                [void][Win32]::SetLayeredWindowAttributes($script:barForm.Handle, 0, 10,  [Win32]::LWA_ALPHA)
            } else {
                [void][Win32]::SetLayeredWindowAttributes($script:barForm.Handle, 0, 210, [Win32]::LWA_ALPHA)
            }
        } else {
            $now = Get-Date
            if ($isHover -and $script:barForm.Visible) {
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
        $bmp = New-Object System.Drawing.Bitmap($totalW, $totalH)
        $graphics = $null
        try {
            $graphics = [System.Drawing.Graphics]::FromImage($bmp)
            $graphics.CopyFromScreen($minX, $minY, 0, 0, $boundsSize)

            $nextCount = $script:captureCount + 1
            $timestamp = $Now.ToString('HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
            $fileName = '{0}_{1:D3}_{2}.jpg' -f $script:studentId, $nextCount, $timestamp
            $filePath = Join-Path $script:saveDir $fileName
            $bmp.Save($filePath, [System.Drawing.Imaging.ImageFormat]::Jpeg)
            $script:captureCount = $nextCount
        } finally {
            if ($graphics) { $graphics.Dispose() }
            $bmp.Dispose()
        }
    }

    $captureTimer = New-Object System.Windows.Forms.Timer
    $captureTimer.Interval = 1000
    $captureTimer.Add_Tick({
        $now = Get-Date
        $script:label.Text = Get-BarText -Now $now

        if ($now -ge $script:nextCaptureTime) {
            try {
                Save-CaptureImage -Now $now
                $script:label.Text = Get-BarText -Now $now
            } catch {
                try {
                    "Capture Error at $(Get-NowText 'yyyy-MM-dd HH:mm:ss'): $_" | Out-File "$script:saveDir\capture_error.log" -Append -Encoding UTF8
                } catch {}
            }
            $script:nextCaptureTime = $now.AddSeconds((Get-Random -Minimum 1 -Maximum 60))
        }
    })

    # -----------------------------------------------------
    # 回答用フォルダが元の場所にあるか（5秒ごと）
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
                    "[$(Get-NowText 'HH:mm:ss')] 回答用フォルダが見つからない: $script:answerDir" | Out-File "$script:saveDir\folder_warning.log" -Append -Encoding UTF8
                } catch {}
            }
            $script:folderMissing = $missing
            Set-BarLayout
            $script:label.Text = Get-BarText -Now (Get-Date)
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
    # 画像を実際に保存できたことを確認してから，起動完了を知らせる．
    $firstCaptureTime = Get-Date
    Save-CaptureImage -Now $firstCaptureTime
    $script:label.Text = Get-BarText -Now $firstCaptureTime
    $script:nextCaptureTime = $firstCaptureTime.AddSeconds((Get-Random -Minimum 1 -Maximum 60))
    $captureTimer.Start()
    $networkTimer.Start()
    Write-Status @('STATE=RUNNING', "MODE=$captureMode", "WIN32=$win32Status")

    [System.Windows.Forms.Application]::Run($script:barForm)

} catch {
    $msg = "$($_.Exception.Message)"
    try {
        (Get-NowText 'yyyy-MM-dd HH:mm:ss') + " Fatal: $msg" | Out-File "$env:TEMP\capture_debug.log" -Append -Encoding UTF8
    } catch {}
    Write-Status @('STATE=FATAL', "ERROR=$msg")
    exit 1
}
