# プロ概論実技試験用システム_Windows の起動・提出が共有する状態．撮影本体は AppData のセッションだけを参照する．

function Get-WorkflowDirectory {
    param([string]$FolderName)
    if ($FolderName -notmatch '^[0-9]{8}_[0-9]{4}_[0-9]{2}_[0-9]{2}$') {
        throw 'セッション名を確認できません．'
    }
    Join-Path $env:LOCALAPPDATA ("Microsoft\CaptureSystemSubmissionHistory\$FolderName")
}

function Enter-CaptureWorkflow {
    $root = Join-Path $env:LOCALAPPDATA 'Microsoft\CaptureSystemSubmissionHistory'
    [void](New-Item -Path $root -ItemType Directory -Force -ErrorAction Stop)
    try {
        [IO.File]::Open((Join-Path $root 'workflow.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    } catch [IO.IOException] {
        throw '別の起動画面か提出画面が開いています．先にそちらの操作を終えてください．'
    }
}

function Write-CaptureJson {
    param([string]$Path, $Value)
    $temp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        $json = ConvertTo-Json -InputObject $Value -Depth 8 -Compress
        [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temp, $Path, [NullString]::Value)
        } else {
            [IO.File]::Move($temp, $Path)
        }
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

function Get-CaptureWorkflow {
    param([string]$FolderName)
    $path = Join-Path (Get-WorkflowDirectory $FolderName) 'workflow.json'
    if (-not [IO.File]::Exists($path)) {
        return [pscustomobject]@{ version = 1; pending = $null; latest = $null; resubmission = $null }
    }
    $state = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($path)) -ErrorAction Stop
    if ($state.version -ne 1 -or -not $state.PSObject.Properties['pending'] -or -not $state.PSObject.Properties['latest']) {
        throw '提出状態の記録を読み取れません．TA に確認してください．'
    }
    if ($state.resubmission -and -not $state.resubmission.PSObject.Properties['old_zips']) {
        throw '再提出の記録を読み取れません．TA に確認してください．'
    }
    $records = @($state.pending, $state.latest)
    if ($state.resubmission) { $records += @($state.resubmission.old_zips) }
    foreach ($record in $records) {
        if ($null -eq $record) { continue }
        if ($record.zip_name -cnotmatch ('^' + [regex]::Escape($FolderName) + '_[0-9]{6}\.zip$') -or
            $record.sha256 -notmatch '^[a-f0-9]{64}$') {
            throw '提出 ZIP の記録を読み取れません．TA に確認してください．'
        }
    }
    return $state
}

function Set-CaptureWorkflow {
    param([string]$FolderName, $State)
    $dir = Get-WorkflowDirectory $FolderName
    [void](New-Item -Path $dir -ItemType Directory -Force -ErrorAction Stop)
    Write-CaptureJson -Path (Join-Path $dir 'workflow.json') -Value $State
}

function Start-CaptureResubmission {
    param([string]$FolderName, [switch]$WithoutPreviousImages)
    $state = Get-CaptureWorkflow $FolderName
    $records = @()
    # 復元できない場合は，残っている ZIP を次回提出時に通常の方法で退避する．
    if (-not $WithoutPreviousImages) {
        $records = @($state.latest, $state.pending)
        if ($state.resubmission) { $records += @($state.resubmission.old_zips) }
    }
    $newState = [pscustomobject]@{
        version = 1
        latest = $state.latest
        pending = $null
        resubmission = [pscustomobject]@{
            old_zips = @($records | Where-Object { $_ } | Sort-Object zip_name, sha256 -Unique)
        }
    }
    # ZIP の削除が途中で止まっても，再提出と片付けを再開できるように先に記録する．
    Set-CaptureWorkflow -FolderName $FolderName -State $newState
    return $newState
}

function Remove-CaptureResubmissionZips {
    param([string]$FolderName, [string]$AnswerDir, $State)
    if (-not $State.resubmission -or -not $State.resubmission.old_zips) { return }
    if ((Split-Path -Leaf $AnswerDir) -cne $FolderName -or
        -not (Test-Path -LiteralPath $AnswerDir -PathType Container -ErrorAction Stop)) {
        throw '古い ZIP を片付ける解答用フォルダを確認できません．'
    }
    foreach ($entry in ($State.resubmission.old_zips | Group-Object zip_name)) {
        $path = Join-Path $AnswerDir $entry.Name
        if (-not (Test-Path -LiteralPath $path -ErrorAction Stop)) { continue }

        $file = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($file -isnot [IO.FileInfo] -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "前回の提出 ZIP の場所を確認してください: $($entry.Name)"
        }
        $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($hash -notin @($entry.Group | ForEach-Object sha256)) {
            throw "前回の提出記録と一致しないため削除を保留しました: $($entry.Name)"
        }
        Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        if (Get-Command Write-CaptureDetail -ErrorAction SilentlyContinue) {
            Write-CaptureDetail "前回の ZIP を削除しました．$($entry.Name)"
        }
    }
    $State.resubmission.old_zips = @()
    Set-CaptureWorkflow -FolderName $FolderName -State $State
}

function Test-CaptureSubmissionMenu {
    param($State)
    return [bool]($State.pending -or ($State.latest -and -not $State.resubmission))
}

function Find-VerifiedWorkflowZip {
    param([string]$FolderName, [string]$AnswerDir, $Receipt)
    $candidates = @()
    if ($AnswerDir) { $candidates += (Join-Path $AnswerDir $Receipt.zip_name) }
    $history = Join-Path $env:LOCALAPPDATA "Microsoft\CaptureSystemZipHistory\$FolderName"
    $archiveName = [IO.Path]::GetFileNameWithoutExtension($Receipt.zip_name)
    $historyPattern = '^' + [regex]::Escape($archiveName) + '(?:_old[0-9]+)?\.zip$'
    $candidates += @(Get-ChildItem -LiteralPath $history -Filter '*.zip' -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match $historyPattern } | ForEach-Object FullName)
    foreach ($path in $candidates) {
        try {
            if ([IO.File]::Exists($path) -and
                (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -eq $Receipt.sha256) {
                return $path
            }
        } catch {
            Write-Verbose "照合済み ZIP を確認できませんでした: $path"
        }
    }
}

function Get-CaptureExitMarker {
    param([string]$FolderName)
    Join-Path (Get-WorkflowDirectory $FolderName) 'exit.confirmed'
}

function Set-CaptureExitMarker {
    param([string]$FolderName, [bool]$DeleteImages)
    $path = Get-CaptureExitMarker $FolderName
    [void](New-Item -Path (Split-Path -Parent $path) -ItemType Directory -Force -ErrorAction Stop)
    Write-CaptureJson -Path $path -Value @{ delete_images = $DeleteImages }
}

function Read-CaptureExam {
    param([string]$Path)
    if (-not [IO.File]::Exists($Path)) { return }
    if ([IO.FileInfo]::new($Path).Length -gt 8192) { throw '試験コード設定が大きすぎます．' }
    $exam = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path)) -ErrorAction Stop
    if ($exam.version -ne 1 -or $exam.exam_id -cnotmatch '^[a-f0-9]{32}$' -or
        $exam.challenge -cnotmatch '^[0-9A-F]{16}$' -or $exam.exam_date -notmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}$') {
        throw '試験コード設定の形式が違います．TA に確認してください．'
    }
    return $exam
}

function Initialize-CaptureExam {
    param([string]$ConfigPath, [string]$SessionDir, [string]$Date, [string]$RestoringZip)
    $sessionPath = Join-Path $SessionDir 'capture_exam_session.json'
    $configured = Read-CaptureExam $ConfigPath
    $sessionExam = Read-CaptureExam $sessionPath
    if ($sessionExam -and $configured -and
        ($sessionExam.exam_id -cne $configured.exam_id -or $sessionExam.challenge -cne $configured.challenge -or
            $sessionExam.exam_date -ne $configured.exam_date)) {
        throw '撮影の途中で試験コードが変わっています．TA に確認してください．'
    }
    $exam = $sessionExam
    if (-not $exam) { $exam = $configured }
    if (-not $exam) { return }
    if ($exam.exam_date -ne $Date) { throw '試験コードの日付と PC の日付が違います．TA に確認してください．' }
    if ($RestoringZip) {
        $manifest = Read-CaptureZipManifest $RestoringZip
        if (-not $manifest -or $manifest.exam_id -cne $exam.exam_id -or $manifest.challenge -cne $exam.challenge -or
            $manifest.exam_date -ne $exam.exam_date) {
            throw '復元する ZIP が今回の試験コードと一致しません．TA に確認してください．'
        }
    }
    if (-not $sessionExam) {
        $existingImages = @(Get-ChildItem -LiteralPath $SessionDir -File -Filter '*.jpg' -ErrorAction Stop)
        if ($existingImages.Count -gt 0) { throw '試験コードのない撮影データが残っています．TA に確認してください．' }
        Write-CaptureJson -Path $sessionPath -Value $exam
    }
    return $exam
}

function Read-CaptureZipManifest {
    param([string]$ZipPath)
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    $archive = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $entry = $archive.GetEntry('capture_manifest.json')
        if (-not $entry) { return }
        if ($entry.Length -gt 4MB) { throw '撮影 ZIP の照合情報が大きすぎます．' }
        $reader = [IO.StreamReader]::new($entry.Open())
        try {
            $manifest = ConvertFrom-Json -InputObject $reader.ReadToEnd() -ErrorAction Stop
            if ($manifest.version -ne 1 -or -not $manifest.PSObject.Properties['answers']) {
                throw '撮影 ZIP の照合情報の形式が違います．'
            }
            return $manifest
        } finally {
            $reader.Dispose()
        }
    } finally {
        $archive.Dispose()
    }
}

function Get-LiveCaptureStatus {
    param([string]$SessionDir)
    $info = @{}
    foreach ($line in @(Get-Content -LiteralPath (Join-Path $SessionDir 'capture_status.txt') -ErrorAction SilentlyContinue)) {
        if ($line -match '^([^=]+)=(.*)$') { $info[$Matches[1]] = $Matches[2] }
    }
    $captureId = 0
    if (-not [int]::TryParse([string]$info.PID, [ref]$captureId) -or $captureId -le 0) { return }
    $process = Get-Process -Id $captureId -ErrorAction SilentlyContinue
    if (-not $process -or $process.ProcessName -ne 'powershell' -or $process.HasExited) { return }
    if ($info.START_TICKS -and [string]$process.StartTime.ToUniversalTime().Ticks -ne $info.START_TICKS) { return }
    return $info
}

function Test-CaptureWarningPending {
    param([string]$SessionDir)
    if (Test-Path -LiteralPath (Join-Path $SessionDir 'session.dat') -PathType Leaf) { return $true }
    $log = Join-Path $SessionDir 'network_warning.log'
    if (-not (Test-Path -LiteralPath $log -PathType Leaf)) { return $false }
    $ack = Join-Path $SessionDir 'network_warning_ack.txt'
    $lastHash = [string](Get-Content -LiteralPath $ack -ErrorAction SilentlyContinue | Select-Object -First 1)
    return ((Get-FileHash -LiteralPath $log -Algorithm SHA256 -ErrorAction Stop).Hash -ne $lastHash)
}

function Confirm-CaptureWarningCleared {
    param([string]$SessionDir)
    $log = Join-Path $SessionDir 'network_warning.log'
    if (Test-Path -LiteralPath $log -PathType Leaf) {
        $hash = (Get-FileHash -LiteralPath $log -Algorithm SHA256 -ErrorAction Stop).Hash
        Set-Content -LiteralPath (Join-Path $SessionDir 'network_warning_ack.txt') -Value $hash -Encoding ASCII -ErrorAction Stop
    }
    $state = Join-Path $SessionDir 'session.dat'
    if (Test-Path -LiteralPath $state -PathType Leaf) {
        Remove-Item -LiteralPath $state -Force -ErrorAction Stop
    }
}

function Get-CaptureTaPfxPaths {
    foreach ($drive in [IO.DriveInfo]::GetDrives()) {
        try {
            if ($drive.DriveType -ne 'Removable' -or -not $drive.IsReady) { continue }
            $root = $drive.RootDirectory.FullName
            $pfx = Join-Path $root 'ta_unlock.pfx'
            if ((Test-Path -LiteralPath (Join-Path $root 'TA_unlock.key') -PathType Leaf) -and
                (Test-Path -LiteralPath $pfx -PathType Leaf)) { $pfx }
        } catch {
            Write-Verbose 'TA 用 USB の確認中にドライブにアクセスできませんでした．'
        }
    }
}

function Test-CaptureTaCredential {
    param([Security.SecureString]$Pin, [ref]$Failure)
    if ($Failure) { $Failure.Value = 'PIN を入力してください．' }
    if ($null -eq $Pin -or $Pin.Length -eq 0) { return $false }

    $paths = @(Get-CaptureTaPfxPaths)
    if ($paths.Count -eq 0) {
        if ($Failure) { $Failure.Value = 'TA 用 USB を確認できません．接続と認証ファイルを確認してください．' }
        return $false
    }

    $target = '78B8D5AB594E14DEA918FB22BC126953D26407AC'
    $opened = $false
    foreach ($pfx in $paths) {
        try {
            $cert = [Security.Cryptography.X509Certificates.X509Certificate2]::new($pfx, $Pin,
                [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::DefaultKeySet)
            try {
                $opened = $true
                if ($cert.HasPrivateKey -and $cert.Thumbprint -eq $target) { return $true }
            } finally {
                $cert.Dispose()
            }
        } catch {
            Write-Verbose 'TA 用の証明書を読み込めませんでした．'
        }
    }
    if ($Failure) {
        if ($opened) { $Failure.Value = '試験で使用する TA 用の証明書と一致しません．USB を確認してください．' }
        else { $Failure.Value = 'TA 用の証明書を開けませんでした．PIN と認証ファイルを確認してください．' }
    }
    return $false
}

function Read-CaptureTaApproval {
    param([string]$Title, [string]$Description, [string]$Back = '戻る', [switch]$RequireShortcut)

    $failed = ''
    $waitForShortcut = $RequireShortcut.IsPresent
    if (-not $waitForShortcut -and -not @(Get-CaptureTaPfxPaths).Count) { return }

    while ($true) {
        Set-CaptureStage -Title $Title -Description $Description -Tone Warning -Action TA -Guide '4-6'
        if ($failed) { Write-CaptureCallout -Tone Error -Lines @($failed) }
        if ($waitForShortcut) {
            $action = Read-CaptureChoice -Text '' -Choices ([ordered]@{ back = $Back }) -AllowTaShortcut
            if ($action -ne 'ta') { return }
            if (-not @(Get-CaptureTaPfxPaths).Count) {
                $failed = 'TA 用 USB を確認できません．接続と認証ファイルを確認してください．'
                continue
            }
            $waitForShortcut = $false
        }

        $pin = Read-CaptureText -Text 'TA 用 PIN' -Continue '認証する' -Back $Back -Secret
        if ($null -eq $pin) { return }
        try {
            if (Test-CaptureTaCredential -Pin $pin -Failure ([ref]$failed)) { return $pin.Copy() }
        } finally {
            $pin.Dispose()
        }
    }
}

function Send-CaptureAnswerNotice {
    param([string]$SessionDir)
    if (Test-CaptureWarningPending $SessionDir) { return }
    if ((Get-LiveCaptureStatus $SessionDir).FOLDER_NOTICE -ne 'ACK') { return }

    $token = [guid]::NewGuid().ToString('N')
    $request = Join-Path $SessionDir 'answer_open_notice.flag'
    $receipt = Join-Path $SessionDir 'answer_open_notice.shown'
    try {
        [IO.File]::WriteAllText($request, $token)
        $timer = [Diagnostics.Stopwatch]::StartNew()
        do {
            try {
                if ([IO.File]::Exists($receipt) -and [IO.File]::ReadAllText($receipt) -ceq $token) { return }
            } catch [IO.IOException] {}
            Start-Sleep -Milliseconds 50
        } while ($timer.ElapsedMilliseconds -lt 1500)
        throw '上部バーに解答用フォルダの案内を表示したことを確認できませんでした．'
    } finally {
        Remove-Item -LiteralPath $request -Force -ErrorAction SilentlyContinue
    }
}

function Open-CaptureAnswerFolder {
    param([string]$Path, [string]$SessionDir)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw '解答用フォルダが見つかりません．'
    }
    Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList ('"{0}"' -f $Path) -ErrorAction Stop
    try {
        Send-CaptureAnswerNotice -SessionDir $SessionDir
    } catch {
        if (Get-Command Write-CaptureDetail -ErrorAction SilentlyContinue) {
            Write-CaptureDetail "上部バーに通知できませんでした．$($_.Exception.Message)"
        } else {
            Write-Warning "上部バーに通知できませんでした: $($_.Exception.Message)"
        }
    }
}

Export-ModuleMember -Function Get-WorkflowDirectory, Enter-CaptureWorkflow, Get-CaptureWorkflow, Set-CaptureWorkflow,
    Start-CaptureResubmission, Remove-CaptureResubmissionZips, Test-CaptureSubmissionMenu,
    Find-VerifiedWorkflowZip, Get-CaptureExitMarker, Set-CaptureExitMarker, Read-CaptureExam, Initialize-CaptureExam, Read-CaptureZipManifest,
    Get-LiveCaptureStatus, Test-CaptureWarningPending, Confirm-CaptureWarningCleared, Test-CaptureTaCredential, Read-CaptureTaApproval, Open-CaptureAnswerFolder
