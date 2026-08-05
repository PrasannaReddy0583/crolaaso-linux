#!/bin/bash
# musl-build-all.sh — Run all phases in sequence.
# Must run as root (some phases need root for installs).
#
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [ "$(id -u)" -ne 0 ]; then
    echo "Run as root: su -c './build/scripts/musl-build-all.sh'"
    exit 1
fi

START=$(date +%s)

echo ""
echo "╔══════════════════════════════════════════════════════╗"
echo "║  Crolaaso Linux — Full Static musl Build            ║"
echo "║  All binaries: musl libc + static linking           ║"
echo "║  Zero shared libraries. Truly from scratch.         ║"
echo "╚══════════════════════════════════════════════════════╝"
echo ""

"${SCRIPT_DIR}/musl-phase0-toolchain.sh" 2>&1 | tee -a /tmp/crolaaso-build.log
"${SCRIPT_DIR}/musl-phase1-libraries.sh" 2>&1 | tee -a /tmp/crolaaso-build.log
"${SCRIPT_DIR}/musl-phase2-userspace.sh" 2>&1 | tee -a /tmp/crolaaso-build.log
"${SCRIPT_DIR}/musl-phase3-system.sh"    2>&1 | tee -a /tmp/crolaaso-build.log
"${SCRIPT_DIR}/musl-phase4-networking.sh" 2>&1 | tee -a /tmp/crolaaso-build.log
"${SCRIPT_DIR}/musl-phase5-rootfs.sh"    2>&1 | tee -a /tmp/crolaaso-build.log

ELAPSED=$(( $(date +%s) - START ))
MINS=$((ELAPSED / 60))
SECS=$((ELAPSED % 60))

echo ""
echo "╔══════════════════════════════════════════════════════╗"
echo "║  BUILD COMPLETE in ${MINS}m ${SECS}s"
echo "║                                                      ║"
echo "║  Rootfs: build/musl/rootfs/                          ║"
echo "║  Log:    /tmp/crolaaso-build.log                     ║"
echo "║                                                      ║"
echo "║  Flash:                                              ║"
echo "║    ./boot/disk-image.sh --rootfs build/musl/rootfs   ║"
echo "║    dd if=boot/_crolaaso-disk.img of=/dev/sda \\       ║"
echo "║       bs=4M status=progress && sync                  ║"
echo "╚══════════════════════════════════════════════════════╝"
echo ""
