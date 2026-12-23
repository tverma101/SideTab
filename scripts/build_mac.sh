#!/usr/bin/env bash
set -euo pipefail

# Get absolute path to root directory
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Flags: default (no flags) builds the universal arm64+x86_64 binary, DMG
# and dist/current symlink. --native is the fast local-dev path: it builds
# only the host architecture into SideScreen.app and skips lipo + DMG.
NATIVE_BUILD=false
for arg in "$@"; do
  case "$arg" in
    --native)
      NATIVE_BUILD=true
      ;;
    --help|-h)
      echo "Usage: $0 [--native]"
      echo "  (default)  universal arm64+x86_64 build + DMG + dist/current"
      echo "  --native   single host-arch build into SideScreen.app (no lipo, no DMG)"
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      echo "Usage: $0 [--native]" >&2
      exit 2
      ;;
  esac
done

# Read version
VERSION=$(cat "$ROOT_DIR/VERSION" | tr -d '[:space:]')
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Error: VERSION must use major.minor.patch, got '$VERSION'" >&2
  exit 1
fi

PLIST_BUDDY="/usr/libexec/PlistBuddy"
if [ ! -x "$PLIST_BUDDY" ]; then
  echo "Error: macOS PlistBuddy is required to validate MacHost/Info.plist" >&2
  exit 1
fi
PLIST_VERSION=$("$PLIST_BUDDY" -c 'Print :CFBundleShortVersionString' "$ROOT_DIR/MacHost/Info.plist")
PLIST_BUILD_VERSION=$("$PLIST_BUDDY" -c 'Print :CFBundleVersion' "$ROOT_DIR/MacHost/Info.plist")
if [[ "$PLIST_VERSION" != "$VERSION" || "$PLIST_BUILD_VERSION" != "$VERSION" ]]; then
  echo "Error: MacHost/Info.plist version ($PLIST_VERSION/$PLIST_BUILD_VERSION) does not match VERSION ($VERSION). Run scripts/bump-version.sh or update the plist." >&2
  exit 1
fi

"$SCRIPT_DIR/check_macos_menu_bar_packaging.sh"

SOURCE_COMMIT=$(git -C "$ROOT_DIR" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)
SOURCE_BRANCH=$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)
SOURCE_TREE_STATE=dirty
if [ -z "$(git -C "$ROOT_DIR" status --porcelain --untracked-files=all 2>/dev/null)" ]; then
  SOURCE_TREE_STATE=clean
fi
BUILD_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
BUILD_ID="$(date -u +%Y%m%dT%H%M%SZ)-$SOURCE_COMMIT-$$"
echo "Building version $VERSION..."

cd "$ROOT_DIR/MacHost"

# Keep each architecture in its own SwiftPM scratch tree. SwiftPM's current
# `out/Products/Release` layout is shared by sequential `--arch` builds, so a
# single scratch path silently overwrites the first architecture before lipo.
ARM64_SCRATCH=".build/SideScreen-arm64"
X86_64_SCRATCH=".build/SideScreen-x86_64"
mkdir -p .build

if [ "$NATIVE_BUILD" = true ]; then
  # Fast path: single host architecture, no second-arch build and no lipo.
  # Check hw.optional.arm64 so a Rosetta-translated shell on Apple Silicon
  # still produces an arm64 native binary.
  if [ "$(sysctl -in hw.optional.arm64 2>/dev/null || echo 0)" = "1" ]; then
    HOST_ARCH="arm64"
  else
    HOST_ARCH="$(uname -m)"
  fi
  case "$HOST_ARCH" in
    arm64)  NATIVE_SCRATCH="$ARM64_SCRATCH" ;;
    x86_64) NATIVE_SCRATCH="$X86_64_SCRATCH" ;;
    *)
      echo "Error: --native requires an arm64 or x86_64 host, got '$HOST_ARCH'" >&2
      exit 1
      ;;
  esac
  echo "Building macOS Host (native: $HOST_ARCH)..."
  swift build -c release --arch "$HOST_ARCH" --scratch-path "$NATIVE_SCRATCH"
  NATIVE_BIN_DIR=$(swift build -c release --arch "$HOST_ARCH" --scratch-path "$NATIVE_SCRATCH" --show-bin-path)
  mkdir -p ".build/release-native"
  cp "$NATIVE_BIN_DIR/SideScreen" .build/release-native/SideScreen
  PACKAGED_BIN=.build/release-native/SideScreen
else
  # Build fresh (Universal Binary: arm64 + x86_64)
  echo "Building macOS Host (arm64)..."
  swift build -c release --arch arm64 --scratch-path "$ARM64_SCRATCH"

  echo "Building macOS Host (x86_64)..."
  swift build -c release --arch x86_64 --scratch-path "$X86_64_SCRATCH"

  ARM64_BIN_DIR=$(swift build -c release --arch arm64 --scratch-path "$ARM64_SCRATCH" --show-bin-path)
  X86_64_BIN_DIR=$(swift build -c release --arch x86_64 --scratch-path "$X86_64_SCRATCH" --show-bin-path)

  echo "Creating Universal Binary..."
  mkdir -p ".build/release-universal"
  lipo -create \
    "$ARM64_BIN_DIR/SideScreen" \
    "$X86_64_BIN_DIR/SideScreen" \
    -output .build/release-universal/SideScreen
  PACKAGED_BIN=.build/release-universal/SideScreen
fi

# Create .app bundle
APP_NAME="SideScreen"
APP_DIR="$ROOT_DIR/$APP_NAME.app"

echo "Creating app bundle..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

# Copy packaged binary (universal by default, native-arch with --native)
cp "$PACKAGED_BIN" "$APP_DIR/Contents/MacOS/"

# No LaunchAgent plist needed for SMAppService.mainApp

# Copy app icon if exists
if [ -f "$ROOT_DIR/MacHost/Resources/AppIcon.icns" ]; then
    cp "$ROOT_DIR/MacHost/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/"
    echo "  ✓ App icon copied"
fi

# Copy the canonical bundle metadata. Keeping one plist prevents dev and
# release builds from drifting back to a Dock-app/menu-bar-breaking identity.
cp "$ROOT_DIR/MacHost/Info.plist" "$APP_DIR/Contents/Info.plist"
"$SCRIPT_DIR/check_macos_menu_bar_packaging.sh" --app "$APP_DIR"

# Keep a stable designated requirement so TCC approval survives rebuilds.
echo "Code signing (stable local identity)..."
"$SCRIPT_DIR/sign_mac_app.sh" "$APP_DIR"
echo "  ✓ App signed"

echo ""
echo "Build successful!"
echo ""
echo "App: $ROOT_DIR/$APP_NAME.app"
echo "To run: open $APP_NAME.app"

if [ "$NATIVE_BUILD" = true ]; then
  echo ""
  echo "Native build: skipped DMG and dist/current (local dev only)."
  exit 0
fi

# Create DMG with Applications symlink
echo ""
echo "Creating DMG..."
DMG_DIR=$(mktemp -d)
cleanup_dmg_dir() {
  if [ -n "${DMG_DIR:-}" ] && [ -d "$DMG_DIR" ]; then
    rm -rf "$DMG_DIR"
  fi
}
trap cleanup_dmg_dir EXIT
cp -R "$APP_DIR" "$DMG_DIR/"
ln -s /Applications "$DMG_DIR/Applications"
OUTPUT_DIR="$ROOT_DIR/dist/SideScreen-${VERSION}/${BUILD_ID}"
mkdir -p "$OUTPUT_DIR"
DMG_PATH="$OUTPUT_DIR/SideScreen-${VERSION}-mac-universal.dmg"
hdiutil create -volname "SideTab" -srcfolder "$DMG_DIR" -ov -format UDZO "$DMG_PATH"
rm -rf "$DMG_DIR"
DMG_DIR=""

DMG_SHA256=$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')
cat > "$OUTPUT_DIR/BUILD-MANIFEST.txt" << EOF
SideTab macOS build
version=$VERSION
source_commit=$SOURCE_COMMIT
source_branch=$SOURCE_BRANCH
source_tree=$SOURCE_TREE_STATE
build_utc=$BUILD_UTC
architectures=arm64,x86_64
artifact=$(basename "$DMG_PATH")
sha256=$DMG_SHA256
EOF

# Keep one discoverable entrypoint for the latest successful Mac installer;
# the dated build directories remain available for provenance and rollback.
CURRENT_LINK="$ROOT_DIR/dist/current"
if [ -e "$CURRENT_LINK" ] && [ ! -L "$CURRENT_LINK" ]; then
  echo "Refusing to replace non-symlink latest-artifact path: $CURRENT_LINK" >&2
  exit 1
fi
if [ -L "$CURRENT_LINK" ]; then
  rm "$CURRENT_LINK"
fi
ln -s "SideScreen-$VERSION/$BUILD_ID" "$CURRENT_LINK"

echo "DMG: $DMG_PATH"
echo "Latest DMG: $CURRENT_LINK/SideScreen-${VERSION}-mac-universal.dmg"
echo "Manifest: $OUTPUT_DIR/BUILD-MANIFEST.txt"
