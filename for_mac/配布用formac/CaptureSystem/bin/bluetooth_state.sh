#!/bin/sh

# Apple 公式の IOBluetooth API からコントローラの電源状態を読む。
# 状態の参照のみで、Bluetooth の ON/OFF 操作は行わない。
STATE=$(/usr/bin/osascript -l JavaScript -e '
ObjC.import("IOBluetooth");
var controller = $.IOBluetoothHostController.defaultController;
controller ? ObjC.unwrap(controller.powerState) : -1;
' 2>/dev/null)

case "$STATE" in
    1) printf 'On\n' ;;
    0) printf 'Off\n' ;;
    *) printf 'Unknown\n' ;;
esac
