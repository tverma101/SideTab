#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_PATH="${1:-$ROOT_DIR/SideScreen.app}"

if [ ! -d "$APP_PATH" ]; then
    echo "App bundle not found: $APP_PATH" >&2
    exit 1
fi

# Local builds default to ad-hoc signing with an explicit, stable designated
# requirement. This avoids touching the login keychain (codesign prompts for
# keychain access when using an Apple Development identity) while keeping TCC
# approval attached to the same identity across local rebuilds. Set
# SIDESCREEN_CODESIGN_IDENTITY to opt into a certificate-backed identity.
LOCAL_REQUIREMENT='=designated => identifier "com.sidescreen.app" and info[CFBundleName] = "Side Screen"'

SIGNING_IDENTITY="${SIDESCREEN_CODESIGN_IDENTITY:-}"

if [ -n "$SIGNING_IDENTITY" ]; then
    echo "  Signing with: $SIGNING_IDENTITY"
    # Let codesign derive its normal certificate-backed designated
    # requirement. This keeps Screen Recording approval attached to the same
    # development identity across local rebuilds and app-bundle paths.
    codesign \
        --force \
        --deep \
        --sign "$SIGNING_IDENTITY" \
        --entitlements "$ROOT_DIR/MacHost/SideScreen.entitlements" \
        "$APP_PATH"
else
    echo "  No explicit signing identity; using stable ad-hoc signing"
    codesign \
        --force \
        --deep \
        --sign - \
        --requirements "$LOCAL_REQUIREMENT" \
        --entitlements "$ROOT_DIR/MacHost/SideScreen.entitlements" \
        "$APP_PATH"
fi

codesign --verify --deep --strict --verbose=2 "$APP_PATH"
