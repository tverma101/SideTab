#!/usr/bin/env bash

# Resolve one ADB executable for every SideScreen helper script.
#
# Android Studio's platform-tools are preferred because they track newer
# Android releases and keep the install/reverse path on the same binary. An
# explicit SIDESCREEN_ADB (or legacy ADB) override remains available for CI
# and unusual SDK layouts.

sidescreen_resolve_adb() {
    local explicit="${SIDESCREEN_ADB:-${ADB:-}}"
    local candidate sdk_root

    if [[ -n "$explicit" ]]; then
        if [[ "$explicit" == */* ]]; then
            [[ -x "$explicit" ]] || return 1
            printf '%s\n' "$explicit"
            return 0
        fi
        command -v "$explicit"
        return $?
    fi

    local sdk_roots=()
    [[ -n "${ANDROID_HOME:-}" ]] && sdk_roots+=("$ANDROID_HOME")
    [[ -n "${ANDROID_SDK_ROOT:-}" && "${ANDROID_SDK_ROOT:-}" != "${ANDROID_HOME:-}" ]] && sdk_roots+=("$ANDROID_SDK_ROOT")
    [[ -d "$HOME/Library/Android/sdk" ]] && sdk_roots+=("$HOME/Library/Android/sdk")

    for sdk_root in "${sdk_roots[@]}"; do
        candidate="$sdk_root/platform-tools/adb"
        if [[ -x "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done

    for candidate in /opt/homebrew/bin/adb /usr/local/bin/adb; do
        if [[ -x "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done

    command -v adb
}

# Return the first ready physical USB transport from `adb devices -l` input.
# Wi-Fi transports are also reported as `device`, so `$2 == device` alone is
# unsafe when Android wireless debugging is enabled at the same time.
sidescreen_first_usb_serial() {
    awk '
        NR > 1 && $2 == "device" {
            for (i = 3; i <= NF; i++) {
                if ($i ~ /^usb:/) {
                    print $1
                    exit
                }
            }
        }
    '
}

# Resolve a physical USB device directly when a caller does not already have
# the `adb devices -l` output available for diagnostics.
sidescreen_resolve_usb_serial() {
    local adb_bin="${1:-}"
    [[ -n "$adb_bin" ]] || return 1
    "$adb_bin" devices -l 2>/dev/null | sidescreen_first_usb_serial
}


# ADB lists either a TCP endpoint or a paired mDNS service instance as the serial.
sidescreen_is_network_serial() {
    [[ "$1" =~ :[0-9]+$ || "$1" == *._adb-tls-connect._tcp || "$1" == *._adb-tls-connect._tcp. ]]
}

sidescreen_first_network_serial() {
    awk 'NR > 1 && $2 == "device" && $1 ~ /(:[0-9]+|\._adb-tls-connect\._tcp\.?)$/ { print $1; exit }'
}

# Emit every ready transport, physical USB entries first and network entries
# second. Keeping the complete list lets backup tooling warn when its first
# target is ambiguous instead of silently discarding the other devices.
sidescreen_ready_serials() {
    awk '
        NR > 1 && $2 == "device" {
            is_usb = 0
            for (i = 3; i <= NF; i++) {
                if ($i ~ /^usb:/) is_usb = 1
            }
            if (is_usb) {
                usb[++usb_count] = $1
            } else if ($1 ~ /(:[0-9]+|\._adb-tls-connect\._tcp\.?)$/) {
                network[++network_count] = $1
            }
        }
        END {
            for (i = 1; i <= usb_count; i++) print usb[i]
            for (i = 1; i <= network_count; i++) print network[i]
        }
    '
}

# Prefer a physical USB transport, then fall back to a connected network one.
# Install/backup helpers can target either transport; USB remains first because
# it is the lower-latency wired validation path.
sidescreen_first_ready_serial() {
    sidescreen_ready_serials | awk 'NR == 1 { print; exit }'
}

# Resolve the first ready transport directly, USB first.
sidescreen_resolve_ready_serial() {
    local adb_bin="${1:-}"
    [[ -n "$adb_bin" ]] || return 1
    "$adb_bin" devices -l 2>/dev/null | sidescreen_first_ready_serial
}

# Discover a paired wireless-debugging / network ADB target and connect to it.
# Prints the ready serial on success. Pairing is interactive and deliberately
# remains a user step (`adb pair host:port`); this helper only reconnects an
# already-paired or explicitly named target. Explicit selection fails closed:
# it never substitutes another connected target for the requested serial. mDNS
# discovery verifies the listed service instance as an alternate name for the
# same endpoint, so a normal paired TLS transport is accepted only when that
# exact instance becomes ready.
sidescreen_ready_adb_serial() {
    local adb_bin="$1" serial="$2" alias="${3:-}"
    "$adb_bin" devices 2>/dev/null | awk -v serial="$serial" -v alternate="$alias" '
        NR > 1 && $2 == "device" && ($1 == serial || $1 == alternate) { print $1; exit }
    '
}

sidescreen_try_wireless_adb() {
    local adb_bin="$1" endpoint="$2" alias="${3:-}" ready attempt
    ready="$(sidescreen_ready_adb_serial "$adb_bin" "$endpoint" "$alias")"
    if [[ -n "$ready" ]]; then
        printf '%s\n' "$ready"
        return 0
    fi
    [[ "$endpoint" =~ :[0-9]+$ ]] || return 1
    "$adb_bin" connect "$endpoint" >/dev/null 2>&1 || true
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        ready="$(sidescreen_ready_adb_serial "$adb_bin" "$endpoint" "$alias")"
        if [[ -n "$ready" ]]; then
            printf '%s\n' "$ready"
            return 0
        fi
        sleep 0.3
    done
    return 1
}

sidescreen_connect_wireless_adb() {
    local adb_bin="${1:-}" explicit="${2:-${SIDESCREEN_WIRELESS_ADB:-${SIDESCREEN_ADB_SERIAL:-}}}"
    [[ -n "$adb_bin" ]] || return 1
    if [[ -n "$explicit" ]]; then
        sidescreen_is_network_serial "$explicit" || return 1
        sidescreen_try_wireless_adb "$adb_bin" "$explicit"
        return $?
    fi

    local existing endpoint instance ready
    existing="$("$adb_bin" devices 2>/dev/null | sidescreen_first_network_serial)"
    if [[ -n "$existing" ]]; then
        printf '%s\n' "$existing"
        return 0
    fi

    while read -r instance endpoint; do
        if ready="$(sidescreen_try_wireless_adb "$adb_bin" "$endpoint" "${instance}._adb-tls-connect._tcp")"; then
            printf '%s\n' "$ready"
            return 0
        fi
    done < <("$adb_bin" mdns services 2>/dev/null | awk '$2 ~ /^_adb-tls-connect\._tcp\.?$/ && NF >= 3 { print $1, $NF }')

    local wireless_host="${SIDESCREEN_WIRELESS_HOST:-}"
    [[ -n "$wireless_host" ]] || return 1
    if [[ "$wireless_host" == *:* && "$wireless_host" != \[*\] ]]; then
        wireless_host="[$wireless_host]"
    fi
    sidescreen_try_wireless_adb "$adb_bin" "${wireless_host}:5555"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    sidescreen_resolve_adb
fi
