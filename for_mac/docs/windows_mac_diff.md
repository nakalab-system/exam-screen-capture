# Windows版とmac版の違い

この資料は、現在の `main` に入っている次の実運用版を、実コードを基準に比較したものです。

- Windows版: リポジトリ直下の `1_start.bat` / `start.ps1` / `capture.ps1` / `2_submit.bat` / `submit.ps1`
- mac版: `for_mac/配布用formac/CaptureSystem`

## 共通して実装済みの機能

現在はmac版も単純な撮影だけの版ではありません。次の主要機能は両方にあります。

- 学籍番号（8桁）の入力確認
- 1〜59秒のランダム間隔での JPEG 撮影
- 画面上部の常時ステータス表示
- 開始前のインターネット接続確認
- 試験中のインターネット監視と警告ロック
- Bluetooth ON の開始前確認、試験中監視、提出前確認
- TA用USB + PIN による警告ロック解除
- 当日の未提出データの再開
- 作成済み ZIP からの復元再開
- ZIP の作成・整合性検証と、失敗時の元データ保全

## 主な差分

| 項目 | Windows版 | mac版 |
|---|---|---|
| 実装技術 | Batch + Windows PowerShell 5.1 + WPF / WinForms | POSIX shell + `osascript` + `screencapture` + Swift（任意） |
| 撮影範囲 | 接続された全モニタを1枚に結合 | `screencapture -m` によるメインモニタのみ |
| 画像保存 | 一時ファイルから確定名へ切り替え | 確定名へ直接撮影後、`uchg` で保護 |
| 内部保存先 | `%LOCALAPPDATA%\Microsoft\CaptureSystem` | 配布した `CaptureSystem` 直下の隠しフォルダ |
| 解答フォルダ | Desktop / Downloads / `C:\ExamSystem` / LocalAppData 等から利用可能な場所を選択 | Desktop を優先し、失敗時は Downloads |
| Bluetooth 検知 | Windows Runtime の Radio API | macOS 標準 `IOBluetoothHostController.powerState` |
| 生成AI検知 | ChatGPT / Claude / Gemini / Copilot / Perplexity / DeepSeek / Ollama 等のアプリ・ブラウザタイトルを確認 | 未対応 |
| 警告までの動作 | ネット接続は即時ロック。Bluetooth / 生成AI は上部案内後、30秒継続でロック | ネット接続は即時ロック。Bluetooth は上部案内後、30秒継続でロック |
| ロック解除認証 | USB上のマーカー + PFX証明書 + PFXのPIN + 証明書指紋 | USB上の `ta_unlock.key` + ランダム鍵 + SHA-256照合 + PINハッシュ |
| Swift がない場合 | 該当なし | 上部バーを無効化し、ロックは `osascript` の簡易画面に切り替え |
| 提出前の解答検査 | ファイル名、署名、形式、空ファイル、Jupyter ファイル等を詳細確認 | キャプチャ画像の存在確認が中心で、解答コードの検査は未対応 |
| 自動修正 | 署名などの修正案、一時ファイル置換、競合検出、バックアップがある | 未対応 |
| USB提出 | 解答 + 撮影ZIPをコピーし、サイズ・ハッシュ照合後に安全な取り外しを試行 | ローカルの解答フォルダへZIPを作り、USBへのコピーは手動 |
| 提出後の状態 | 撮影を継続したまま、退出または再提出を選択 | `finish.sh` で撮影を停止し、ZIP検証後に元の撮影データを削除 |
| 再提出 | 提出回数と退出状態を管理し、TA許可で再開 | ZIP復元で撮影の再開はできるが、Windows版のような提出回数ワークフローはない |
| 画面UI | 手順、状態、操作を統合した WPF UI | `osascript` ダイアログ + 任意の Swift UI |

## Bluetooth検知のmac版仕様

- 追加インストールは不要です。
- `bin/bluetooth_state.sh` が `osascript` から macOS 標準の `IOBluetooth` を呼び、`On` / `Off` / `Unknown` を返します。
- 開始前に ON を検出した場合は開始できません。
- 試験中は1〜10秒間隔で確認し、ON の間は上部バーに案内します。
- ON が30秒以上継続すると警告ロックにします。
- 提出前にも Bluetooth OFF を確認します。通常のUSB + PIN解除フローは従来どおりです。
- 状態を取得できない場合は `Unknown` とし、開始前と提出前は手動確認へフォールバックします。

## ロック解除PINの変更で注意する差

### Windows版

Windows版のPINは `ta_unlock.pfx` を開くパスワードです。証明書の指紋はコード内で照合しているため、同じ証明書と秘密鍵を新しいPINで PFX に再エクスポートし、全てのTA用USBを差し替える必要があります。別の証明書を作る場合は、コード内の許可指紋も更新が必要です。

### mac版

mac版のPINは USB 内 `ta_unlock.key` の `pin_hash` で照合します。`CaptureSystem/.ta_unlock_policy` にPIN自体は保存していません。

`create_usb_unlock_materials.sh` を新しいPINで再実行すると、PINだけでなくランダム鍵も再生成します。その場合は、新しい `.ta_unlock_policy` を含む `CaptureSystem` の再配布と、新しい `ta_unlock.key` を入れたTA用USBの両方をセットで更新します。PINはコマンド引数に書かず、スクリプト実行後の非表示プロンプトから入力するのが推奨です。

## 現在の主な残差

mac版で優先度が高い残差は次の通りです。

1. 生成AIアプリ・ブラウザタブの検知
2. マルチモニタ全体の撮影
3. 解答ファイル名・署名・形式の検査
4. 提出USBへの自動コピー・照合・取り外し
5. Windows版と同等の退出・再提出ワークフロー
