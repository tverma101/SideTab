#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

echo "🔨 Building Android Client..."
cd "$ROOT_DIR/AndroidClient"

# AGP requires JDK 17+, while this Gradle wrapper supports running on 17–21.
# A newer system Java must not silently become the build runtime.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/android_env.sh"
if ! sidescreen_configure_java; then
    if [ -n "${JAVA_HOME:-}" ]; then
        echo "❌ JAVA_HOME must point to a JDK 17–21 supported by this Gradle wrapper." >&2
    else
        echo "❌ Compatible JDK not found. Set JAVA_HOME to JDK 17 or 21." >&2
    fi
    exit 1
fi
sidescreen_configure_android_sdk

./gradlew --no-daemon assembleDebug

echo ""
echo "✅ Build successful!"
echo ""
echo "📦 APK: $ROOT_DIR/AndroidClient/app/build/outputs/apk/debug/app-debug.apk"
echo ""
echo "To install on device:"
echo "  ./scripts/install_android.sh  # snapshots old APKs before install"
echo "  (the installer archives the previous device APK first)"
