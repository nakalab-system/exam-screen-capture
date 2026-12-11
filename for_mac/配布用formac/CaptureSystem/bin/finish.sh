#!/bin/sh

# =================================================================
# 提出と停止スクリプト (macOS版)
# =================================================================

ROOT_DIR="$(cd "$(dirname "$0")"/.. && pwd)"
FREE_DIR="/tmp/CaptureSystemLogs"
PID_FILE="/tmp/CaptureSystem_capture.pid"
MONITOR_PID_FILE="/tmp/CaptureSystem_network_monitor.pid"
LOCK_SCREEN_PID_FILE="/tmp/CaptureSystem_lock_screen.pid"
STATUS_BAR_PID_FILE="/tmp/CaptureSystem_status_bar.pid"
SAVE_DIR_FILE="/tmp/CaptureSystem_save_dir.txt"
ANSWER_DIR_FILE="/tmp/CaptureSystem_answer_dir.txt"
STATUS_FILE="/tmp/CaptureSystem_status.json"
BLUETOOTH_STATE_SCRIPT="$ROOT_DIR/bin/bluetooth_state.sh"
DESKTOP_DIR="$HOME/Desktop"
DOWNLOADS_DIR="$HOME/Downloads"
TEMP_WORK_DIR=""
STAGE_PATH=""
ZIP_PATH=""
FINAL_PUBLISHED=0
SAVE_DIR_VALIDATED=0

get_bluetooth_state() {
    if [ ! -f "$BLUETOOTH_STATE_SCRIPT" ]; then
        printf 'Unknown\n'
        return
    fi

    sh "$BLUETOOTH_STATE_SCRIPT"
}

cleanup_submission_files() {
    if [ -n "$STAGE_PATH" ]; then
        rm -f "$STAGE_PATH"
    fi

    if [ -n "$TEMP_WORK_DIR" ] && [ -d "$TEMP_WORK_DIR" ]; then
        rm -rf "$TEMP_WORK_DIR"
    fi
}

restore_evidence_flags() {
    if [ "$SAVE_DIR_VALIDATED" -eq 1 ] && [ -d "$SAVE_DIR" ]; then
        chflags -R uchg "$SAVE_DIR" 2>/dev/null
    fi
}

fail_submission() {
    FAILURE_REASON="$1"

    if [ "$FINAL_PUBLISHED" -eq 1 ] && [ -n "$ZIP_PATH" ]; then
        rm -f "$ZIP_PATH"
        FINAL_PUBLISHED=0
    fi

    cleanup_submission_files
    restore_evidence_flags
    printf '提出処理に失敗しました: %s\n' "$FAILURE_REASON" >&2
    osascript -e 'display dialog "【提出失敗】\nZIP の作成または検証に失敗しました。\n\n新しく作成した不完全なファイルは取り除き、元の証拠データと既存の提出ZIPは保持しています。\n状況を確認してから再度 finish.sh を実行してください。" buttons {"OK"} default button "OK" with icon stop' >/dev/null 2>&1
    exit 1
}

trap cleanup_submission_files 0

SAVE_DIR=""
if [ -f "$SAVE_DIR_FILE" ]; then
    SAVE_DIR=$(cat "$SAVE_DIR_FILE")
fi

if [ -z "$SAVE_DIR" ]; then
    osascript -e 'display dialog "【エラー】\n証拠データの保存場所が記録されていません。試験が正しく開始されていたか確認してください。" buttons {"OK"} default button "OK" with icon stop' >/dev/null 2>&1
    exit 1
fi

ID_FILE="$SAVE_DIR/student_id.txt"

if [ ! -f "$ID_FILE" ]; then
    osascript -e 'display dialog "【エラー】\n学籍番号データが見つかりません。試験が正しく開始されていなかった可能性があります。" buttons {"OK"} default button "OK" with icon stop' >/dev/null 2>&1
    exit 1
fi

STUDENT_ID=$(tr -d '\r\n' < "$ID_FILE")
case "$STUDENT_ID" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) fail_submission "学籍番号が半角数字8桁ではありません" ;;
esac

if [ ! -d "$SAVE_DIR" ]; then
    fail_submission "証拠データの保存フォルダが見つかりません"
fi

SAVE_PARENT=$(cd "$(dirname "$SAVE_DIR")" 2>/dev/null && pwd)
SAVE_NAME=$(basename "$SAVE_DIR")
case "$SAVE_NAME" in
    "${STUDENT_ID}_"[0-9][0-9][0-9][0-9]_[0-9][0-9]_[0-9][0-9]) ;;
    *) fail_submission "証拠データの保存フォルダ名が正しくありません" ;;
esac

if [ "$SAVE_PARENT" != "$ROOT_DIR" ]; then
    fail_submission "証拠データの保存場所がCaptureSystem外です"
fi

SAVE_DIR_VALIDATED=1
LOCK_FLAG="$SAVE_DIR/LOCK_ACTIVE.flag"

if [ -f "$LOCK_FLAG" ]; then
    osascript -e 'display dialog "【提出不可】\n試験中の禁止状態を検出した警告状態です。\nTAによる解除が完了するまで提出処理は実行できません。" buttons {"OK"} default button "OK" with icon stop' >/dev/null 2>&1
    exit 1
fi

BLUETOOTH_STATE=$(get_bluetooth_state)
if [ "$BLUETOOTH_STATE" = "On" ]; then
    osascript -e 'display dialog "【提出不可】\nBluetooth がオンです。\nBluetooth をオフにしてから、もう一度 finish.sh を実行してください。" buttons {"OK"} default button "OK" with icon stop' >/dev/null 2>&1
    exit 1
elif [ "$BLUETOOTH_STATE" = "Unknown" ]; then
    osascript -e 'display dialog "【Bluetooth の確認】\nBluetooth の状態を自動取得できませんでした。\n\nシステム設定で Bluetooth がオフであることを確認してください。" buttons {"中止", "オフを確認した"} default button "オフを確認した" cancel button "中止" with icon caution' >/dev/null 2>&1
    if [ $? -ne 0 ]; then
        exit 1
    fi
fi

# 1. キャプチャプロセスの停止
if [ -f "$PID_FILE" ]; then
    PID=$(cat "$PID_FILE")
    
    if [ -n "$PID" ] && ps -p "$PID" > /dev/null; then
        kill -TERM "$PID" 2>/dev/null
    fi
    sleep 2
fi

if [ -f "$MONITOR_PID_FILE" ]; then
    MONITOR_PID=$(cat "$MONITOR_PID_FILE")

    if [ -n "$MONITOR_PID" ] && ps -p "$MONITOR_PID" > /dev/null; then
        kill -TERM "$MONITOR_PID" 2>/dev/null
    fi
fi

if [ -f "$LOCK_SCREEN_PID_FILE" ]; then
    LOCK_SCREEN_PID=$(cat "$LOCK_SCREEN_PID_FILE")

    if [ -n "$LOCK_SCREEN_PID" ] && ps -p "$LOCK_SCREEN_PID" > /dev/null; then
        kill -TERM "$LOCK_SCREEN_PID" 2>/dev/null
    fi
fi

if [ -f "$STATUS_BAR_PID_FILE" ]; then
    STATUS_BAR_PID=$(cat "$STATUS_BAR_PID_FILE")

    if [ -n "$STATUS_BAR_PID" ] && ps -p "$STATUS_BAR_PID" > /dev/null; then
        kill -TERM "$STATUS_BAR_PID" 2>/dev/null
    fi
fi

# 停止処理中にネットワーク警告が発生していないか再確認する
if [ -f "$LOCK_FLAG" ]; then
    osascript -e 'display dialog "【提出不可】\n停止処理中に試験中の禁止状態を検出しました。\nTAによる解除が完了するまで提出処理は実行できません。" buttons {"OK"} default button "OK" with icon stop' >/dev/null 2>&1
    exit 1
fi

# 2. フォルダの中身の再帰的ロック解除
if [ -d "$SAVE_DIR" ]; then
    chflags -R nouchg "$SAVE_DIR"
fi

# 3. ZIPアーカイブの作成とトランザクション検証

if ! find "$SAVE_DIR" -type f \( -name '*.jpg' -o -name '*.jpeg' \) -print -quit | grep -q .; then
    fail_submission "キャプチャ画像が1枚も見つかりません"
fi

ZIP_NAME="${STUDENT_ID}_$(date +%Y_%m_%d_%H%M%S).zip"
ANSWER_DIR=""
if [ -f "$ANSWER_DIR_FILE" ]; then
    ANSWER_DIR=$(cat "$ANSWER_DIR_FILE")
fi

if [ -z "$ANSWER_DIR" ] || [ ! -d "$ANSWER_DIR" ]; then
    TODAY_STR=$(date +%Y_%m_%d)
    ANSWER_DIR_DESKTOP="$DESKTOP_DIR/${STUDENT_ID}_${TODAY_STR}"
    ANSWER_DIR_DOWNLOADS="$DOWNLOADS_DIR/${STUDENT_ID}_${TODAY_STR}"

    if [ -d "$ANSWER_DIR_DESKTOP" ] || mkdir -p "$ANSWER_DIR_DESKTOP" 2>/dev/null; then
        ANSWER_DIR="$ANSWER_DIR_DESKTOP"
    elif [ -d "$ANSWER_DIR_DOWNLOADS" ] || mkdir -p "$ANSWER_DIR_DOWNLOADS" 2>/dev/null; then
        ANSWER_DIR="$ANSWER_DIR_DOWNLOADS"
    else
        ANSWER_DIR="$ROOT_DIR"
    fi
fi

ZIP_PATH="$ANSWER_DIR/$ZIP_NAME"

# 既存の提出物は変更せず、同名時だけ新しい名前へ退避する
if [ -e "$ZIP_PATH" ]; then
    base="${ZIP_PATH%.*}"
    ext="${ZIP_PATH##*.}"
    n=2
    candidate="${base}_${n}.${ext}"
    while [ -e "$candidate" ]; do
        n=$((n + 1))
        candidate="${base}_${n}.${ext}"
    done
    ZIP_PATH="$candidate"
    ZIP_NAME="$(basename "$ZIP_PATH")"
fi

TEMP_WORK_DIR=$(mktemp -d /tmp/CaptureSystem_submit.XXXXXX) ||
    fail_submission "一時作業フォルダを作成できません"
TEMP_ZIP="$TEMP_WORK_DIR/$ZIP_NAME"

# 元データを一時領域へ圧縮し、提出先にはまだ公開しない
if ! (cd "$SAVE_DIR" && zip -qr "$TEMP_ZIP" .); then
    fail_submission "一時ZIPを作成できません"
fi

if [ ! -s "$TEMP_ZIP" ]; then
    fail_submission "作成した一時ZIPが空です"
fi

if ! unzip -tq "$TEMP_ZIP" >/dev/null 2>&1; then
    fail_submission "一時ZIPが破損しています"
fi

if ! unzip -Z1 "$TEMP_ZIP" 2>/dev/null | grep -Eiq '\.(jpg|jpeg)$'; then
    fail_submission "一時ZIP内にキャプチャ画像がありません"
fi

# 提出先では仮ファイルとしてコピーし、サイズとSHA-256を照合する
STAGE_PATH=$(mktemp "$ANSWER_DIR/.CaptureSystem_submit.XXXXXX") ||
    fail_submission "提出先に仮ファイルを作成できません"

if ! cp "$TEMP_ZIP" "$STAGE_PATH"; then
    fail_submission "提出先へZIPをコピーできません"
fi

SOURCE_SIZE=$(wc -c < "$TEMP_ZIP" | tr -d '[:space:]')
STAGE_SIZE=$(wc -c < "$STAGE_PATH" | tr -d '[:space:]')
if [ "$SOURCE_SIZE" != "$STAGE_SIZE" ]; then
    fail_submission "ZIPのコピー前後でファイルサイズが一致しません"
fi

SOURCE_HASH=$(shasum -a 256 "$TEMP_ZIP" | awk '{print $1}')
STAGE_HASH=$(shasum -a 256 "$STAGE_PATH" | awk '{print $1}')
if [ -z "$SOURCE_HASH" ] || [ "$SOURCE_HASH" != "$STAGE_HASH" ]; then
    fail_submission "ZIPのコピー前後でSHA-256が一致しません"
fi

if ! unzip -tq "$STAGE_PATH" >/dev/null 2>&1; then
    fail_submission "コピー後のZIPが破損しています"
fi

# 同一ボリューム内で正式名へ切り替え、公開後も再検証する。
# -n と移動元の残存確認により、並行処理で同名ファイルが現れても上書きしない。
if ! mv -n "$STAGE_PATH" "$ZIP_PATH" || [ -e "$STAGE_PATH" ]; then
    fail_submission "ZIPを正式なファイル名で配置できません"
fi
STAGE_PATH=""
FINAL_PUBLISHED=1

FINAL_HASH=$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')
if [ "$FINAL_HASH" != "$SOURCE_HASH" ] ||
   ! unzip -tq "$ZIP_PATH" >/dev/null 2>&1; then
    fail_submission "正式配置後のZIP検証に失敗しました"
fi

# ZIPの正常配置を確認できた場合だけ作業状態と元データを削除する
cleanup_submission_files
trap - 0

rm -f "$PID_FILE"
rm -f "$MONITOR_PID_FILE"
rm -f "$LOCK_SCREEN_PID_FILE"
rm -f "$STATUS_BAR_PID_FILE"
rm -f "$SAVE_DIR_FILE"
rm -f "$ANSWER_DIR_FILE"
rm -f "$STATUS_FILE"
rm -f "$SAVE_DIR/BLUETOOTH_WARNING.flag"

rm -rf "$SAVE_DIR"

if [ -d "$SAVE_DIR" ]; then
    osascript -e 'display dialog "【注意】\n提出ZIPは正常に作成されましたが、元の証拠データを完全には削除できませんでした。\nTAに確認してください。" buttons {"OK"} default button "OK" with icon caution' >/dev/null 2>&1
fi

MSG="【圧縮完了】\n\n証拠データを作成・検証しました：\n$ZIP_NAME\n\n保存先:\n$ANSWER_DIR\n\nこのファイルを指定の方法（USBメモリ等）で提出してください。"
osascript -e "display dialog \"$MSG\" buttons {\"OK\"} default button \"OK\" with icon note" >/dev/null 2>&1
