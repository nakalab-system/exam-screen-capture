#!/bin/sh

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TARGET_DIR="$SCRIPT_DIR/配布用formac/CaptureSystem"
POLICY_FILE="$TARGET_DIR/.ta_unlock_policy"

usage() {
    cat <<'EOF'
使い方:
  sh for_mac/create_usb_unlock_materials.sh <USBマウント先> <challenge_id>

  TA PIN は実行後に非表示で2回入力します。
  自動化が必要な場合のみ、後方互換の3番目の引数で TA PIN を渡せます。

例:
  sh for_mac/create_usb_unlock_materials.sh /Volumes/TA_USB 2026-final-01

このスクリプトは次を生成します:
  - CaptureSystem/.ta_unlock_policy
  - <USBマウント先>/ta_unlock.key
EOF
}

if [ "$#" -ne 2 ] && [ "$#" -ne 3 ]; then
    usage
    exit 1
fi

USB_MOUNT="$1"
CHALLENGE_ID="$2"
KEY_FILE="$USB_MOUNT/ta_unlock.key"

if [ "$#" -eq 3 ]; then
    TA_PIN="$3"
else
    if [ ! -r /dev/tty ] || [ ! -w /dev/tty ]; then
        echo "TA PIN を安全に入力できる端末がありません。" >&2
        exit 1
    fi

    restore_tty() {
        stty echo < /dev/tty 2>/dev/null || true
    }
    trap restore_tty EXIT HUP INT TERM

    printf 'TA PIN: ' > /dev/tty
    stty -echo < /dev/tty
    IFS= read -r TA_PIN < /dev/tty
    printf '\nTA PIN（確認）: ' > /dev/tty
    IFS= read -r TA_PIN_CONFIRM < /dev/tty
    restore_tty
    trap - EXIT HUP INT TERM
    printf '\n' > /dev/tty

    if [ "$TA_PIN" != "$TA_PIN_CONFIRM" ]; then
        echo "TA PIN が一致しません。" >&2
        exit 1
    fi
fi

if [ -z "$TA_PIN" ]; then
    echo "TA PIN は空にできません。" >&2
    exit 1
fi

if [ ! -d "$USB_MOUNT" ]; then
    echo "USBマウント先が見つかりません: $USB_MOUNT" >&2
    exit 1
fi

if [ ! -d "$TARGET_DIR" ]; then
    echo "CaptureSystem が見つかりません: $TARGET_DIR" >&2
    exit 1
fi

UNLOCK_KEY="$(dd if=/dev/urandom bs=20 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')"

if [ -z "$UNLOCK_KEY" ]; then
    echo "unlock_key の生成に失敗しました。" >&2
    exit 1
fi

KEY_HASH="$(printf '%s' "$UNLOCK_KEY" | shasum -a 256 | awk '{print $1}')"
PIN_HASH="$(printf '%s' "$TA_PIN" | shasum -a 256 | awk '{print $1}')"

cat > "$POLICY_FILE" <<EOF
challenge_id=$CHALLENGE_ID
required_key_filename=ta_unlock.key
key_hash=$KEY_HASH
EOF

cat > "$KEY_FILE" <<EOF
challenge_id=$CHALLENGE_ID
unlock_key=$UNLOCK_KEY
pin_hash=$PIN_HASH
EOF

echo "生成完了:"
echo "  ポリシー: $POLICY_FILE"
echo "  USB鍵:    $KEY_FILE"
echo
echo "次の手順:"
echo "  1. CaptureSystem を配布用に ZIP 化する"
echo "  2. USB は TA 管理下で保管する"
echo "  3. TA PIN は別経路で共有する"
