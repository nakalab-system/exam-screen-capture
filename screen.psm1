function Read-CaptureSourceFile {
    # 署名確認とプレビューで同じ文字コードを使う．
    param([string]$Path, [int]$MaxBytes = 0)

    $truncated = $false
    if ($MaxBytes -gt 0) {
        $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
        try {
            $bytes = $reader.ReadBytes($MaxBytes)
            $truncated = $reader.BaseStream.Position -lt $reader.BaseStream.Length
        } finally {
            $reader.Dispose()
        }
    } else {
        $bytes = [IO.File]::ReadAllBytes($Path)
    }

    $decode = {
        param([Text.Encoding]$Encoding)
        if (-not $truncated) { return $Encoding.GetString($bytes) }
        # 切れ目にある多バイト文字は次のバイトがないので，手前までデコードする．
        $characters = [char[]]::new($Encoding.GetMaxCharCount($bytes.Length))
        $length = $Encoding.GetDecoder().GetChars($bytes, 0, $bytes.Length, $characters, 0, $false)
        return [string]::new($characters, 0, $length)
    }
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $kind = 'utf8'
    try {
        $text = & $decode ([Text.UTF8Encoding]::new($false, $true))
        if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
    } catch [Text.DecoderFallbackException] {
        $kind = 'cp932'
        $text = & $decode ([Text.Encoding]::GetEncoding(932))
    }
    $newline = "`n"
    if ($text.Contains("`r`n")) { $newline = "`r`n" }
    return [pscustomobject]@{ Text = $text; Kind = $kind; Bom = $bom; Newline = $newline; Truncated = $truncated }
}

function Show-CaptureInterface {
    param($Channel, [string]$Title)

    $ErrorActionPreference = 'Stop'
    $script:view = $null
    $script:channel = $Channel

    # 処理の状態の色（ヘッダーの帯・枠・右上の表示）．青=案内・通常 緑=成功 黄=注意・自分で対処 赤=危険・エラー・TA を呼ぶ
    # 段階の色（問題用紙の ① 青 ② 緑 ③ オレンジ ④ 紫）は左上の段階表示とステップにだけ使い，状態の色とは混ぜない．
    # 注意は黄（琥珀色）にして，③ のオレンジと見分けられるようにする．
    $script:palette = @{
        Normal  = @{ Accent = '#2F6FB5'; Back = '#FFFFFF'; Heading = '#182D48'; Soft = '#EAF2FC'; Text = '#174C86'; Step = '#1F5FA8' }
        Info    = @{ Accent = '#2F6FB5'; Back = '#FFFFFF'; Heading = '#174C86'; Soft = '#EAF2FC'; Text = '#1D3F66'; Step = '#1F5FA8' }
        Success = @{ Accent = '#1E8A57'; Back = '#EEF9F2'; Heading = '#126749'; Soft = '#E3F4EA'; Text = '#145C3B'; Step = '#1E7F4F' }
        Warning = @{ Accent = '#E0A10B'; Back = '#FFF9E3'; Heading = '#6B4E00'; Soft = '#FFF4D2'; Text = '#4F3A00'; Step = '#9A6700' }
        Error   = @{ Accent = '#C62F35'; Back = '#FDEEEE'; Heading = '#9C2429'; Soft = '#FBE3E4'; Text = '#7A1D1D'; Step = '#B3261E' }
    }

    function Add-ScreenText {
        param($Panel, [string]$Text, [string]$Tone = 'Normal', [int]$Size = 15, [switch]$Heading)
        $colors = @{ Normal = '#243852'; Muted = '#4C6076'; Info = '#175A9B'; Error = '#9C2429'; Warning = '#805000'; Success = '#126749' }
        $label = New-Object System.Windows.Controls.TextBlock
        $label.Text = $Text
        $label.TextWrapping = 'Wrap'
        $label.FontSize = $Size
        $label.Foreground = $colors[$Tone]
        $label.Margin = [System.Windows.Thickness]::new(0, 0, 0, 7)
        if ($Heading) { $label.FontWeight = 'SemiBold' }
        [void]$Panel.Children.Add($label)
    }

    function Add-ScreenCallout {
        # 色付きの枠で「やること」「結果」をまとめて見せる．
        param($Panel, [string]$Title, [string[]]$Lines, [string]$Tone = 'Info', [switch]$Large)
        $colors = $script:palette[$Tone]
        if (-not $colors) { $colors = $script:palette.Info }
        $border = New-Object System.Windows.Controls.Border
        $border.Background = $colors.Soft
        $border.BorderBrush = $colors.Accent
        $border.BorderThickness = [System.Windows.Thickness]::new(5, 1, 1, 1)
        $border.CornerRadius = [System.Windows.CornerRadius]::new(6)
        $border.Padding = [System.Windows.Thickness]::new(14, 9, 14, 4)
        $border.Margin = [System.Windows.Thickness]::new(0, 2, 0, 10)
        $stack = New-Object System.Windows.Controls.StackPanel
        if ($Title) {
            $head = New-Object System.Windows.Controls.TextBlock
            $head.Text = $Title
            $head.TextWrapping = 'Wrap'
            $head.FontSize = 16
            $head.FontWeight = 'SemiBold'
            $head.Foreground = $colors.Heading
            $head.Margin = [System.Windows.Thickness]::new(0, 0, 0, 5)
            [void]$stack.Children.Add($head)
        }
        foreach ($line in @($Lines)) {
            if (-not $line) { continue }
            $text = New-Object System.Windows.Controls.TextBlock
            $text.Text = $line
            $text.TextWrapping = 'Wrap'
            $text.Foreground = $colors.Text
            $text.Margin = [System.Windows.Thickness]::new(0, 0, 0, 5)
            $text.FontSize = $(if ($Large) { 26 } else { 15 })
            if ($Large) { $text.FontWeight = 'Bold' }
            [void]$stack.Children.Add($text)
        }
        $border.Child = $stack
        [void]$Panel.Children.Add($border)
    }

    function Update-ScreenSteps {
        # 先頭にフェーズ（問題用紙の ①〜④ と同じ色・番号・名前），続けて「今どこにいるか」を ✓ 済み／現在／これから で示す．
        # フェーズの色はステップの「現在」にだけ使い，成功・注意・エラーの色（ヘッダーの帯・枠）とは分ける．
        param([object[]]$Steps, [int]$Index, [string]$PhaseLabel, [string]$PhaseColor)
        $bar = $script:view.StepBar
        $bar.Children.Clear()
        if (-not $PhaseLabel -and (-not $Steps -or $Index -lt 1)) { $bar.Visibility = 'Collapsed'; return }
        $bar.Visibility = 'Visible'
        if (-not $PhaseColor) { $PhaseColor = '#1F5FA8' }
        if ($PhaseLabel) {
            $chip = New-Object System.Windows.Controls.Border
            $chip.CornerRadius = [System.Windows.CornerRadius]::new(4)
            $chip.Padding = [System.Windows.Thickness]::new(10, 2, 10, 3)
            $chip.Margin = [System.Windows.Thickness]::new(0, 0, 12, 4)
            $chip.Background = $PhaseColor
            $chipText = New-Object System.Windows.Controls.TextBlock
            $chipText.Text = $PhaseLabel
            $chipText.FontSize = 13
            $chipText.FontWeight = 'Bold'
            $chipText.Foreground = '#FFFFFF'
            $chip.Child = $chipText
            [System.Windows.Automation.AutomationProperties]::SetName($chip, "いまの段階 $PhaseLabel")
            [void]$bar.Children.Add($chip)
        }
        if (-not $Steps -or $Index -lt 1) { return }
        for ($i = 0; $i -lt $Steps.Count; $i++) {
            $number = $i + 1
            $pill = New-Object System.Windows.Controls.Border
            $pill.CornerRadius = [System.Windows.CornerRadius]::new(11)
            $pill.Padding = [System.Windows.Thickness]::new(10, 2, 10, 3)
            $pill.Margin = [System.Windows.Thickness]::new(0, 0, 6, 4)
            $label = New-Object System.Windows.Controls.TextBlock
            $label.FontSize = 12.5
            if ($number -lt $Index) {
                $pill.Background = '#EDF1F5'; $label.Foreground = '#3C4C60'
                $label.Text = "✓ $($Steps[$i])"; $state = '完了'
            } elseif ($number -eq $Index) {
                $pill.Background = $PhaseColor; $label.Foreground = '#FFFFFF'; $label.FontWeight = 'Bold'
                $label.Text = "$number. $($Steps[$i])"; $state = '現在'
            } else {
                $pill.Background = '#FFFFFF'; $pill.BorderBrush = '#D5DDE6'; $pill.BorderThickness = [System.Windows.Thickness]::new(1)
                $label.Foreground = '#6A7A8C'
                $label.Text = "$number. $($Steps[$i])"; $state = 'これから'
            }
            [System.Windows.Automation.AutomationProperties]::SetName($pill, "ステップ $number / $($Steps.Count) $($Steps[$i]) $state")
            $pill.Child = $label
            [void]$bar.Children.Add($pill)
        }
    }

    function Add-ScreenSourcePreview {
        param([string]$Name, [string]$Path)

        $expander = New-Object System.Windows.Controls.Expander
        $expander.Header = $Name
        $expander.Tag = $Path
        $expander.Margin = [System.Windows.Thickness]::new(0, 0, 0, 8)
        $expander.Padding = [System.Windows.Thickness]::new(6)
        $expander.Background = '#FFFFFF'
        $expander.BorderBrush = '#CDDAE8'
        $expander.BorderThickness = [System.Windows.Thickness]::new(1)
        $expander.Add_Expanded({
            param($sender, $eventArgs)
            if ($eventArgs.Source -ne $sender) { return }

            $body = New-Object System.Windows.Controls.StackPanel
            $body.Margin = [System.Windows.Thickness]::new(12, 5, 12, 10)
            $sender.Content = $body
            try {
                $file = Get-Item -LiteralPath $sender.Tag -Force -ErrorAction Stop
                $parent = Get-Item -LiteralPath $file.DirectoryName -Force -ErrorAction Stop
                if ($file -isnot [IO.FileInfo] -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                    ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    Add-ScreenText -Panel $body -Text 'リンク先のコードは表示できません．' -Tone Warning
                    return
                }

                $source = Read-CaptureSourceFile -Path $file.FullName -MaxBytes 256KB
                if ($source.Text.Length -eq 0) {
                    Add-ScreenText -Panel $body -Text 'ファイルの中身は空です．' -Tone Muted
                    return
                }

                $code = New-Object System.Windows.Controls.TextBox
                $code.IsReadOnly = $true
                $code.AcceptsReturn = $true
                $code.FontFamily = 'Consolas'
                $code.FontSize = 14
                $code.Padding = [System.Windows.Thickness]::new(10)
                $code.MaxHeight = 280
                $code.HorizontalScrollBarVisibility = 'Auto'
                $code.VerticalScrollBarVisibility = 'Auto'
                $code.TextWrapping = 'NoWrap'
                $code.Text = $source.Text
                [System.Windows.Automation.AutomationProperties]::SetName($code, "$($file.Name) のコード")
                [void]$body.Children.Add($code)
                if ($source.Truncated) {
                    Add-ScreenText -Panel $body -Text '先頭 256 KB を表示しています．続きは解答用フォルダで確認してください．' -Tone Muted -Size 13
                }
            } catch {
                Add-ScreenText -Panel $body -Text 'コードを読み込めませんでした．ファイルを確認してから「再確認」を押してください．' -Tone Warning
            }
        })
        $expander.Add_Collapsed({
            param($sender, $eventArgs)
            if ($eventArgs.Source -eq $sender) { $sender.Content = $null }
        })
        $previews = $script:view.SourcePreviews.Children
        if ($previews.Count -eq 0) {
            Add-ScreenText -Panel $script:view.SourcePreviews -Text '解答ファイルの中身' -Heading -Size 18
            Add-ScreenText -Panel $script:view.SourcePreviews -Text 'ファイル名の左の矢印を押すと，コードを確認できます．' -Tone Muted -Size 14
        }
        [void]$previews.Add($expander)
    }

    function Submit-ScreenReply {
        param([string]$Value)
        $request = $script:view.Request
        if (-not $request) { return }
        # 画面が切り替わった直後の連打で，次の画面のボタンを押さないようにする（キーの押しっぱなしは PreviewKeyDown で止める）．
        # USB 待ちなどの Monitor 画面は自動処理と並行するため，押した操作を捨てずに先に受け付ける．
        if ($request.Kind -ne 'Monitor' -and $script:view.PromptWatch.ElapsedMilliseconds -lt 600) {
            $script:view.FooterNote.Text = '画面が切り替わりました．内容を確かめてから，もう一度押してください．'
            return
        }
        [Threading.Monitor]::Enter($script:channel.InputLock)
        try {
            if ($script:channel.ActivePrompt -ne $request.Id) { return }
            $secret = $null
            if ($request.Kind -eq 'Secret' -and $Value -eq $request.Primary) {
                $secret = $script:view.SecretInput.SecurePassword
                if ($secret.Length -eq 0) {
                    $secret.Dispose()
                    $script:view.FooterNote.Text = 'PIN を入力してください．'
                    [void]$script:view.SecretInput.Focus()
                    return
                }
                $secret.MakeReadOnly()
            }
            $selected = @($script:view.Checks.GetEnumerator() | Where-Object { $_.Value.IsChecked } | ForEach-Object Key)
            $script:channel.Reply = @{
                Id = $request.Id
                Value = $Value
                Text = $(if ($request.Kind -eq 'Text') { $script:view.TextInput.Text } else { '' })
                Secret = $secret
                Checked = $selected
            }
            $script:channel.ActivePrompt = ''
        } finally {
            [Threading.Monitor]::Exit($script:channel.InputLock)
        }
        Set-ScreenBusy -Busy $true
    }

    function New-ScreenButton {
        param([string]$Label, [string]$Value, [string]$Tone = 'Normal', [string]$Uri = '', [string]$Context = '')

        $button = New-Object System.Windows.Controls.Button
        $button.Style = $script:view.Window.FindResource('Action')
        $button.Content = $Label
        $button.Tag = @{ Value = $Value; Uri = $Uri }
        if ($Context) { [System.Windows.Automation.AutomationProperties]::SetName($button, "$Context $Label") }
        # 青=通常の主操作 緑=提出・開始など前へ進む 赤=取り消せない操作 橙=退出など注意の要る操作 白=補助
        switch ($Tone) {
            Primary { $button.Background = '#1F5FA8'; $button.BorderBrush = '#1F5FA8'; $button.Foreground = '#FFFFFF' }
            Success { $button.Background = '#1E7F4F'; $button.BorderBrush = '#1E7F4F'; $button.Foreground = '#FFFFFF' }
            Caution { $button.Background = '#B3261E'; $button.BorderBrush = '#B3261E'; $button.Foreground = '#FFFFFF' }
            Warning { $button.Background = '#FFF9E3'; $button.BorderBrush = '#E0A10B'; $button.Foreground = '#6B4E00' }
            Quiet   { $button.Background = '#FFFFFF'; $button.BorderBrush = '#CDD9E6'; $button.Foreground = '#495970' }
            # 赤い枠だけの危険操作（押すと必ず確認画面が出る）．塗りつぶしの主ボタンと見分けられるようにする．
            Danger  { $button.Background = '#FFFFFF'; $button.BorderBrush = '#B3261E'; $button.Foreground = '#B3261E'; $button.BorderThickness = [System.Windows.Thickness]::new(2) }
        }
        if ($Tone -in @('Primary','Success','Caution')) {
            $button.FontWeight = 'SemiBold'
            $button.MinWidth = 130
        }
        $button.Add_Click({
            param($source, $eventArgs)
            if ($source.Tag.Uri) {
                try {
                    Start-Process -FilePath $source.Tag.Uri -ErrorAction Stop
                    $script:view.FooterNote.Text = '設定を変更したら，この画面に戻って「再確認」を押してください．'
                } catch {
                    $script:view.FooterNote.Text = '設定を開けませんでした．タスクバー右下からクイック設定を開いてください．'
                }
            } else {
                Submit-ScreenReply -Value $source.Tag.Value
            }
        })
        return $button
    }

    function Update-ScreenButtonLayout {
        # 主ボタンと補助ボタンが 1 行に収まらない幅なら，主ボタンを下の行に移す．
        $sub = $script:view.SubButtons; $main = $script:view.MainButtons
        $width = $script:view.Window.ActualWidth
        if ($width -le 0) { $width = $script:view.Window.Width }
        $need = 0
        foreach ($panel in @($sub, $main)) {
            foreach ($b in $panel.Children) { $b.Measure([System.Windows.Size]::new([double]::PositiveInfinity, [double]::PositiveInfinity)); $need += $b.DesiredSize.Width + 10 }
        }
        $stacked = ($width -lt 700) -or ($need -gt ($width - 60))
        if ($stacked) {
            [System.Windows.Controls.Grid]::SetColumnSpan($sub, 2)
            [System.Windows.Controls.Grid]::SetRow($main, 1); [System.Windows.Controls.Grid]::SetColumn($main, 0); [System.Windows.Controls.Grid]::SetColumnSpan($main, 2)
        } else {
            [System.Windows.Controls.Grid]::SetColumnSpan($sub, 1)
            [System.Windows.Controls.Grid]::SetRow($main, 0); [System.Windows.Controls.Grid]::SetColumn($main, 1); [System.Windows.Controls.Grid]::SetColumnSpan($main, 1)
        }
    }

    function Set-ScreenBusy {
        param([bool]$Busy)
        $script:view.Request = $null
        $script:view.MainButtons.Children.Clear()
        $script:view.SubButtons.Children.Clear()
        $script:view.Cards.Children.Clear()
        $script:view.Checks = @{}
        $script:view.Prompt.Text = ''
        $script:view.TextInput.Clear()
        $script:view.SecretInput.Clear()
        $script:view.TextInput.Visibility = 'Collapsed'
        $script:view.SecretInput.Visibility = 'Collapsed'
        $script:view.Signal.Visibility = $(if ($Busy) { 'Visible' } else { 'Collapsed' })
        $script:view.FooterNote.Text = ''
    }

    function Show-ScreenPrompt {
        param($Request)

        Set-ScreenBusy -Busy $false
        $script:view.Request = $Request
        $script:view.PromptWatch.Restart()
        $script:view.Prompt.Text = $Request.Text
        foreach ($card in $Request.Cards) {
            $border = New-Object System.Windows.Controls.Border
            $border.Background = '#FFFBF3'
            $border.BorderBrush = '#E9C58F'
            $border.BorderThickness = [System.Windows.Thickness]::new(5, 1, 1, 1)
            $border.Padding = [System.Windows.Thickness]::new(16, 12, 16, 11)
            $border.Margin = [System.Windows.Thickness]::new(0, 0, 0, 10)
            $border.CornerRadius = [System.Windows.CornerRadius]::new(8)
            $panel = New-Object System.Windows.Controls.StackPanel
            Add-ScreenText -Panel $panel -Text $card.Title -Tone Warning -Heading -Size 18
            Add-ScreenText -Panel $panel -Text $card.Instruction
            if ($card.Note) { Add-ScreenText -Panel $panel -Text $card.Note -Tone Muted -Size 13 }
            if ($card.Settings -or $card.Action) {
                $actions = New-Object System.Windows.Controls.WrapPanel
                if ($card.Settings) {
                    [void]$actions.Children.Add((New-ScreenButton -Label '設定を開く' -Uri $card.Settings -Context $card.Title))
                }
                if ($card.Action) {
                    $buttonLabel = if ($card.Action -like 'ai_*') { 'AIアプリを終了' }
                        elseif ($card.Action -like 'jupyter_*') { 'Jupyter を終了' }
                        else { 'アプリに終了を依頼' }
                    [void]$actions.Children.Add((New-ScreenButton -Label $buttonLabel -Value $card.Action -Context $card.Title))
                }
                [void]$panel.Children.Add($actions)
            }
            if ($card.ConfirmRadio) {
                $check = New-Object System.Windows.Controls.CheckBox
                $check.Content = 'オフになっていることを確認しました'
                [System.Windows.Automation.AutomationProperties]::SetName($check, "$($card.ConfirmRadio)がオフになっていることを確認しました")
                $check.Padding = [System.Windows.Thickness]::new(4)
                $script:view.Checks[$card.ConfirmRadio] = $check
                [void]$panel.Children.Add($check)
            }
            $border.Child = $panel
            [void]$script:view.Cards.Children.Add($border)
        }

        # 左＝補助・やめる操作，右＝この画面で進む操作．主ボタンは一番右に置く．
        $focusButton = $null
        foreach ($choice in $Request.Choices.GetEnumerator()) {
            $tone = 'Normal'
            if ($Request.Tones -and $Request.Tones.Contains($choice.Key)) {
                $tone = $Request.Tones[$choice.Key]
            } elseif ($choice.Key -eq $Request.Primary) {
                $tone = $(if ($Request.Caution) { 'Caution' } else { 'Primary' })
            } elseif ($choice.Key -in @('back','cancel','manual','again','copy','t','s','close','q','o','f','edit')) {
                $tone = 'Quiet'
            } elseif ($choice.Key -eq 'keep') {
                $tone = 'Warning'
            }
            $button = New-ScreenButton -Label $choice.Value -Value $choice.Key -Tone $tone
            if ($Request.Focus) {
                # 取り消せない操作の確認では「戻る」側に初期フォーカスと Enter を割り当てる．
                if ($choice.Key -eq $Request.Focus) {
                    $button.IsDefault = $true
                    $focusButton = $button
                }
            } elseif ($choice.Key -eq $Request.Primary -and $tone -in @('Primary','Success')) {
                $button.IsDefault = $true
                $focusButton = $button
            }
            if ($tone -eq 'Danger') {
                # 赤い枠の危険操作は，ほかの補助ボタンから離して左端に置く．
                $button.Margin = [System.Windows.Thickness]::new(0, 0, 28, 7)
                $script:view.SubButtons.Children.Insert(0, $button)
            } elseif ($tone -in @('Quiet','Warning')) {
                [void]$script:view.SubButtons.Children.Add($button)
            } else {
                [void]$script:view.MainButtons.Children.Add($button)
            }
        }
        if ($Request.Kind -eq 'Text') {
            [System.Windows.Automation.AutomationProperties]::SetName($script:view.TextInput, $Request.Text)
            $script:view.TextInput.Visibility = 'Visible'
            [void]$script:view.TextInput.Focus()
        } elseif ($Request.Kind -eq 'Secret') {
            [System.Windows.Automation.AutomationProperties]::SetName($script:view.SecretInput, $Request.Text)
            $script:view.SecretInput.Visibility = 'Visible'
            [void]$script:view.SecretInput.Focus()
        } elseif ($focusButton -and ($Request.Focus -or (-not $Request.Cards.Count -and $Request.Kind -ne 'Monitor'))) {
            [void]$focusButton.Focus()
        }

        if ($Request.Cards.Count) { $script:view.Scroll.ScrollToTop() }
        Update-ScreenButtonLayout
    }

    try {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase -ErrorAction Stop
        $window = [System.Windows.Markup.XamlReader]::Parse(@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="760" Height="620" MinWidth="520" MinHeight="380"
        WindowStartupLocation="CenterScreen" Background="#F1F5F9"
        WindowStyle="None" ResizeMode="CanResizeWithGrip" BorderBrush="#22324A" BorderThickness="1"
        FontFamily="Meiryo UI" FontSize="15" Foreground="#182D48" UseLayoutRounding="True">
  <Window.Resources>
    <Style x:Key="Action" TargetType="Button">
      <Setter Property="Background" Value="#EFF5FB" />
      <Setter Property="Foreground" Value="#214669" />
      <Setter Property="BorderBrush" Value="#ADC1D6" />
      <Setter Property="BorderThickness" Value="1" />
      <Setter Property="Padding" Value="15,10" />
      <Setter Property="Margin" Value="0,0,8,7" />
      <Setter Property="MinHeight" Value="37" />
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border Name="Frame" Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6">
              <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"
                                RecognizesAccessKey="True" />
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Frame" Property="Opacity" Value="0.85" />
              </Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Setter TargetName="Frame" Property="BorderThickness" Value="2" />
                <Setter TargetName="Frame" Property="BorderBrush" Value="#126EAC" />
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="Frame" Property="Opacity" Value="0.55" />
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <DockPanel Name="RootPanel">
  <!-- 右上の × は出さない（画面下のボタンで操作を終える）．独自のタイトル行でウィンドウの移動と最小化だけを残す． -->
  <Border Name="TitleBar" DockPanel.Dock="Top" Background="#22324A" Padding="12,0,0,0" Height="34">
    <DockPanel>
      <Button Name="MinimizeButton" DockPanel.Dock="Right" Content="最小化"
              Foreground="#FFFFFF" Background="Transparent" BorderThickness="0" Padding="16,0" FontSize="13" Cursor="Hand">
        <Button.Template>
          <ControlTemplate TargetType="Button">
            <Border Name="Back" Background="{TemplateBinding Background}" Padding="{TemplateBinding Padding}"
                    BorderBrush="#FFFFFF" BorderThickness="0">
              <ContentPresenter VerticalAlignment="Center" />
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Back" Property="Background" Value="#3A4F6E" />
              </Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Setter TargetName="Back" Property="BorderThickness" Value="2" />
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Button.Template>
      </Button>
      <TextBlock Name="TitleText" Foreground="#FFFFFF" FontSize="13" VerticalAlignment="Center" TextTrimming="CharacterEllipsis" />
    </DockPanel>
  </Border>
  <Grid>
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto" />
      <RowDefinition Height="*" />
      <RowDefinition Height="Auto" />
    </Grid.RowDefinitions>
    <!-- 固定する部分：フェーズとステップ，画面タイトル．説明文は下のスクロール部分の先頭に置く
         （小さい画面・表示倍率が大きいときに，固定部分だけで高さを使い切らないため）． -->
    <Border Name="HeaderBand" Background="#FFFFFF" BorderBrush="#2F6FB5" BorderThickness="0,6,0,1" Padding="20,8,20,9">
      <StackPanel>
        <WrapPanel Name="StepBar" Margin="0,0,0,4" Visibility="Collapsed" />
        <DockPanel>
          <Border Name="Badge" DockPanel.Dock="Right" CornerRadius="5" Padding="10,4" Margin="12,3,0,0"
                  VerticalAlignment="Top" Visibility="Collapsed">
            <TextBlock Name="BadgeText" FontSize="13.5" FontWeight="Bold" Foreground="#FFFFFF" />
          </Border>
          <TextBlock Name="Heading" FontSize="23" FontWeight="Bold" TextWrapping="Wrap" />
        </DockPanel>
      </StackPanel>
    </Border>
    <ScrollViewer Name="ContentScroll" Grid.Row="1" Padding="20,10,18,9"
                  VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
      <StackPanel>
        <TextBlock Name="Description" Foreground="#22374F" FontSize="15.5" TextWrapping="Wrap" Margin="0,0,0,8" />
        <StackPanel Name="Messages" />
        <StackPanel Name="SourcePreviews" />
        <StackPanel Name="Cards" />
        <Expander Name="Details" Header="TA・教員向けの詳細（必要なときだけ開く）" Foreground="#4C6076" Margin="0,8,0,0" Visibility="Collapsed">
          <StackPanel Name="DetailItems" Margin="13,8,0,0" />
        </Expander>
      </StackPanel>
    </ScrollViewer>
    <Border Grid.Row="2" Background="#FFFFFF" BorderBrush="#CDDAE8" BorderThickness="0,1,0,0" Padding="24,12,16,5">
      <StackPanel>
        <TextBlock Name="FooterNote" TextWrapping="Wrap" Foreground="#405974" />
        <TextBlock Name="Prompt" TextWrapping="Wrap" FontWeight="SemiBold" />
        <TextBox Name="TextInput" Visibility="Collapsed" FontSize="17" MinHeight="34" Padding="6"
                 MaxLength="128" Margin="0,6,8,10" />
        <PasswordBox Name="SecretInput" Visibility="Collapsed" FontSize="17" MinHeight="34" Padding="6"
                     MaxLength="128" Margin="0,6,8,10" />
        <!-- 広いとき：左に補助，右に主ボタン．狭いとき：主ボタンを下の行に移し，どちらも折り返す（見切れない）． -->
        <Grid Name="ButtonGrid" Margin="0,5,0,0">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*" />
            <ColumnDefinition Width="Auto" />
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto" />
            <RowDefinition Height="Auto" />
          </Grid.RowDefinitions>
          <WrapPanel Name="SubButtons" Grid.Column="0" HorizontalAlignment="Left" VerticalAlignment="Bottom" />
          <WrapPanel Name="MainButtons" Grid.Column="1" HorizontalAlignment="Right" VerticalAlignment="Bottom" />
        </Grid>
        <ProgressBar Name="Signal" IsIndeterminate="True" Height="4" Margin="0,3,8,7" Foreground="#15549A" />
      </StackPanel>
    </Border>
  </Grid>
  </DockPanel>
</Window>
'@)
        $window.Title = $Title
        # 標準のタイトルバー（× を含む）の代わりの行．ドラッグで移動，「最小化」でタスクバーへ．
        $window.FindName('TitleText').Text = $Title
        $window.FindName('TitleBar').Add_MouseLeftButtonDown({
            param($sender, $eventArgs)
            try { $script:view.Window.DragMove() } catch {}
        })
        $window.FindName('MinimizeButton').Add_Click({ $script:view.Window.WindowState = 'Minimized' })
        $window.Add_SizeChanged({ try { Update-ScreenButtonLayout } catch {} })
        # 枠なしのウィンドウを最大化（Win+↑ や上端へのドラッグ）すると，画面の外へ枠の幅だけはみ出して上端が見切れる．
        # 最大化中はその幅だけ内側に寄せる．
        $window.Add_StateChanged({
            param($sender, $eventArgs)
            $root = $sender.FindName('RootPanel')
            if ($sender.WindowState -eq 'Maximized') {
                $border = [System.Windows.SystemParameters]::WindowResizeBorderThickness
                $root.Margin = [System.Windows.Thickness]::new($border.Left + 1, $border.Top + 1, $border.Right + 1, $border.Bottom + 1)
            } else {
                $root.Margin = [System.Windows.Thickness]::new(0)
            }
        })
        $area = [System.Windows.SystemParameters]::WorkArea
        $window.Width = [Math]::Min($window.Width, [Math]::Max($window.MinWidth, $area.Width - 30))
        $window.Height = [Math]::Min($window.Height, [Math]::Max($window.MinHeight, $area.Height - 30))
        $script:view = @{
            Window = $window
            HeaderBand = $window.FindName('HeaderBand')
            StepBar = $window.FindName('StepBar')
            Badge = $window.FindName('Badge')
            BadgeText = $window.FindName('BadgeText')
            PromptWatch = [Diagnostics.Stopwatch]::StartNew()
            Heading = $window.FindName('Heading')
            Description = $window.FindName('Description')
            Scroll = $window.FindName('ContentScroll')
            Messages = $window.FindName('Messages')
            SourcePreviews = $window.FindName('SourcePreviews')
            Cards = $window.FindName('Cards')
            Details = $window.FindName('Details')
            DetailItems = $window.FindName('DetailItems')
            FooterNote = $window.FindName('FooterNote')
            Prompt = $window.FindName('Prompt')
            TextInput = $window.FindName('TextInput')
            SecretInput = $window.FindName('SecretInput')
            SubButtons = $window.FindName('SubButtons')
            MainButtons = $window.FindName('MainButtons')
            Signal = $window.FindName('Signal')
            Checks = @{}
            Request = $null
            AllowClose = $false
        }
        $script:view.Heading.Text = '準備しています…'
        $window.Add_Closing({
            param($sender, $eventArgs)
            if ($script:view.AllowClose) { return }
            $eventArgs.Cancel = $true
            $script:view.FooterNote.Text = $(if ($script:view.Request) {
                '画面下のボタンから操作を選んでください．'
            } else {
                '処理が終わるまでお待ちください．'
            })
        })

        $window.Add_PreviewKeyDown({
            param($sender, $eventArgs)
            # Enter の押しっぱなし（自動リピート）では，次の画面の確認ボタンを押さない．押し直しだけを受け付ける．
            if ($eventArgs.IsRepeat -and $eventArgs.Key -in @([System.Windows.Input.Key]::Enter, [System.Windows.Input.Key]::Space)) {
                $eventArgs.Handled = $true
                return
            }
            if ($script:view.Request.AllowTaShortcut -and
                $eventArgs.Key -eq [System.Windows.Input.Key]::F12 -and
                $eventArgs.KeyboardDevice.Modifiers -eq ([System.Windows.Input.ModifierKeys]::Control -bor [System.Windows.Input.ModifierKeys]::Shift)) {
                $eventArgs.Handled = $true
                Submit-ScreenReply -Value 'ta'
            }
        })

        $timer = New-Object System.Windows.Threading.DispatcherTimer
        $timer.Interval = [TimeSpan]::FromMilliseconds(65)
        $timer.Add_Tick({
            try {
                $command = $null
                while ($script:channel.Commands.TryDequeue([ref]$command)) {
                    switch ($command.Type) {
                        Stage {
                            Set-ScreenBusy -Busy $true
                            $colors = $script:palette[$command.Tone]
                            if (-not $colors) { $colors = $script:palette.Normal }
                            $script:view.HeaderBand.Background = $colors.Back
                            $script:view.HeaderBand.BorderBrush = $colors.Accent
                            $script:view.Heading.Text = $command.Title
                            $script:view.Heading.Foreground = $colors.Heading
                            $script:view.Description.Text = $command.Description
                            $script:view.Description.FontWeight = $(if ($command.Strong) { 'Bold' } else { 'Normal' })
                            $script:view.Description.FontSize = $(if ($command.Strong) { 18 } else { 15.5 })
                            Update-ScreenSteps -Steps $command.Steps -Index $command.StepIndex -PhaseLabel $command.PhaseLabel -PhaseColor $command.PhaseColor
                            switch ($command.Action) {
                                'TA'   { $script:view.Badge.Background = '#B3261E'; $script:view.BadgeText.Text = '✋ 手を挙げて TA を呼ぶ'; $script:view.Badge.Visibility = 'Visible' }
                                'Self' { $script:view.Badge.Background = '#8A5D00'; $script:view.BadgeText.Text = '⚠ 自分で対処できます'; $script:view.Badge.Visibility = 'Visible' }
                                default { $script:view.Badge.Visibility = 'Collapsed' }
                            }
                            if ($command.Status) {
                                # 「未提出で終了」など，その画面の状態を言葉で示す（色だけに頼らない）．
                                # 対処の表示（TA を呼ぶ・自分で対処）があれば消さずに並べる．
                                if ($script:view.Badge.Visibility -eq 'Visible') {
                                    $script:view.BadgeText.Text = "$($command.Status) ／ $($script:view.BadgeText.Text)"
                                } else {
                                    $script:view.Badge.Background = '#3B4A5E'
                                    $script:view.BadgeText.Text = $command.Status
                                }
                                $script:view.Badge.Visibility = 'Visible'
                            }
                            $script:view.Messages.Children.Clear()
                            $script:view.SourcePreviews.Children.Clear()
                            $script:view.DetailItems.Children.Clear()
                            $script:view.Details.IsExpanded = $false
                            $script:view.Details.Visibility = 'Collapsed'
                            $script:view.Scroll.ScrollToTop()
                        }
                        Message {
                            $panel = $script:view.Messages
                            Add-ScreenText -Panel $panel -Text $command.Text -Tone $command.Tone
                            if ($panel.Children.Count -gt 180) { $panel.Children.RemoveAt(0) }
                            if ($script:view.Request.Kind -eq 'Monitor') { $script:view.Scroll.ScrollToEnd() }
                        }
                        Callout {
                            Add-ScreenCallout -Panel $script:view.Messages -Title $command.Title -Lines $command.Lines -Tone $command.Tone -Large:$command.Large
                            if ($script:view.Request.Kind -eq 'Monitor') { $script:view.Scroll.ScrollToEnd() }
                        }
                        SourcePreview {
                            Add-ScreenSourcePreview -Name $command.Name -Path $command.Path
                        }
                        Detail {
                            $script:view.Details.Visibility = 'Visible'
                            Add-ScreenText -Panel $script:view.DetailItems -Text $command.Text -Tone Muted -Size 13
                        }
                        Prompt { Show-ScreenPrompt -Request $command }
                        Busy   { Set-ScreenBusy -Busy $true }
                        Close  { $script:view.AllowClose = $true; $script:view.Window.Close(); return }
                    }
                    $command = $null
                }
            } catch {
                $script:channel.Failure = $_.Exception.Message
                $script:view.AllowClose = $true
                $script:view.Window.Close()
            }
        })
        $window.Add_ContentRendered({ $script:channel.Ready = $true })
        $timer.Start()
        try { [void]$window.ShowDialog() } finally { $timer.Stop() }
    } catch {
        $script:channel.Failure = $_.Exception.Message
    } finally {
        $script:channel.Ended = $true
    }
}

function Open-CaptureInterface {
    param([string]$Title)

    $script:interface = [hashtable]::Synchronized(@{
        Commands = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
        InputLock = [object]::new()
        ActivePrompt = ''
        Reply = $null
        Ready = $false
        Ended = $false
        Failure = ''
    })
    $state = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $sourceReader = [System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new(
        'Read-CaptureSourceFile', ${function:Read-CaptureSourceFile}.ToString())
    $state.Commands.Add($sourceReader)
    $runspace = [runspacefactory]::CreateRunspace($state)
    $runspace.ApartmentState = 'STA'
    $runspace.ThreadOptions = 'ReuseThread'
    $runspace.Open()
    $ui = [powershell]::Create()
    $ui.Runspace = $runspace
    $script:uiRunspace = $runspace
    $script:uiPowerShell = $ui
    [void]$ui.AddScript(${function:Show-CaptureInterface}.ToString()).AddArgument($script:interface).AddArgument($Title)
    $script:uiWork = $ui.BeginInvoke()

    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (-not $script:interface.Ready) {
        Assert-CaptureInterface
        if ($timer.Elapsed.TotalSeconds -ge 15) { throw '確認画面の起動に時間がかかりすぎています．' }
        Start-Sleep -Milliseconds 40
    }
}

function Assert-CaptureInterface {
    if (-not $script:interface -or $script:interface.Ended -or $script:uiWork.IsCompleted) {
        $reason = $script:interface.Failure
        if (-not $reason -and $script:uiPowerShell.Streams.Error.Count -gt 0) {
            $reason = $script:uiPowerShell.Streams.Error[0].Exception.Message
        }
        throw "操作画面を表示できませんでした．$reason"
    }
}

function Close-CaptureInterface {
    if ($script:interface -and -not $script:interface.Ended) {
        $script:interface.Commands.Enqueue(@{ Type = 'Close' })
        if ($script:uiWork -and -not $script:uiWork.AsyncWaitHandle.WaitOne(3000)) {
            $script:uiPowerShell.Stop()
        }
    }
    if ($script:uiPowerShell) { $script:uiPowerShell.Dispose() }
    if ($script:uiRunspace) { $script:uiRunspace.Dispose() }
}

# ---------------------------------------------------------
# 段階（① 開始前 青／② 解答 緑／③ 提出・退室 オレンジ／④ 試験後 紫）．左上の表示と，ステップの「現在」に使う．
# ---------------------------------------------------------
$script:CapturePhases = @{
    '1' = @{ Label = '① 開始前';     Color = '#1F5FA8' }
    '2' = @{ Label = '② 解答';       Color = '#2E7D32' }
    '3' = @{ Label = '③ 提出・退室'; Color = '#A8500A' }   # 白文字とのコントラスト 4.5:1 以上
    '4' = @{ Label = '④ 試験後';     Color = '#6A3FA0' }
}

# 起動と提出の流れ．各ステップの段階（①〜④）もここで決める．
$script:CaptureFlows = @{
    Start = @(
        @{ Label = '準備の確認'; Phase = '1' }
        @{ Label = '学籍番号'; Phase = '1' }
        @{ Label = '撮影開始'; Phase = '1' }
        @{ Label = '解答用フォルダ'; Phase = '2' }
    )
    Submit = @(
        @{ Label = '提出の準備'; Phase = '3' }
        @{ Label = '提出前の確認'; Phase = '3' }
        @{ Label = 'USB で提出'; Phase = '3' }
        @{ Label = '退出・再提出'; Phase = '3' }
    )
}
$script:flowName = ''
$script:flowStep = 0
$script:stageTitle = ''
$script:logWriter = $null
$script:promptInfo = $null

function Set-CaptureFlow {
    param([ValidateSet('Start','Submit')][string]$Name, [int]$Step = 1)
    $script:flowName = $Name
    $script:flowStep = $Step
}

function Set-CaptureLogWriter {
    # 画面で押したボタンを起動・提出ログに残す（入力した文字や PIN は残さない）．
    param([scriptblock]$Writer)
    $script:logWriter = $Writer
}

function Write-CaptureOperationLog {
    param([string]$Message)
    if (-not $script:logWriter) { return }
    try { & $script:logWriter $Message } catch {}
}

function Set-CaptureStage {
    param(
        [string]$Title,
        [string]$Description = '',
        [ValidateSet('Normal','Error','Warning','Success')][string]$Tone = 'Normal',   # 処理の状態の色
        [int]$Step = 0,              # 0 は前のステップのまま
        [ValidateSet('','TA','Self')][string]$Action = '',
        [ValidateSet('','1','2','3','4')][string]$Phase = '',   # 省略時はステップから決める（段階の色）
        [string]$Status = '',        # 右上に言葉で出す状態（例「未提出で終了」）
        [switch]$Strong              # 説明文を太字で大きくする（最後の案内など）
    )
    Assert-CaptureInterface
    $script:textPending = ''
    if ($Step -gt 0) { $script:flowStep = $Step }
    $flow = $script:CaptureFlows[$script:flowName]
    $steps = $null
    $index = 0
    if ($flow) {
        $steps = @($flow | ForEach-Object { $_.Label })
        $index = $script:flowStep
    }
    if (-not $Phase -and $flow -and $index -ge 1 -and $index -le $flow.Count) { $Phase = $flow[$index - 1].Phase }
    if ($Phase -eq '4') { $steps = $null; $index = 0 }      # 試験後はステップを出さない
    if (-not $Action -and $Tone -eq 'Error') { $Action = 'TA' }
    $phaseInfo = $script:CapturePhases[$Phase]
    $script:stageTitle = $Title
    $script:interface.Commands.Enqueue(@{
        Type = 'Stage'; Title = $Title; Description = $Description; Tone = $Tone
        Steps = $steps; StepIndex = $index; Action = $Action
        PhaseLabel = $(if ($phaseInfo) { $phaseInfo.Label } else { '' }); PhaseColor = $(if ($phaseInfo) { $phaseInfo.Color } else { '' })
        Status = $Status; Strong = $Strong.IsPresent
    })
}

function Write-CaptureCallout {
    param(
        [string]$Title,
        [string[]]$Lines = @(),
        [ValidateSet('Info','Success','Warning','Error')][string]$Tone = 'Info',
        [switch]$Large
    )
    Assert-CaptureInterface
    $script:interface.Commands.Enqueue(@{
        Type = 'Callout'; Title = $Title; Lines = @($Lines | Where-Object { $_ }); Tone = $Tone; Large = $Large.IsPresent
    })
}

function Write-CaptureText {
    param(
        [Parameter(Position=0,ValueFromPipeline)]$Object,
        [string]$ForegroundColor,
        [string]$BackgroundColor,
        [switch]$NoNewline
    )
    process {
        $text = $script:textPending + ($Object -join ' ')
        if ($NoNewline) { $script:textPending = $text; return }
        $script:textPending = ''
        $text = $text.Trim()
        if (-not $text -or $text -match '^[=\-]{8,}$') { return }
        $tone = @{ Red = 'Error'; Yellow = 'Warning'; Green = 'Success'; Cyan = 'Info'; DarkGray = 'Muted' }[$(if ($ForegroundColor) { $ForegroundColor } else { 'White' })]
        if (-not $tone) { $tone = 'Normal' }
        $script:interface.Commands.Enqueue(@{ Type = 'Message'; Text = $text; Tone = $tone })
    }
}

function Write-CaptureSourcePreview {
    param([string]$Name, [string]$Path)
    $script:interface.Commands.Enqueue(@{ Type = 'SourcePreview'; Name = $Name; Path = $Path })
}

function Write-CaptureDetail {
    param([string]$Text)
    $script:interface.Commands.Enqueue(@{ Type = 'Detail'; Text = $Text.Trim() })
}

function Start-CapturePrompt {
    param(
        [string]$Text,
        [System.Collections.IDictionary]$Choices,
        [string]$Primary,
        [ValidateSet('Choice','Text','Secret','Monitor')][string]$Kind = 'Choice',
        [object[]]$Cards = @(),
        [switch]$Caution,
        [switch]$AllowTaShortcut,
        [System.Collections.IDictionary]$Tones = $null,  # キーごとの色: Primary / Success / Caution / Danger / Warning / Quiet / Normal
        [string]$Focus = ''                               # 初期フォーカスと Enter を割り当てるキー（取り消せない確認では 'back'）
    )
    Assert-CaptureInterface
    $id = [guid]::NewGuid().ToString('N')
    $script:promptInfo = @{ Id = $id; Choices = $Choices; Kind = $Kind; Stage = $script:stageTitle }
    [Threading.Monitor]::Enter($script:interface.InputLock)
    try {
        if ($script:interface.Reply -and $script:interface.Reply.Secret) { $script:interface.Reply.Secret.Dispose() }
        $script:interface.Reply = $null
        $script:interface.ActivePrompt = $id
    } finally {
        [Threading.Monitor]::Exit($script:interface.InputLock)
    }
    $script:interface.Commands.Enqueue(@{
        Type = 'Prompt'; Id = $id; Text = $Text; Kind = $Kind
        Choices = $Choices; Primary = $Primary; Cards = $Cards; Caution = $Caution.IsPresent; AllowTaShortcut = $AllowTaShortcut.IsPresent
        Tones = $Tones; Focus = $Focus
    })
    return $id
}

function Write-CapturePromptLog {
    param([string]$Id, $Answer)
    $info = $script:promptInfo
    if (-not $info -or $info.Id -ne $Id) { return }
    $value = [string]$Answer.Value
    $label = $value
    if ($value -eq 'ta') { $label = 'TA 用ショートカット' }
    elseif ($value -match '^ai_[0-9]+$') { $label = 'AIアプリを終了' }
    elseif ($value -match '^jupyter_[0-9]+$') { $label = 'Jupyter を終了' }
    elseif ($value -match '^app_[0-9]+$') { $label = 'アプリに終了を依頼' }
    elseif ($info.Choices -and $info.Choices.Contains($value)) { $label = [string]$info.Choices[$value] }
    $message = "操作: 「$label」 ／ 画面: $($info.Stage)"
    if ($info.Kind -in @('Text','Secret') -and $value -ne 'back') { $message += ' （入力あり）' }
    Write-CaptureOperationLog $message
}

function Receive-CapturePrompt {
    param([string]$Id, [int]$TimeoutMilliseconds = -1)

    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        Assert-CaptureInterface
        $answer = $null
        [Threading.Monitor]::Enter($script:interface.InputLock)
        try {
            if ($script:interface.Reply -and $script:interface.Reply.Id -eq $Id) {
                $answer = $script:interface.Reply
                $script:interface.Reply = $null
            }
        } finally {
            [Threading.Monitor]::Exit($script:interface.InputLock)
        }
        if ($answer) {
            # ログはロックの外で書き，画面の操作を止めない．
            Write-CapturePromptLog -Id $Id -Answer $answer
            return $answer
        }
        if ($TimeoutMilliseconds -eq 0) { return }
        Start-Sleep -Milliseconds 45
    } while ($TimeoutMilliseconds -lt 0 -or $timer.ElapsedMilliseconds -lt $TimeoutMilliseconds)
}

function Close-CapturePrompt {
    # A queued action takes precedence over beginning a USB write.
    param([string]$Id)
    [Threading.Monitor]::Enter($script:interface.InputLock)
    try {
        if ($script:interface.Reply -and $script:interface.Reply.Id -eq $Id) { return $false }
        if ($script:interface.ActivePrompt -eq $Id) { $script:interface.ActivePrompt = '' }
    } finally {
        [Threading.Monitor]::Exit($script:interface.InputLock)
    }
    $script:interface.Commands.Enqueue(@{ Type = 'Busy' })
    return $true
}

function Read-CaptureChoice {
    param([string]$Text, [System.Collections.IDictionary]$Choices, [string]$Primary, [switch]$Caution, [switch]$AllowTaShortcut,
        [System.Collections.IDictionary]$Tones = $null)
    $id = Start-CapturePrompt -Text $Text -Choices $Choices -Primary $Primary -Caution:$Caution -AllowTaShortcut:$AllowTaShortcut -Tones $Tones
    return (Receive-CapturePrompt -Id $id).Value
}

function Read-CaptureConfirmation {
    # -Caution: 取り消せない操作（赤・Enter では押せない）  -Positive: 開始・提出など前へ進む操作（緑）
    param([string]$Text, [string]$Confirm = '続ける', [string]$Back = '戻る', [switch]$Caution, [switch]$Positive)
    $tones = $null
    if ($Positive -and -not $Caution) { $tones = @{ yes = 'Success' } }
    return (Read-CaptureChoice -Text $Text -Choices ([ordered]@{ back = $Back; yes = $Confirm }) -Primary 'yes' -Caution:$Caution -Tones $tones) -eq 'yes'
}

function Read-CaptureText {
    param([string]$Text, [string]$Continue = '次へ', [string]$Back = '', [switch]$Secret)
    $kind = 'Text'
    if ($Secret) { $kind = 'Secret' }
    $buttons = [ordered]@{}
    if ($Back) { $buttons.back = $Back }
    $buttons.ok = $Continue
    $id = Start-CapturePrompt -Text $Text -Choices $buttons -Primary 'ok' -Kind $kind
    $reply = Receive-CapturePrompt -Id $id
    if ($reply.Value -eq 'back') { return }
    if ($Secret) { return $reply.Secret }
    return $reply.Text
}

function Wait-CaptureClose {
    # TA に見せる画面では，学生がすぐ閉じないよう控えめなボタンにする．
    param([string]$Label = '閉じる', [switch]$KeepForTa)
    if ($KeepForTa) {
        [void](Read-CaptureChoice -Text '' -Choices ([ordered]@{ close = 'TA の確認後に閉じる' }) -Tones @{ close = 'Quiet' })
        return
    }
    [void](Read-CaptureChoice -Text '' -Choices ([ordered]@{ close = $Label }) -Primary 'close')
}

function Get-CaptureApplicationReview {
    param([object[]]$Processes, [int[]]$AiIds)

    $editorNames = @{
        'Code' = 'Visual Studio Code'
        'Code - Insiders' = 'Visual Studio Code Insiders'
        'devenv' = 'Visual Studio'
        'notepad' = 'メモ帳'
        'notepad++' = 'Notepad++'
        'pythonw' = 'IDLE / Python'
    }
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $browserNames = '^(chrome|msedge|firefox|brave|opera|msedge_proxy)$'
    $apps = @(foreach ($process in $processes) {
        try {
            if ($process.SessionId -ne $sessionId) { continue }
            $name = $process.ProcessName
            $isAi = $aiIds -contains $process.Id
            $isJupyter = $name -like 'jupyter*'
            if (-not ($isAi -or $isJupyter -or $editorNames.ContainsKey($name))) { continue }
            $title = $process.MainWindowTitle
            $isBrowserTab = $isAi -and $name -match $browserNames
            $kind = 'Editor'
            $label = $editorNames[$name]
            if ($isBrowserTab) {
                $kind = 'BrowserTab'
                $label = $title
            } elseif ($isAi) {
                $kind = 'AI'
                $label = $name
            } elseif ($isJupyter) {
                $kind = 'Jupyter'
                $label = 'Jupyter'
            }
            $canClose = $process.MainWindowHandle -ne [IntPtr]::Zero -and -not $isJupyter -and -not $isBrowserTab -and
                ($name -ne 'pythonw' -or $title -match '\bIDLE\b|Python Shell')
            if ($kind -eq 'Editor' -and -not $canClose) { continue }
            [pscustomobject]@{ Process = $process; Label = $label; Title = $title; Kind = $kind; CanClose = $canClose }
        } catch {
            Write-Verbose "アプリを確認できませんでした: $($_.Exception.Message)"
        }
    })
    foreach ($group in ($apps | Group-Object -Property Kind, Label | Sort-Object Name)) {
        $app = $group.Group[0]
        $title = "$($app.Label)を保存して閉じる"
        $instruction = "$($app.Label)で作業を保存し，アプリを閉じてください．"
        $note = ''
        switch ($app.Kind) {
            'BrowserTab' {
                $title = '生成AIのタブを閉じる'
                $instruction = 'ブラウザーで次のタブを閉じてください．'
                $note = $app.Label
            }
            'AI' {
                $title = "生成AI（$($app.Label)）を閉じる"
                $instruction = "作業を保存してから「AIアプリを終了」を押してください．バックグラウンドで動作中の $($app.Label) も終了します．"
            }
            'Jupyter' {
                $title = 'Jupyter を終了する'
                $instruction = '開いているノートブックをすべて保存してから「Jupyter を終了」を押してください．'
                $note = 'この Jupyter から起動したカーネルや実行中の処理も終了します．'
            }
        }
        [pscustomobject]@{
            Title = $title
            Instruction = $instruction
            Settings = ''
            ConfirmRadio = ''
            Kind = $app.Kind
            StopTargets = @(if ($app.Kind -in 'AI','Jupyter') { $group.Group | ForEach-Object { $_.Process } })
            Windows = @($group.Group | Where-Object CanClose)
            Note = $note
        }
    }
}

function Request-StartupWindowClose {
    param([object[]]$Windows)
    $success = $true
    foreach ($editor in $Windows) {
        try {
            $editor.Process.Refresh()
            if (-not $editor.Process.HasExited -and -not $editor.Process.CloseMainWindow()) { $success = $false }
        } catch {
            $success = $false
            Write-Verbose "アプリに終了を依頼できませんでした: $($editor.Label) / $($_.Exception.Message)"
        }
    }
    return $success
}

function Stop-CaptureJupyterTree {
    param([Diagnostics.Process]$Root)
    if (-not ('CaptureReview.ProcessTree' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace CaptureReview {
    public static class ProcessTree {
        [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
        private struct Entry {
            public uint Size, Usage, Id;
            public UIntPtr Heap;
            public uint Module, Threads, Parent;
            public int Priority;
            public uint Flags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst=260)] public string Name;
        }
        [DllImport("kernel32", SetLastError=true)]
        private static extern SafeFileHandle CreateToolhelp32Snapshot(uint flags, uint id);
        [DllImport("kernel32", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern bool Process32FirstW(SafeFileHandle handle, ref Entry entry);
        [DllImport("kernel32", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern bool Process32NextW(SafeFileHandle handle, ref Entry entry);

        public static void Stop(Process root) {
            if (root.HasExited) return;
            var children = new Dictionary<int,List<int>>();
            using (var snapshot = CreateToolhelp32Snapshot(2, 0)) {
                if (snapshot.IsInvalid) throw new Win32Exception();
                var entry = new Entry { Size = (uint)Marshal.SizeOf(typeof(Entry)) };
                if (!Process32FirstW(snapshot, ref entry)) throw new Win32Exception();
                do {
                    int parent = (int)entry.Parent;
                    if (!children.ContainsKey(parent)) children[parent] = new List<int>();
                    children[parent].Add((int)entry.Id);
                } while (Process32NextW(snapshot, ref entry));
                if (Marshal.GetLastWin32Error() != 18) throw new Win32Exception();
            }
            StopBranch(root, children, root.SessionId);
        }
        private static void StopBranch(Process process, Dictionary<int,List<int>> children, int session) {
            if (process.HasExited) return;
            DateTime started = process.StartTime;
            List<int> ids;
            if (children.TryGetValue(process.Id, out ids)) {
                children.Remove(process.Id);
                foreach (int id in ids) {
                    Process child;
                    try { child = Process.GetProcessById(id); }
                    catch (ArgumentException) { continue; }
                    using (child) {
                        if (child.HasExited || child.SessionId != session || child.StartTime < started) continue;
                        StopBranch(child, children, session);
                    }
                }
            }
            if (!process.HasExited) process.Kill();
            if (!process.WaitForExit(1500)) throw new TimeoutException();
        }
    }
}
'@ -ErrorAction Stop
    }
    [CaptureReview.ProcessTree]::Stop($Root)
}

function Read-CaptureReview {
    param([object[]]$Items, [string]$Title, [string]$Cancel, [string]$Feedback, [switch]$CanRetainSubmission)

    Set-CaptureStage -Title $Title -Description 'オレンジの枠の項目を上から順に対応し，終わったら右下の「再確認」を押してください．' -Tone Warning -Action Self
    if ($Feedback) { Write-CaptureCallout -Tone Info -Lines @($Feedback) }
    $cards = @(for ($i = 0; $i -lt $Items.Count; $i++) {
        $item = $Items[$i]
        $action = ''
        if ($item.StopTargets) { $action = "$($item.Kind.ToLowerInvariant())_$i" }
        elseif ($item.Windows.Count -gt 0) { $action = "app_$i" }
        @{
            Title = $item.Title; Instruction = $item.Instruction; Note = $item.Note
            Settings = $item.Settings; ConfirmRadio = $item.ConfirmRadio; Action = $action
        }
    })

    $choices = [ordered]@{ cancel = $Cancel }
    if ($CanRetainSubmission) { $choices.keep = '再提出せずに退出する' }
    $choices.recheck = '再確認'
    $id = Start-CapturePrompt -Text "対応が必要な項目：$($cards.Count) 件" -Cards $cards -Choices $choices -Primary 'recheck'
    $reply = Receive-CapturePrompt -Id $id
    $message = ''
    if ($reply.Value -match '^(?:ai|jupyter)_([0-9]+)$') {
        $item = $Items[[int]$Matches[1]]
        $targets = @($item.StopTargets)
        if ($targets.Count -gt 0) {
            $isJupyter = $item.Kind -eq 'Jupyter'
            $name = if ($isJupyter) { 'Jupyter' } else { $targets[0].ProcessName }
            $warning = if ($isJupyter) { 'Jupyter と，そこから起動したカーネルや処理を終了します．ノートブックを保存しましたか？' }
                else { "$name を終了します．未保存の内容は失われる場合があります．" }
            if (Read-CaptureConfirmation -Text $warning -Confirm '終了する' -Caution) {
                $failed = $false
                foreach ($target in $targets) {
                    try {
                        if ($target.HasExited) { continue }
                        if ($isJupyter) {
                            # Windows のランチャー配下で動くサーバーも一緒に終了する．
                            Stop-CaptureJupyterTree -Root $target
                        } else {
                            $target.Kill()
                        }
                        if (-not $target.WaitForExit(1000)) { $failed = $true }
                    } catch {
                        $failed = $true
                    }
                }
                if ($failed) { $message = "$name の終了を確認できませんでした．再確認しても残る場合は TA に知らせてください．" }
            }
        }
    } elseif ($reply.Value -match '^app_([0-9]+)$') {
        $index = [int]$Matches[1]
        if (Request-StartupWindowClose -Windows $Items[$index].Windows) {
            $message = '保存の確認が出たら，アプリ側で保存して閉じてください．'
        } else {
            $message = 'アプリ側で作業を保存してから閉じてください．'
        }
    }
    return @{ Cancelled = $reply.Value -eq 'cancel'; RetainSubmission = $reply.Value -eq 'keep'; Checked = $reply.Checked; Feedback = $message }
}

Export-ModuleMember -Function Read-CaptureSourceFile, Write-CaptureSourcePreview, Open-CaptureInterface, Close-CaptureInterface, Assert-CaptureInterface, Set-CaptureStage, Set-CaptureFlow, Set-CaptureLogWriter, Write-CaptureText, Write-CaptureCallout, Write-CaptureDetail, Start-CapturePrompt, Receive-CapturePrompt, Close-CapturePrompt, Read-CaptureChoice, Read-CaptureConfirmation, Read-CaptureText, Wait-CaptureClose, Get-CaptureApplicationReview, Read-CaptureReview
