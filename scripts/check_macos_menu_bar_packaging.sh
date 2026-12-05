#!/usr/bin/env bash
set -euo pipefail

# Guard the two menu-bar invariants that source inspection and unit tests can
# miss: the process must run as an accessory app, and every packaged bundle
# must carry the same LSUIElement-enabled metadata. A regular Dock app has its
# status-item click routed through activation on macOS 27, which can switch
# Spaces and cancel the menu before it appears.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_PATH=""

usage() {
    echo "Usage: $0 [--app /path/to/SideScreen.app]"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --app)
            if [ "$#" -lt 2 ]; then
                echo "Missing value for --app" >&2
                usage >&2
                exit 2
            fi
            APP_PATH="$2"
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

fail() {
    echo "menu-bar packaging check failed: $*" >&2
    exit 1
}

plist_value() {
    local key="$1"
    local plist="$2"
    /usr/libexec/PlistBuddy -c "Print :$key" "$plist" 2>/dev/null
}

MAIN_SWIFT="$ROOT_DIR/MacHost/Sources/main.swift"
CANONICAL_PLIST="$ROOT_DIR/MacHost/Info.plist"
INSTALL_SCRIPT="$ROOT_DIR/scripts/install_mac.sh"

[ -f "$MAIN_SWIFT" ] || fail "missing $MAIN_SWIFT"
[ -f "$CANONICAL_PLIST" ] || fail "missing $CANONICAL_PLIST"
[ -f "$INSTALL_SCRIPT" ] || fail "missing $INSTALL_SCRIPT"

grep -Fq 'app.setActivationPolicy(.accessory)' "$MAIN_SWIFT" \
    || fail "main.swift must use NSApplication.ActivationPolicy.accessory"
if grep -Fq 'app.setActivationPolicy(.regular)' "$MAIN_SWIFT"; then
    fail "main.swift must not use NSApplication.ActivationPolicy.regular"
fi

[ "$(plist_value LSUIElement "$CANONICAL_PLIST" || true)" = "true" ] \
    || fail "MacHost/Info.plist must set LSUIElement to true"

required_keys=(
    CFBundleExecutable
    CFBundleIconFile
    CFBundleIdentifier
    CFBundleName
    CFBundleDisplayName
    CFBundleVersion
    CFBundleShortVersionString
    CFBundlePackageType
    LSMinimumSystemVersion
    LSUIElement
    NSHighResolutionCapable
    NSSupportsAutomaticGraphicsSwitching
    NSScreenCaptureUsageDescription
    NSLocalNetworkUsageDescription
    NSBonjourServices
)
for key in "${required_keys[@]}"; do
    plist_value "$key" "$CANONICAL_PLIST" >/dev/null \
        || fail "MacHost/Info.plist is missing required key $key"
done

[ "$(plist_value CFBundleExecutable "$CANONICAL_PLIST" || true)" = "SideScreen" ] \
    || fail "CFBundleExecutable must be SideScreen"
[ "$(plist_value CFBundleIdentifier "$CANONICAL_PLIST" || true)" = "com.sidescreen.app" ] \
    || fail "CFBundleIdentifier must be com.sidescreen.app"

grep -Fq 'INSTALL_ROOT="${SIDESCREEN_INSTALL_ROOT:-/Applications}"' "$INSTALL_SCRIPT" \
    || fail "install_mac.sh must default to /Applications so macOS 27 menu-bar hiding does not force-hide SideTab"

if grep -Fq '<key>LSUIElement</key>' "$ROOT_DIR/scripts/build_mac.sh" "$ROOT_DIR/scripts/dev-test.sh"; then
    fail "build scripts must copy MacHost/Info.plist instead of embedding a divergent plist"
fi
if grep -Eq 'pkill|cleanup_old_app_copies\.sh' "$ROOT_DIR/scripts/build_mac.sh"; then
    fail "build_mac.sh must not stop the running app or prune installed app copies"
fi

if [ -n "$APP_PATH" ]; then
    BUNDLE_PLIST="$APP_PATH/Contents/Info.plist"
    [ -d "$APP_PATH" ] || fail "app bundle does not exist: $APP_PATH"
    [ -f "$BUNDLE_PLIST" ] || fail "app bundle is missing Contents/Info.plist: $APP_PATH"
    cmp -s "$CANONICAL_PLIST" "$BUNDLE_PLIST" \
        || fail "$APP_PATH/Contents/Info.plist does not match MacHost/Info.plist"
    [ "$(plist_value LSUIElement "$BUNDLE_PLIST" || true)" = "true" ] \
        || fail "$APP_PATH must set LSUIElement to true"
fi

echo "macOS menu-bar packaging invariants OK"
