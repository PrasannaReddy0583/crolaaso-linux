#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# first-boot.sh — Assemble a minimal rootfs and boot in QEMU.
#
# This is the Phase A script for rapid iteration. It creates
# a rootfs from ONLY the binaries we've already compiled:
#   - crolaaso-init (PID 1)
#   - crolaaso-procmgr (process manager)
#   - BusyBox (shell + core utilities)
#   - Config files from services/configs/
#
# Service daemons (dbus, seatd, pipewire, etc.) are NOT included.
# Init will log errors for missing services and continue to the
# fallback shell. This is expected — the goal is to verify:
#   1. Kernel boots and finds init
#   2. Virtual filesystems mount correctly
#   3. Logging works
#   4. Hostname is set
#   5. cgroup tiers are created
#   6. Module loading runs (may fail without modules)
#   7. Sysctl tunables are applied
#   8. Shell spawns and is interactive
#
# Usage:
#   ./first-boot.sh           Build rootfs + boot in QEMU
#   ./first-boot.sh --build   Only build rootfs (don't boot)

set -euo pipefail

# ─── Configuration ────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "${SCRIPT_DIR}")"
OUTPUT="${SCRIPT_DIR}/_first-boot-rootfs"

KERNEL="${PROJECT_ROOT}/kernel/linux-6.15.4/arch/x86/boot/bzImage"
INIT_BIN="${PROJECT_ROOT}/init/target/x86_64-unknown-linux-musl/release/crolaaso-init"
PROCMGR_BIN="${PROJECT_ROOT}/procmgr/target/x86_64-unknown-linux-musl/release/crolaaso-procmgr"
BUSYBOX="${PROJECT_ROOT}/kernel/rootfs/bin/busybox"
CONFIGS="${SCRIPT_DIR}/configs"

BUILD_ONLY=false
if [ "${1:-}" = "--build" ]; then
    BUILD_ONLY=true
fi

# ─── Helpers ──────────────────────────────────────────────

log_ok()   { printf '\033[32m[OK]\033[0m    %s\n'   "$1"; }
log_info() { printf '\033[34m[INFO]\033[0m  %s\n'   "$1"; }
log_err()  { printf '\033[31m[ERROR]\033[0m %s\n'   "$1" >&2; }

# ─── Preflight ────────────────────────────────────────────

preflight() {
    local ok=true

    if [ ! -f "${KERNEL}" ]; then
        log_err "Kernel not found: ${KERNEL}"
        ok=false
    fi

    if [ ! -f "${INIT_BIN}" ]; then
        log_err "Init not found: ${INIT_BIN}"
        log_info "Build: cd init && cargo build --release"
        ok=false
    fi

    if [ ! -f "${PROCMGR_BIN}" ]; then
        log_err "Procmgr not found: ${PROCMGR_BIN}"
        log_info "Build: cd procmgr && cargo build --release"
        ok=false
    fi

    if [ ! -f "${BUSYBOX}" ]; then
        log_err "BusyBox not found: ${BUSYBOX}"
        ok=false
    fi

    if ! command -v qemu-system-x86_64 &>/dev/null; then
        log_err "QEMU not found. Install: pacman -S qemu-full"
        ok=false
    fi

    if ! $ok; then
        exit 1
    fi

    log_ok "Preflight passed"
}

# ─── Build Rootfs ─────────────────────────────────────────

build_rootfs() {
    log_info "Assembling minimal rootfs at: ${OUTPUT}"

    # Clean previous build.
    rm -rf "${OUTPUT}"

    # ── Directory tree ────────────────────────────────────
    mkdir -p "${OUTPUT}"/{proc,sys,dev,tmp,run,boot,root}
    mkdir -p "${OUTPUT}"/usr/{bin,lib,libexec,share}
    mkdir -p "${OUTPUT}"/etc/crolaaso/services
    mkdir -p "${OUTPUT}"/etc/modules-load.d
    mkdir -p "${OUTPUT}"/etc/sysctl.d
    mkdir -p "${OUTPUT}"/var/log/services
    mkdir -p "${OUTPUT}"/var/lib/{iwd,chrony}
    mkdir -p "${OUTPUT}"/home/user
    mkdir -p "${OUTPUT}"/run/{dbus,crolaaso,user/1000}
    mkdir -p "${OUTPUT}"/usr/share/dbus-1/system.d

    chmod 1777 "${OUTPUT}/tmp"
    chmod 700  "${OUTPUT}/root"
    chmod 700  "${OUTPUT}/home/user"
    chmod 700  "${OUTPUT}/var/lib/iwd"
    chmod 700  "${OUTPUT}/run/user/1000"

    log_ok "Directory tree created"

    # ── Binaries ──────────────────────────────────────────
    cp "${INIT_BIN}" "${OUTPUT}/usr/bin/crolaaso-init"
    chmod 755 "${OUTPUT}/usr/bin/crolaaso-init"
    log_ok "crolaaso-init installed ($(du -h "${OUTPUT}/usr/bin/crolaaso-init" | cut -f1))"

    cp "${PROCMGR_BIN}" "${OUTPUT}/usr/bin/crolaaso-procmgr"
    chmod 755 "${OUTPUT}/usr/bin/crolaaso-procmgr"
    log_ok "crolaaso-procmgr installed ($(du -h "${OUTPUT}/usr/bin/crolaaso-procmgr" | cut -f1))"

    cp "${BUSYBOX}" "${OUTPUT}/usr/bin/busybox"
    chmod 755 "${OUTPUT}/usr/bin/busybox"
    log_ok "BusyBox installed ($(du -h "${OUTPUT}/usr/bin/busybox" | cut -f1))"

    # ── BusyBox symlinks ──────────────────────────────────
    local applets=(
        sh ash ls cat echo mkdir rm cp mv ln
        mount umount grep sed awk head tail
        ps kill sleep date hostname dmesg
        ifconfig route ping ip
        vi less more wc sort uniq tr cut
        chmod chown chgrp id whoami su
        tar gzip gunzip
        find xargs tee pwd env printenv
        reboot poweroff halt
        true false test
        modprobe insmod rmmod lsmod depmod
        login
        df du free top uptime uname
        mknod mktemp
    )

    for applet in "${applets[@]}"; do
        ln -sf busybox "${OUTPUT}/usr/bin/${applet}"
    done

    # Compatibility symlinks.
    ln -sfn usr/bin     "${OUTPUT}/bin"
    ln -sfn usr/lib     "${OUTPUT}/lib"
    ln -sfn usr/libexec "${OUTPUT}/sbin"

    log_ok "BusyBox symlinks created (${#applets[@]} applets)"

    # ── Service TOML configs ──────────────────────────────
    for toml_file in "${CONFIGS}/services/"*.toml; do
        if [ -f "${toml_file}" ]; then
            cp "${toml_file}" "${OUTPUT}/etc/crolaaso/services/"
        fi
    done
    log_ok "Service configs installed"

    # ── System configuration ──────────────────────────────
    cp "${CONFIGS}/system/passwd"      "${OUTPUT}/etc/passwd"
    cp "${CONFIGS}/system/group"       "${OUTPUT}/etc/group"
    cp "${CONFIGS}/system/shadow"      "${OUTPUT}/etc/shadow"
    cp "${CONFIGS}/system/hostname"    "${OUTPUT}/etc/hostname"
    cp "${CONFIGS}/system/resolv.conf" "${OUTPUT}/etc/resolv.conf"
    cp "${CONFIGS}/system/fstab"       "${OUTPUT}/etc/fstab"
    cp "${CONFIGS}/system/chrony.conf" "${OUTPUT}/etc/chrony.conf"
    cp "${CONFIGS}/system/system.toml" "${OUTPUT}/etc/crolaaso/system.toml"

    chmod 600 "${OUTPUT}/etc/shadow"
    log_ok "System configs installed"

    # ── Module/sysctl configs ─────────────────────────────
    for conf_file in "${CONFIGS}/system/modules-load.d/"*.conf; do
        [ -f "${conf_file}" ] && cp "${conf_file}" "${OUTPUT}/etc/modules-load.d/"
    done
    for conf_file in "${CONFIGS}/system/sysctl.d/"*.conf; do
        [ -f "${conf_file}" ] && cp "${conf_file}" "${OUTPUT}/etc/sysctl.d/"
    done
    log_ok "Module and sysctl configs installed"

    # ── D-Bus config ──────────────────────────────────────
    if [ -f "${CONFIGS}/dbus/system.conf" ]; then
        cp "${CONFIGS}/dbus/system.conf" "${OUTPUT}/usr/share/dbus-1/system.conf"
    fi

    # ── Report ────────────────────────────────────────────
    echo ""
    echo "═══════════════════════════════════════════════"
    echo "  Minimal rootfs assembled"
    echo "═══════════════════════════════════════════════"
    echo ""
    echo "  Size: $(du -sh "${OUTPUT}" | cut -f1)"
    echo ""
    echo "  Binaries:"
    ls -lh "${OUTPUT}/usr/bin/crolaaso-init"
    ls -lh "${OUTPUT}/usr/bin/crolaaso-procmgr"
    ls -lh "${OUTPUT}/usr/bin/busybox"
    echo ""
    echo "  Service configs: $(ls "${OUTPUT}/etc/crolaaso/services/"*.toml 2>/dev/null | wc -l)"
    echo "  Shadow mode: $(stat -c %a "${OUTPUT}/etc/shadow")"
    echo ""
}

# ─── Create Initramfs ────────────────────────────────────

create_initramfs() {
    CPIO_FILE="${SCRIPT_DIR}/_first-boot.cpio.gz"

    log_info "Creating initramfs..."
    cd "${OUTPUT}"
    find . -print0 | cpio --null -oH newc 2>/dev/null | gzip > "${CPIO_FILE}"
    cd "${SCRIPT_DIR}"

    log_ok "Initramfs: ${CPIO_FILE} ($(du -h "${CPIO_FILE}" | cut -f1))"
}

# ─── Boot QEMU ────────────────────────────────────────────

boot_qemu() {
    echo ""
    echo "═══════════════════════════════════════════════"
    echo "  Crolaaso Linux — First Boot"
    echo "═══════════════════════════════════════════════"
    echo ""
    echo "  Kernel:    ${KERNEL}"
    echo "  Initramfs: ${CPIO_FILE}"
    echo "  Memory:    2G"
    echo "  CPUs:      2"
    echo ""
    echo "  ┌─────────────────────────────────────────┐"
    echo "  │  Press Ctrl+A then X to exit QEMU       │"
    echo "  │  Press Ctrl+A then C for QEMU monitor   │"
    echo "  └─────────────────────────────────────────┘"
    echo ""

    qemu-system-x86_64 \
        -kernel "${KERNEL}" \
        -initrd "${CPIO_FILE}" \
        -append "rdinit=/usr/bin/crolaaso-init console=ttyS0 loglevel=7 panic=10" \
        -m 2G \
        -smp 2 \
        -cpu host \
        -enable-kvm \
        -nographic \
        -no-reboot
}

# ─── Main ─────────────────────────────────────────────────

main() {
    echo ""
    echo "═══════════════════════════════════════════════"
    echo "  Crolaaso Linux — Phase A: First Boot"
    echo "═══════════════════════════════════════════════"
    echo ""

    preflight
    build_rootfs

    if $BUILD_ONLY; then
        echo "Rootfs built. Run without --build to boot."
        exit 0
    fi

    create_initramfs
    boot_qemu
}

main

