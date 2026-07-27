#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# qemu-boot.sh — Boot Crolaaso Linux in QEMU with UEFI (OVMF).
#
# Rapid edit-compile-boot loop for development. No real
# hardware needed. Boots with serial console for easy
# debugging from your terminal.
#
# Usage:
#   ./qemu-boot.sh                         Boot with defaults
#   ./qemu-boot.sh --rootfs /path/to/rootfs Use custom rootfs
#   ./qemu-boot.sh --graphic               Use graphical output
#   ./qemu-boot.sh --mem 4G                Custom memory size
#   ./qemu-boot.sh --initramfs             Boot as initramfs (no disk)
#
# Prerequisites:
#   - qemu-system-x86_64 installed
#   - OVMF firmware (pacman -S edk2-ovmf)
#   - Kernel compiled
#   - Rootfs assembled (services/rootfs.sh)

set -euo pipefail

# ─── Configuration ────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "${SCRIPT_DIR}")"

KERNEL="${PROJECT_ROOT}/kernel/linux-6.15.4/arch/x86/boot/bzImage"
ROOTFS="${PROJECT_ROOT}/services/_rootfs"
MEM="2G"
CPUS="2"
GRAPHIC=false
INITRAMFS_MODE=false

# OVMF firmware paths (varies by distro).
OVMF_CODE=""
for candidate in \
    "/usr/share/edk2/x64/OVMF_CODE.fd" \
    "/usr/share/edk2-ovmf/x64/OVMF_CODE.fd" \
    "/usr/share/OVMF/OVMF_CODE.fd" \
    "/usr/share/qemu/OVMF_CODE.fd"; do
    if [ -f "${candidate}" ]; then
        OVMF_CODE="${candidate}"
        break
    fi
done

# ─── Argument Parsing ────────────────────────────────────

while [ $# -gt 0 ]; do
    case "$1" in
        --rootfs)     ROOTFS="$2"; shift 2 ;;
        --kernel)     KERNEL="$2"; shift 2 ;;
        --mem)        MEM="$2"; shift 2 ;;
        --cpus)       CPUS="$2"; shift 2 ;;
        --graphic)    GRAPHIC=true; shift ;;
        --initramfs)  INITRAMFS_MODE=true; shift ;;
        --help|-h)
            echo "Usage: $0 [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --rootfs PATH   Path to rootfs directory"
            echo "  --kernel PATH   Path to kernel bzImage"
            echo "  --mem SIZE      Memory size (default: 2G)"
            echo "  --cpus NUM      CPU count (default: 2)"
            echo "  --graphic       Use graphical output (default: serial)"
            echo "  --initramfs     Boot as initramfs (no disk image)"
            echo "  -h, --help      Show this help"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

# ─── Helpers ──────────────────────────────────────────────

log_ok()   { printf '\033[32m[OK]\033[0m    %s\n'   "$1"; }
log_info() { printf '\033[34m[INFO]\033[0m  %s\n'   "$1"; }
log_err()  { printf '\033[31m[ERROR]\033[0m %s\n'   "$1" >&2; }

# ─── Preflight ────────────────────────────────────────────

preflight() {
    if ! command -v qemu-system-x86_64 &>/dev/null; then
        log_err "qemu-system-x86_64 not found. Install: pacman -S qemu-full"
        exit 1
    fi

    if [ ! -f "${KERNEL}" ]; then
        log_err "Kernel not found: ${KERNEL}"
        exit 1
    fi

    if [ ! -d "${ROOTFS}" ] && ! $INITRAMFS_MODE; then
        log_err "Rootfs not found: ${ROOTFS}"
        log_info "Build it with: cd services && ./rootfs.sh"
        exit 1
    fi

    if [ -z "${OVMF_CODE}" ]; then
        log_err "OVMF firmware not found. Install: pacman -S edk2-ovmf"
        exit 1
    fi

    log_ok "Preflight passed"
}

# ─── Initramfs Mode ──────────────────────────────────────

boot_initramfs() {
    log_info "Creating initramfs from rootfs..."

    local cpio_file="${SCRIPT_DIR}/_initramfs.cpio.gz"

    # Create a cpio archive from the rootfs directory.
    cd "${ROOTFS}"
    find . -print0 | cpio --null -oH newc 2>/dev/null | gzip > "${cpio_file}"
    cd "${SCRIPT_DIR}"

    local cpio_size
    cpio_size=$(du -h "${cpio_file}" | cut -f1)
    log_ok "Initramfs created: ${cpio_file} (${cpio_size})"

    local console_args=""
    local display_args="-nographic"
    if $GRAPHIC; then
        console_args=""
        display_args=""
    else
        console_args="console=ttyS0"
        display_args="-nographic"
    fi

    log_info "Booting QEMU (initramfs mode)..."
    log_info "  Kernel: ${KERNEL}"
    log_info "  Initramfs: ${cpio_file}"
    log_info "  Memory: ${MEM}, CPUs: ${CPUS}"
    echo ""
    echo "════════════════════════════════════════════"
    echo "  Press Ctrl+A then X to exit QEMU"
    echo "════════════════════════════════════════════"
    echo ""

    qemu-system-x86_64 \
        -kernel "${KERNEL}" \
        -initrd "${cpio_file}" \
        -append "rdinit=/usr/bin/crolaaso-init ${console_args} loglevel=7" \
        -m "${MEM}" \
        -smp "${CPUS}" \
        -cpu host \
        -enable-kvm \
        ${display_args} \
        -no-reboot
}

# ─── Disk Image Mode ─────────────────────────────────────

boot_disk() {
    local disk_img="${SCRIPT_DIR}/_crolaaso.qcow2"

    # Create a disk image if it doesn't exist.
    if [ ! -f "${disk_img}" ]; then
        log_info "Creating disk image..."
        qemu-img create -f qcow2 "${disk_img}" 4G
        log_ok "Disk image created: ${disk_img}"
    fi

    local console_args=""
    local display_args="-nographic"
    if $GRAPHIC; then
        console_args=""
        display_args=""
    else
        console_args="console=ttyS0"
        display_args="-nographic"
    fi

    log_info "Booting QEMU (disk mode)..."
    log_info "  Kernel: ${KERNEL}"
    log_info "  Disk: ${disk_img}"
    log_info "  OVMF: ${OVMF_CODE}"
    log_info "  Memory: ${MEM}, CPUs: ${CPUS}"
    echo ""
    echo "════════════════════════════════════════════"
    echo "  Press Ctrl+A then X to exit QEMU"
    echo "════════════════════════════════════════════"
    echo ""

    qemu-system-x86_64 \
        -bios "${OVMF_CODE}" \
        -drive file="${disk_img}",format=qcow2 \
        -kernel "${KERNEL}" \
        -append "root=/dev/vda rw init=/usr/bin/crolaaso-init ${console_args} loglevel=7" \
        -m "${MEM}" \
        -smp "${CPUS}" \
        -cpu host \
        -enable-kvm \
        ${display_args} \
        -no-reboot \
        -netdev user,id=net0 \
        -device virtio-net-pci,netdev=net0
}

# ─── Main ─────────────────────────────────────────────────

main() {
    echo ""
    echo "═══════════════════════════════════════════════"
    echo "  Crolaaso Linux — QEMU Boot Script"
    echo "═══════════════════════════════════════════════"
    echo ""

    preflight

    if $INITRAMFS_MODE; then
        boot_initramfs
    else
        boot_disk
    fi
}

main
