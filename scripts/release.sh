#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

VERSION=$(cat "$ROOT_DIR/VERSION" | tr -d '[:space:]')

echo "======================================="
echo "  SideTab - Release v$VERSION"
echo "======================================="
echo ""

# 1. Lint
echo "[1/3] Linting..."
cd "$ROOT_DIR/MacHost"
if command -v swiftlint &>/dev/null; then
    swiftlint lint --config .swiftlint.yml --strict --quiet
    echo "  Swift lint OK"
fi

cd "$ROOT_DIR/AndroidClient"
if command -v ktlint &>/dev/null; then
    ktlint "app/src/main/java/**/*.kt" --relative
    echo "  Kotlin lint OK"
fi

# 2. Build and verify local release artifacts
echo "[2/3] Building release artifacts..."
cd "$ROOT_DIR/AndroidClient"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/android_env.sh"
if ! sidescreen_configure_java; then
    echo "❌ Compatible JDK 17–21 not found. Set JAVA_HOME or install Android Studio." >&2
    exit 1
fi
sidescreen_configure_android_sdk
./gradlew --no-daemon assembleRelease
APK="$ROOT_DIR/AndroidClient/app/build/outputs/apk/release/app-release.apk"
if [ ! -f "$APK" ]; then
    echo "❌ Release APK was not produced"
    exit 1
fi
shasum -a 256 "$APK"

# 3. Release handoff (publishing is intentionally manual)
echo "[3/3] Release handoff"
echo "  Build and checksum complete. Create/publish the tag and release only after review."

echo ""
echo "======================================="
echo "  APK: $ROOT_DIR/AndroidClient/app/build/outputs/apk/release/app-release.apk"
echo "  Done! Verify and publish the APK manually; no hosted workflow is configured."
echo "======================================="
