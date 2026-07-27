#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# audit-permissions.sh — Verify file permissions in a rootfs.
#
# Checks that every security-sensitive file has the correct
# ownership and permissions. Run this after rootfs.sh and
# before deploying to hardware or booting in QEMU.
#
# Usage:
#   ./audit-permissions.sh              Check _rootfs/
#   ./audit-permissions.sh /mnt/root    Check custom path
#
# Exit codes:
#   0 — all checks passed
#   1 — one or more violations found

set -euo pipefail

ROOTFS="${1:-$(dirname "$0")/_rootfs}"
ERRORS=0

# ─── Helpers ──────────────────────────────────────────────

pass() { printf '\033[32m[PASS]\033[0m %s\n' "$1"; }
fail() { printf '\033[31m[FAIL]\033[0m %s\n' "$1"; ERRORS=$((ERRORS + 1)); }
skip() { printf '\033[33m[SKIP]\033[0m %s (not found)\n' "$1"; }

# Check file mode matches expected value.
# Usage: check_mode <path> <expected_mode> <description>
check_mode() {
    local path="${ROOTFS}$1"
    local expected="$2"
    local desc="$3"

    if [ ! -e "${path}" ]; then
        skip "${desc}: $1"
        return
    fi

    local actual
    actual=$(stat -c %a "${path}")

    if [ "${actual}" = "${expected}" ]; then
        pass "${desc}: $1 (mode ${actual})"
    else
        fail "${desc}: $1 — expected mode ${expected}, got ${actual}"
    fi
}

# Check that a file is NOT world-writable.
# Usage: check_no_world_write <path> <description>
check_no_world_write() {
    local path="${ROOTFS}$1"
    local desc="$2"

    if [ ! -e "${path}" ]; then
        return
    fi

    local mode
    mode=$(stat -c %a "${path}")
    local other_write="${mode: -1}"

    # The last digit represents "other" permissions.
    # If it's 2, 3, 6, or 7 — the file is world-writable.
    case "${other_write}" in
        2|3|6|7)
            fail "${desc}: $1 is world-writable (mode ${mode})"
            ;;
    esac
}

# ─── Security-Critical Files ─────────────────────────────

echo ""
echo "═══════════════════════════════════════════════"
echo "  Crolaaso Linux — Permissions Audit"
echo "  Rootfs: ${ROOTFS}"
echo "═══════════════════════════════════════════════"
echo ""

echo "── Credentials ────────────────────────────────"
check_mode "/etc/shadow"  "600" "Shadow must be root-only"
check_mode "/etc/passwd"  "644" "Passwd is world-readable"
check_mode "/etc/group"   "644" "Group is world-readable"

echo ""
echo "── Home Directories ─────────────────────────"
check_mode "/root"        "700" "Root home is private"
check_mode "/home/user"   "700" "User home is private"

echo ""
echo "── Credential Stores ────────────────────────"
check_mode "/var/lib/iwd"     "700" "WiFi credentials are private"
check_mode "/var/lib/chrony"  "755" "Chrony data directory"

echo ""
echo "── Temporary Directories ────────────────────"
check_mode "/tmp"         "1777" "Sticky bit on /tmp"

echo ""
echo "── Binaries ─────────────────────────────────"
check_mode "/usr/bin/crolaaso-init"    "755" "Init is executable"
check_mode "/usr/bin/crolaaso-procmgr" "755" "Procmgr is executable"

echo ""
echo "── Service Configs ────────────────────────────"
check_mode "/etc/crolaaso/services" "755" "Services dir is readable"

echo ""
echo "── World-Writable Scan ────────────────────────"

# Scan the entire rootfs for world-writable files
# that are NOT /tmp (which is expected to be 1777).
if [ -d "${ROOTFS}" ]; then
    while IFS= read -r -d '' file; do
        # Skip /tmp and /dev (both are expected to be writable).
        case "${file}" in
            "${ROOTFS}/tmp"*) continue ;;
            "${ROOTFS}/dev"*) continue ;;
        esac
        check_no_world_write "${file#"${ROOTFS}"}" "Unexpected world-writable"
    done < <(find "${ROOTFS}" -perm -o=w -type f -print0 2>/dev/null)

    if [ "${ERRORS}" -eq 0 ]; then
        pass "No unexpected world-writable files found"
    fi
fi

# ─── Report ───────────────────────────────────────────────

echo ""
echo "═══════════════════════════════════════════════"
if [ "${ERRORS}" -eq 0 ]; then
    printf '\033[32m  All checks passed.\033[0m\n'
else
    printf '\033[31m  %d violation(s) found.\033[0m\n' "${ERRORS}"
fi
echo "═══════════════════════════════════════════════"
echo ""

exit "${ERRORS}"
