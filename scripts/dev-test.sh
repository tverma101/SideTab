#!/bin/bash
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/android_ports.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/resolve_adb.sh"
ADB_BIN="$(sidescreen_resolve_adb 2>/dev/null || true)"
ADB_SERIAL=""
VERSION=$(cat "$ROOT_DIR/VERSION" | tr -d '[:space:]')
APP_DIR="$ROOT_DIR/SideScreen.app"

echo "======================================="
echo "  SideTab - Dev Test (v$VERSION)"
echo "======================================="
echo ""

"$SCRIPT_DIR/check_macos_menu_bar_packaging.sh"

# 1. Build macOS
echo "[1/5] Building macOS..."
cd "$ROOT_DIR/MacHost"
swift build -c release 2>&1 | tail -3
echo "  OK"

# 2. Create .app bundle (keeps permissions across rebuilds)
echo "[2/5] Creating .app bundle..."
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"
cp .build/release/SideScreen "$APP_DIR/Contents/MacOS/"

if [ -f "Resources/AppIcon.icns" ]; then
    cp Resources/AppIcon.icns "$APP_DIR/Contents/Resources/"
fi

cp "$ROOT_DIR/MacHost/Info.plist" "$APP_DIR/Contents/Info.plist"
"$SCRIPT_DIR/check_macos_menu_bar_packaging.sh" --app "$APP_DIR"

"$SCRIPT_DIR/sign_mac_app.sh" "$APP_DIR" >/dev/null
echo "  OK"

# 3. Build Android
echo "[3/5] Building Android..."
cd "$ROOT_DIR/AndroidClient"
if [ -z "${JAVA_HOME:-}" ] && [ -d "/Applications/Android Studio.app/Contents/jbr/Contents/Home" ]; then
    export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
fi
if [ -z "${JAVA_HOME:-}" ] || [ ! -x "$JAVA_HOME/bin/java" ]; then
    if [ -x "/usr/libexec/java_home" ]; then
        detected_java_home=$(/usr/libexec/java_home 2>/dev/null || true)
        if [ -x "$detected_java_home/bin/java" ]; then
            export JAVA_HOME="$detected_java_home"
        fi
    fi
fi
if [ -z "${ANDROID_HOME:-}" ] && [ -z "${ANDROID_SDK_ROOT:-}" ] && [ -d "$HOME/Library/Android/sdk" ]; then
    export ANDROID_SDK_ROOT="$HOME/Library/Android/sdk"
fi
./gradlew assembleDebug -q
APK="$ROOT_DIR/AndroidClient/app/build/outputs/apk/debug/app-debug.apk"
echo "  OK"

# 4. Install APK on device
echo "[4/5] Installing APK..."
if [ -n "$ADB_BIN" ]; then
    ADB_SERIAL="$(sidescreen_resolve_usb_serial "$ADB_BIN")"
fi
if [ -n "${ADB_SERIAL:-}" ]; then
    ADB="$ADB_BIN" SIDESCREEN_ADB_SERIAL="$ADB_SERIAL" "$SCRIPT_DIR/backup_android_apks.sh" >/dev/null
    "$ADB_BIN" -s "$ADB_SERIAL" install -r "$APK" 2>&1 | tail -1
else
    echo "  No device connected, skipping install"
fi

# 5. Run macOS app
echo "[5/5] Starting macOS app..."
pkill -x SideScreen 2>/dev/null || true
sleep 0.5

if [ -n "${ADB_SERIAL:-}" ]; then
    "$ADB_BIN" -s "$ADB_SERIAL" reverse tcp:"$ANDROID_USB_VIDEO_PORT" tcp:"$ANDROID_USB_VIDEO_PORT" 2>/dev/null || true
    "$ADB_BIN" -s "$ADB_SERIAL" reverse tcp:"$ANDROID_USB_CONTROL_PORT" tcp:"$ANDROID_USB_CONTROL_PORT" 2>/dev/null || true
fi
open "$APP_DIR"

echo ""
echo "======================================="
echo "  Ready to test!"
echo "  App: $APP_DIR"
echo "  Open SideTab on your tablet"
echo "======================================="
echo ""
read -p "Test result? [y=OK / n=failed]: " RESULT

pkill -x SideScreen 2>/dev/null || true

if [ "$RESULT" = "y" ]; then
    echo ""
    echo "Test passed. Ready to push."
else
    echo ""
    echo "Test failed. Fix and re-run."
    exit 1
fi
