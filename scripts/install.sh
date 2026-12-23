#!/bin/bash
set -e

# Navigate to project root (parent of scripts directory)
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/android_ports.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/resolve_adb.sh"
cd "$ROOT_DIR"

ADB_BIN="$(sidescreen_resolve_adb 2>/dev/null || true)"
if [ -z "$ADB_BIN" ]; then
    echo "❌ ADB not found"
    exit 1
fi

echo "🚀 Installing SideTab..."
echo ""

# Prefer an explicitly configured JDK, then Android Studio or the macOS Java locator.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/android_env.sh"
if ! sidescreen_configure_java; then
    echo "❌ Compatible JDK 17–21 not found. Set JAVA_HOME or install Android Studio." >&2
    exit 1
fi
sidescreen_configure_android_sdk

# Check ADB connection first
echo "📱 Checking ADB connection..."
"$ADB_BIN" start-server >/dev/null
ADB_SERIAL="$(sidescreen_resolve_usb_serial "$ADB_BIN")"
if [ -z "$ADB_SERIAL" ]; then
    echo "❌ No Android device found via ADB"
    echo "   Please connect your device via USB and enable USB debugging"
    exit 1
fi
echo "  ✓ Android device connected"
echo ""

# Build macOS app
echo "📦 Building macOS app..."
"$SCRIPT_DIR/build_mac.sh"
echo "  ✓ universal macOS app built and signed"
echo ""

# Build Android app
echo "📦 Building Android app..."
cd AndroidClient
./gradlew --no-daemon assembleDebug
cd "$ROOT_DIR"
echo "  ✓ Android app built"
echo ""

# Install Android app
echo "📱 Installing Android app..."
ADB="$ADB_BIN" SIDESCREEN_ADB_SERIAL="$ADB_SERIAL" "$SCRIPT_DIR/backup_android_apks.sh"
"$ADB_BIN" -s "$ADB_SERIAL" install -r AndroidClient/app/build/outputs/apk/debug/app-debug.apk
echo "  ✓ Android app installed"
echo ""

# Setup ADB reverse (with retry)
echo "🔧 Setting up USB port forwarding..."
"$ADB_BIN" -s "$ADB_SERIAL" reverse --remove tcp:"$ANDROID_USB_VIDEO_PORT" 2>/dev/null || true
"$ADB_BIN" -s "$ADB_SERIAL" reverse --remove tcp:"$ANDROID_USB_CONTROL_PORT" 2>/dev/null || true
sleep 0.5
"$ADB_BIN" -s "$ADB_SERIAL" reverse tcp:"$ANDROID_USB_VIDEO_PORT" tcp:"$ANDROID_USB_VIDEO_PORT"
"$ADB_BIN" -s "$ADB_SERIAL" reverse tcp:"$ANDROID_USB_CONTROL_PORT" tcp:"$ANDROID_USB_CONTROL_PORT"

# Verify ADB reverse is active
echo "🔍 Verifying port forwarding..."
if "$ADB_BIN" -s "$ADB_SERIAL" reverse --list | grep -q "tcp:$ANDROID_USB_VIDEO_PORT" && \
   "$ADB_BIN" -s "$ADB_SERIAL" reverse --list | grep -q "tcp:$ANDROID_USB_CONTROL_PORT"; then
    echo "  ✓ Ports $ANDROID_USB_VIDEO_PORT and $ANDROID_USB_CONTROL_PORT forwarded successfully"
else
    echo "  ⚠️  Port forwarding setup but verification failed"
    echo "  Run './scripts/setup-usb.sh' if connection issues occur"
fi
echo ""

echo "✅ Installation complete!"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "To start streaming:"
echo "  1. Start Mac app: open SideScreen.app"
echo "     (or run: ./scripts/run.sh)"
echo "  2. Open 'SideTab' app on Android"
echo "  3. Tap Connect"
echo ""
echo "💡 Troubleshooting:"
echo "  • Connection fails: ./scripts/setup-usb.sh"
echo "  • Check server: lsof -i :$ANDROID_USB_VIDEO_PORT"
echo "  • Check forwarding: adb -s <USB_SERIAL> reverse --list (ports $ANDROID_USB_VIDEO_PORT/$ANDROID_USB_CONTROL_PORT)"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
