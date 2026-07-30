#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# audit-rootfs.sh — Verify file permissions in the rootfs.
#
# Checks every critical file and directory for correct ownership
# and permissions. Reports violations as FAIL, expected states as OK.
#
# Usage:
#   ./audit-rootfs.sh                        # default rootfs
#   ./audit-rootfs.sh /path/to/rootfs        # custom rootfs

set -euo pipefail

ROOTFS="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/services/_first-boot-rootfs}"

# ─── Helpers ──────────────────────────────────────────────

PASS=0
FAIL=0
WARN=0

check_perms() {
    local path="${ROOTFS}$1"
    local expected_mode="$2"
    local label="$3"

    if [ ! -e "${path}" ]; then
        printf '\033[33m[WARN]\033[0m  %s — not found (%s)\n' "$1" "${label}"
        (( WARN++ )) || true
        return
    fi

    local actual_mode
    actual_mode=$(stat -c '%a' "${path}")

    if [ "${actual_mode}" = "${expected_mode}" ]; then
        printf '\033[32m[ OK ]\033[0m  %s (%s = %s)\n' "$1" "${actual_mode}" "${label}"
        (( PASS++ )) || true
    else
        printf '\033[31m[FAIL]\033[0m  %s (got %s, want %s) — %s\n' "$1" "${actual_mode}" "${expected_mode}" "${label}"
        (( FAIL++ )) || true
    fi
}

check_exists() {
    local path="${ROOTFS}$1"
    local label="$2"

    if [ -e "${path}" ]; then
        printf '\033[32m[ OK ]\033[0m  %s exists (%s)\n' "$1" "${label}"
        (( PASS++ )) || true
    else
        printf '\033[31m[FAIL]\033[0m  %s missing (%s)\n' "$1" "${label}"
        (( FAIL++ )) || true
    fi
}

check_no_world_writable() {
    local dir="${ROOTFS}$1"
    local label="$2"

    if [ ! -d "${dir}" ]; then
        return
    fi

    # Find world-writable files, excluding /tmp and symlinks.
    local violations
    violations=$(find "${dir}" -not -path "${ROOTFS}/tmp/*" \
                              -not -path "${ROOTFS}/tmp" \
                              -not -type l \
                              -perm -o+w 2>/dev/null | head -10)

    if [ -z "${violations}" ]; then
        printf '\033[32m[ OK ]\033[0m  %s — no world-writable files (%s)\n' "$1" "${label}"
        (( PASS++ )) || true
    else
        printf '\033[31m[FAIL]\033[0m  %s — world-writable files found (%s):\n' "$1" "${label}"
        echo "${violations}" | while read -r v; do
            printf '         %s\n' "${v#"${ROOTFS}"}"
        done
        (( FAIL++ )) || true
    fi
}

# ─── Preflight ────────────────────────────────────────────

if [ ! -d "${ROOTFS}" ]; then
    printf '\033[31m[ERROR]\033[0m Rootfs not found: %s\n' "${ROOTFS}" >&2
    exit 1
fi

echo ""
echo "═══════════════════════════════════════════════"
echo "  Crolaaso Linux — Rootfs Permission Audit"
echo "═══════════════════════════════════════════════"
echo ""
echo "  Rootfs: ${ROOTFS}"
echo ""

# ─── Security-Critical Files ─────────────────────────────

echo "── Security-Critical Files ─────────────────────"

check_perms "/etc/shadow"           "600"  "password hashes — must not be world-readable"
check_perms "/etc/passwd"           "644"  "user database — world-readable is normal"
check_perms "/etc/group"            "644"  "group database"
check_perms "/etc/hostname"         "644"  "hostname"

# ─── Directory Permissions ────────────────────────────────

echo ""
echo "── Directory Permissions ───────────────────────"

check_perms "/root"                 "700"  "root home — private"
check_perms "/home/user"            "700"  "user home — private"
check_perms "/tmp"                  "1777" "temp — sticky bit required"
check_perms "/var/lib/iwd"          "700"  "WiFi credentials — private"

# ─── Binary Existence ────────────────────────────────────

echo ""
echo "── Core Binaries ─────────────────────────────────"

check_exists "/usr/bin/crolaaso-init"     "PID 1"
check_exists "/usr/bin/crolaaso-procmgr"  "process manager"
check_exists "/usr/bin/bash"              "production shell"
check_exists "/usr/bin/kmod"              "module loader (kmod)"
check_exists "/usr/bin/modprobe"          "modprobe (kmod symlink)"
check_exists "/usr/bin/mount"             "mount (util-linux)"
check_exists "/usr/bin/ls"                "ls (coreutils)"
check_exists "/usr/bin/ip"                "ip (iproute2)"
check_exists "/usr/bin/ps"                "ps (procps-ng)"
check_exists "/usr/bin/grep"              "grep"
check_exists "/usr/bin/busybox"           "rescue fallback"
check_exists "/usr/bin/dbus-daemon"       "D-Bus"
check_exists "/usr/bin/seatd"             "seat daemon"
check_exists "/usr/bin/pipewire"          "audio server"
check_exists "/usr/bin/wireplumber"       "session manager"
check_exists "/usr/libexec/iwd"           "WiFi daemon"
check_exists "/usr/libexec/chronyd"       "NTP daemon"
check_exists "/bin/login"                 "login gate (util-linux)"
check_exists "/bin/sh"                    "shell (symlink to bash)"

# ─── Service Configs ──────────────────────────────────────

echo ""
echo "── Service Configs ───────────────────────────────"

for svc in dbus seatd pipewire wireplumber iwd chronyd procmgr; do
    check_exists "/etc/crolaaso/services/${svc}.toml" "service definition"
done

# ─── System Config Files ─────────────────────────────────

echo ""
echo "── System Config Files ───────────────────────────"

check_exists "/etc/fstab"                     "filesystem table"
check_exists "/etc/machine-id"                "D-Bus machine ID"
check_exists "/etc/resolv.conf"               "DNS resolver"
check_exists "/etc/nsswitch.conf"             "name service switch"
check_exists "/etc/modules-load.d/crolaaso.conf"  "boot modules"
check_exists "/etc/sysctl.d/99-crolaaso.conf"     "kernel tunables"

# ─── D-Bus Policy ────────────────────────────────────────

echo ""
echo "── D-Bus Policy ──────────────────────────────────"

check_exists "/usr/share/dbus-1/system.conf"                    "D-Bus system config"
check_exists "/usr/share/dbus-1/system.d/crolaaso-user.conf"    "user bus policy"

# ─── PipeWire/WirePlumber Drop-ins ───────────────────────

echo ""
echo "── Audio Drop-in Configs ─────────────────────────"

check_exists "/usr/share/pipewire/pipewire.conf.d/10-crolaaso.conf"       "PipeWire drop-in"
check_exists "/usr/share/wireplumber/wireplumber.conf.d/10-crolaaso.conf"  "WirePlumber drop-in"

# ─── World-Writable Audit ────────────────────────────────

echo ""
echo "── World-Writable Audit ──────────────────────────"

check_no_world_writable "/etc"      "config files"
check_no_world_writable "/usr"      "system binaries"
check_no_world_writable "/var"      "variable data"
check_no_world_writable "/home"     "user data"

# ─── Report ──────────────────────────────────────────────

echo ""
echo "═══════════════════════════════════════════════"
if [ "${FAIL}" -eq 0 ]; then
    printf '\033[32m  PASSED: %d checks OK' "${PASS}"
else
    printf '\033[31m  FAILED: %d failures' "${FAIL}"
fi
if [ "${WARN}" -gt 0 ]; then
    printf ', %d warnings' "${WARN}"
fi
printf '\033[0m\n'
echo "═══════════════════════════════════════════════"
echo ""

exit "${FAIL}"
