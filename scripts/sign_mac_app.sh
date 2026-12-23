#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_PATH="${1:-$ROOT_DIR/SideScreen.app}"

if [ ! -d "$APP_PATH" ]; then
    echo "App bundle not found: $APP_PATH" >&2
    exit 1
fi

# Local builds prefer the Apple-issued Apple Development identity so TCC grants
# (Screen Recording, Accessibility) survive rebuilds. Only Apple Development is
# auto-selected; other identities such as QuotaBar Local Dev must be requested
# explicitly via SIDESCREEN_CODESIGN_IDENTITY. If no Apple Development identity
# exists, fall back to ad-hoc with an explicit stable designated requirement.
LOCAL_REQUIREMENT='=designated => identifier "com.sidescreen.app" and info[CFBundleName] = "Side Screen"'

SIGNING_IDENTITY="${SIDESCREEN_CODESIGN_IDENTITY:-}"
if [ -z "$SIGNING_IDENTITY" ]; then
    SIGNING_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Apple Development:.*\)"/\1/p' | head -1 || true)
fi

if [ -n "$SIGNING_IDENTITY" ] && [ "$SIGNING_IDENTITY" != "-" ]; then
    # Avoid a surprise Keychain prompt if the login keychain is locked. Do not
    # kill codesign/SecurityAgent if a prompt does appear; let the user answer it.
    if ! /usr/bin/perl -e 'alarm 3; exec @ARGV' /usr/bin/security show-keychain-info "$HOME/Library/Keychains/login.keychain-db" >/dev/null 2>&1; then
        echo "  Login keychain is locked or unavailable; unlock it first:" >&2
        echo "    security unlock-keychain ~/Library/Keychains/login.keychain-db" >&2
        echo "  Or set SIDESCREEN_CODESIGN_IDENTITY=- for an ad-hoc build." >&2
        exit 1
    fi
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
    echo "  No Apple Development identity found; using stable ad-hoc signing"
    codesign \
        --force \
        --deep \
        --sign - \
        --requirements "$LOCAL_REQUIREMENT" \
        --entitlements "$ROOT_DIR/MacHost/SideScreen.entitlements" \
        "$APP_PATH"
fi

codesign --verify --deep --strict --verbose=2 "$APP_PATH"
