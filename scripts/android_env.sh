#!/bin/bash
# Shared Android build environment checks for the helper scripts.

sidescreen_compatible_java_home() {
    [ -x "$1/bin/java" ] || return 1
    local major
    major=$("$1/bin/java" -version 2>&1 | awk -F '"' '/version/ {split($2, v, "."); print v[1]; exit}')
    case "$major" in
        17|18|19|20|21) return 0 ;;
        *) return 1 ;;
    esac
}

sidescreen_configure_java() {
    if [ -n "${JAVA_HOME:-}" ]; then
        sidescreen_compatible_java_home "$JAVA_HOME"
        return $?
    fi

    local studio_java_home="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
    if sidescreen_compatible_java_home "$studio_java_home"; then
        export JAVA_HOME="$studio_java_home"
        return 0
    fi

    if [ -x "/usr/libexec/java_home" ]; then
        local java_version detected_java_home
        for java_version in 21 17; do
            detected_java_home=$(/usr/libexec/java_home -v "$java_version" 2>/dev/null || true)
            if sidescreen_compatible_java_home "$detected_java_home"; then
                export JAVA_HOME="$detected_java_home"
                return 0
            fi
        done
    fi
    return 1
}

sidescreen_configure_android_sdk() {
    if [ -z "${ANDROID_HOME:-}" ] && [ -z "${ANDROID_SDK_ROOT:-}" ] && [ -d "$HOME/Library/Android/sdk" ]; then
        export ANDROID_SDK_ROOT="$HOME/Library/Android/sdk"
    fi
}
