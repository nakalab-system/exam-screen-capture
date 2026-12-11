#!/bin/sh

# =================================================================
# 試験中ネットワーク監視スクリプト (macOS版)
# =================================================================

SAVE_DIR_FILE="/tmp/CaptureSystem_save_dir.txt"
MONITOR_PID_FILE="/tmp/CaptureSystem_network_monitor.pid"
LOCK_SCREEN_PID_FILE="/tmp/CaptureSystem_lock_screen.pid"
ROOT_DIR="$(cd "$(dirname "$0")"/.. && pwd)"
LOCK_SCREEN_SCRIPT="$ROOT_DIR/bin/lock_screen.sh"
STATUS_FILE="/tmp/CaptureSystem_status.json"
BLUETOOTH_STATE_SCRIPT="$ROOT_DIR/bin/bluetooth_state.sh"

test_internet_connectivity() {
    ok_ping=0
    ok_dns=0
    ok_http=0

    if ping -c 1 -W 1000 8.8.8.8 >/dev/null 2>&1; then
        ok_ping=1
    fi

    if dscacheutil -q host -a name www.google.com >/dev/null 2>&1; then
        ok_dns=1
    fi

    if curl -s -o /dev/null --max-time 3 http://clients3.google.com/generate_204; then
        ok_http=1
    fi

    score=$((ok_ping + ok_dns + ok_http))
    [ "$score" -ge 2 ]
}

get_bluetooth_state() {
    if [ ! -f "$BLUETOOTH_STATE_SCRIPT" ]; then
        printf 'Unknown\n'
        return
    fi

    sh "$BLUETOOTH_STATE_SCRIPT"
}

if [ ! -f "$SAVE_DIR_FILE" ]; then
    exit 1
fi

SAVE_DIR=$(cat "$SAVE_DIR_FILE")
if [ ! -d "$SAVE_DIR" ]; then
    exit 1
fi

LOG_FILE="$SAVE_DIR/network_warning.log"
LOCK_FLAG="$SAVE_DIR/LOCK_ACTIVE.flag"
BLUETOOTH_WARNING_FLAG="$SAVE_DIR/BLUETOOTH_WARNING.flag"
trap 'rm -f "$MONITOR_PID_FILE" "$BLUETOOTH_WARNING_FLAG"' EXIT
echo $$ > "$MONITOR_PID_FILE"

was_connected=0
bluetooth_on_since=0
bluetooth_unknown_logged=0
lock_created_by_monitor=0
bluetooth_relock_suppressed=0

set_status() {
    mode="$1"
    message="$2"
    if [ -f "$STATUS_FILE" ]; then
        CURRENT_COUNT=$(awk -F'"capture_count":' '{print $2}' "$STATUS_FILE" | awk -F',' 'NR==1 {gsub(/[^0-9]/, "", $1); print $1}')
        CURRENT_ID=$(awk -F'"student_id":"' '{print $2}' "$STATUS_FILE" | awk -F'"' 'NR==1 {print $1}')
        printf '{"student_id":"%s","capture_count":%s,"current_time":"%s","mode":"%s","message":"%s"}\n' \
          "$CURRENT_ID" \
          "${CURRENT_COUNT:-0}" \
          "$(date +%H:%M)" \
          "$mode" \
          "$message" > "$STATUS_FILE"
    fi
}

activate_lock() {
    reason="$1"
    if [ -f "$LOCK_FLAG" ]; then
        return
    fi

    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$reason" >> "$LOG_FILE"
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$reason" > "$LOCK_FLAG"
    lock_created_by_monitor=1
    set_status warning "TA を呼んでください"

    if [ -f "$LOCK_SCREEN_PID_FILE" ]; then
        LOCK_PID=$(cat "$LOCK_SCREEN_PID_FILE")
    else
        LOCK_PID=""
    fi
    if [ -z "$LOCK_PID" ] || ! ps -p "$LOCK_PID" > /dev/null 2>&1; then
        nohup sh "$LOCK_SCREEN_SCRIPT" > /dev/null 2>&1 &
    fi
}

while true; do
    if [ ! -d "$SAVE_DIR" ]; then
        break
    fi

    if test_internet_connectivity; then
        if [ "$was_connected" -eq 0 ]; then
            activate_lock "インターネット接続を検知／ロック有効化"
            was_connected=1
        fi
    else
        was_connected=0
    fi

    BLUETOOTH_STATE=$(get_bluetooth_state)

    # USB + PIN での通常解除と同様に、TA が LOCK_ACTIVE.flag を手動削除した場合も解除を優先する。
    # Bluetooth ON が続いていても即時再ロックせず、一度 OFF になった後の再検出から通常監視に戻す。
    if [ "$lock_created_by_monitor" -eq 1 ] && [ ! -f "$LOCK_FLAG" ]; then
        lock_created_by_monitor=0
        if [ "$BLUETOOTH_STATE" = "On" ]; then
            bluetooth_relock_suppressed=1
        fi
        printf '[%s] LOCK_ACTIVE.flag の削除によるロック解除を確認\n' "$(date '+%Y-%m-%d %H:%M:%S')" >> "$LOG_FILE"
    fi

    if [ "$BLUETOOTH_STATE" = "On" ]; then
        bluetooth_unknown_logged=0
        if [ "$bluetooth_on_since" -eq 0 ]; then
            bluetooth_on_since=$(date +%s)
            printf '[%s] Bluetooth ON を検知（30秒間の解除待ち）\n' "$(date '+%Y-%m-%d %H:%M:%S')" >> "$LOG_FILE"
        fi
        printf '[%s] Bluetooth をオフにしてください\n' "$(date '+%Y-%m-%d %H:%M:%S')" > "$BLUETOOTH_WARNING_FLAG"
        set_status warning "Bluetooth をオフにしてください"

        NOW_EPOCH=$(date +%s)
        if [ $((NOW_EPOCH - bluetooth_on_since)) -ge 30 ] && [ "$bluetooth_relock_suppressed" -eq 0 ]; then
            activate_lock "Bluetooth ON が30秒以上継続／ロック有効化"
        fi
    elif [ "$BLUETOOTH_STATE" = "Off" ]; then
        if [ "$bluetooth_on_since" -ne 0 ]; then
            printf '[%s] Bluetooth OFF を確認\n' "$(date '+%Y-%m-%d %H:%M:%S')" >> "$LOG_FILE"
        fi
        bluetooth_on_since=0
        bluetooth_unknown_logged=0
        bluetooth_relock_suppressed=0
        rm -f "$BLUETOOTH_WARNING_FLAG"
        if [ ! -f "$LOCK_FLAG" ]; then
            set_status normal ""
        fi
    else
        bluetooth_on_since=0
        rm -f "$BLUETOOTH_WARNING_FLAG"
        if [ "$bluetooth_unknown_logged" -eq 0 ]; then
            printf '[%s] Bluetooth の状態を自動確認できません\n' "$(date '+%Y-%m-%d %H:%M:%S')" >> "$LOG_FILE"
            bluetooth_unknown_logged=1
        fi
        if [ ! -f "$LOCK_FLAG" ]; then
            set_status normal ""
        fi
    fi

    SLEEP_TIME=$(jot -r 1 1 10)
    sleep "$SLEEP_TIME"
done
