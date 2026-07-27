#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# install.sh — Install Crolaaso Linux kernel to the EFI System Partition.
#
# This script:
#   1. Validates the ESP mount and kernel binary
#   2. Creates the ESP directory structure
#   3. Copies the kernel to the ESP
#   4. Registers a UEFI boot entry via efibootmgr
#
# Usage:
#   sudo ./install.sh                          Install with defaults
#   sudo ./install.sh --esp /boot              Custom ESP mount point
#   sudo ./install.sh --disk /dev/nvme0n1      Custom disk
#   sudo ./install.sh --part 1                 Custom ESP partition number
#   sudo ./install.sh --root-uuid <PARTUUID>   Root partition UUID
#   sudo ./install.sh --dry-run                Show what would be done
#
# Prerequisites:
#   - Kernel compiled: kernel/linux-6.15.4/arch/x86/boot/bzImage
#   - ESP mounted (typically at /boot)
#   - efibootmgr installed
#   - Run as root

set -euo pipefail

# ─── Configuration ────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "${SCRIPT_DIR}")"

# Defaults — override with command-line flags.
ESP_MOUNT="/boot"
DISK="/dev/nvme0n1"
PART_NUM="1"
ROOT_UUID=""
DRY_RUN=false
KERNEL_PATH="${PROJECT_ROOT}/kernel/linux-6.15.4/arch/x86/boot/bzImage"
BOOT_LABEL="Crolaaso Linux"
ESP_DIR="EFI/crolaaso"
KERNEL_NAME="vmlinuz.efi"

# ─── Argument Parsing ────────────────────────────────────

while [ $# -gt 0 ]; do
    case "$1" in
        --esp)        ESP_MOUNT="$2"; shift 2 ;;
        --disk)       DISK="$2"; shift 2 ;;
        --part)       PART_NUM="$2"; shift 2 ;;
        --root-uuid)  ROOT_UUID="$2"; shift 2 ;;
        --kernel)     KERNEL_PATH="$2"; shift 2 ;;
        --dry-run)    DRY_RUN=true; shift ;;
        --help|-h)
            echo "Usage: sudo $0 [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --esp PATH        ESP mount point (default: /boot)"
            echo "  --disk DEVICE     Disk device (default: /dev/nvme0n1)"
            echo "  --part NUM        ESP partition number (default: 1)"
            echo "  --root-uuid UUID  Root partition PARTUUID"
            echo "  --kernel PATH     Path to kernel bzImage"
            echo "  --dry-run         Show what would be done"
            echo "  -h, --help        Show this help"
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
log_warn() { printf '\033[33m[WARN]\033[0m  %s\n'   "$1"; }

run_cmd() {
    if $DRY_RUN; then
        echo "  DRY-RUN: $*"
    else
        "$@"
    fi
}

# ─── Preflight Checks ────────────────────────────────────

preflight() {
    log_info "Running preflight checks..."

    # Must be root.
    if [ "$(id -u)" -ne 0 ] && ! $DRY_RUN; then
        log_err "This script must be run as root."
        exit 1
    fi

    # Kernel binary must exist.
    if [ ! -f "${KERNEL_PATH}" ]; then
        log_err "Kernel not found at: ${KERNEL_PATH}"
        log_info "Build it with: cd kernel/linux-6.15.4 && make -j\$(nproc)"
        exit 1
    fi

    # ESP must be mounted.
    if ! mountpoint -q "${ESP_MOUNT}" 2>/dev/null && ! $DRY_RUN; then
        log_warn "ESP not mounted at ${ESP_MOUNT}"
        log_info "Mount it with: mount ${DISK}p${PART_NUM} ${ESP_MOUNT}"
        exit 1
    fi

    # efibootmgr must be installed.
    if ! command -v efibootmgr &>/dev/null; then
        log_err "efibootmgr not found. Install it: pacman -S efibootmgr"
        exit 1
    fi

    # Auto-detect root PARTUUID if not provided.
    if [ -z "${ROOT_UUID}" ]; then
        ROOT_UUID=$(findmnt -n -o PARTUUID / 2>/dev/null || true)
        if [ -z "${ROOT_UUID}" ] && ! $DRY_RUN; then
            log_err "Cannot auto-detect root PARTUUID. Use --root-uuid."
            exit 1
        fi
        if [ -z "${ROOT_UUID}" ]; then
            ROOT_UUID="PLACEHOLDER-RUN-WITHOUT-DRY-RUN"
        fi
        log_info "Auto-detected root PARTUUID: ${ROOT_UUID}"
    fi

    log_ok "Preflight checks passed"
}

# ─── Installation ─────────────────────────────────────────

install_kernel() {
    local dest="${ESP_MOUNT}/${ESP_DIR}"
    local kernel_dest="${dest}/${KERNEL_NAME}"

    log_info "Installing kernel to ESP..."

    # Create directory structure.
    run_cmd mkdir -p "${dest}"

    # Copy kernel binary.
    run_cmd cp "${KERNEL_PATH}" "${kernel_dest}"
    run_cmd chmod 644 "${kernel_dest}"

    # Verify the file landed correctly.
    if ! $DRY_RUN; then
        local kernel_size
        kernel_size=$(stat -c %s "${kernel_dest}" 2>/dev/null || echo "?")
        log_ok "Kernel installed: ${kernel_dest} (${kernel_size} bytes)"
    else
        log_ok "Kernel would be installed to: ${kernel_dest}"
    fi
}

register_boot_entry() {
    local loader="\\${ESP_DIR//\//\\}\\${KERNEL_NAME}"
    local cmdline="root=PARTUUID=${ROOT_UUID} rw quiet init=/usr/bin/crolaaso-init"

    log_info "Registering UEFI boot entry..."
    log_info "  Loader: ${loader}"
    log_info "  Cmdline: ${cmdline}"

    # Check for existing Crolaaso entry and remove it.
    local existing_entry
    existing_entry=$(efibootmgr 2>/dev/null | grep "${BOOT_LABEL}" | head -1 | grep -oP 'Boot\K[0-9A-Fa-f]+' || true)

    if [ -n "${existing_entry}" ]; then
        log_info "Removing existing boot entry: Boot${existing_entry}"
        run_cmd efibootmgr --bootnum "${existing_entry}" --delete-bootnum --quiet
    fi

    # Create new boot entry.
    run_cmd efibootmgr \
        --create \
        --disk "${DISK}" \
        --part "${PART_NUM}" \
        --label "${BOOT_LABEL}" \
        --loader "${loader}" \
        --unicode "${cmdline}" \
        --quiet

    log_ok "Boot entry registered: ${BOOT_LABEL}"
}

verify() {
    log_info "Verifying installation..."

    # Check kernel file.
    local kernel_dest="${ESP_MOUNT}/${ESP_DIR}/${KERNEL_NAME}"
    if [ -f "${kernel_dest}" ]; then
        local size
        size=$(du -h "${kernel_dest}" | cut -f1)
        log_ok "Kernel exists: ${kernel_dest} (${size})"
    else
        log_warn "Kernel not found at: ${kernel_dest}"
    fi

    # Check boot entry.
    if efibootmgr 2>/dev/null | grep -q "${BOOT_LABEL}"; then
        log_ok "Boot entry exists: ${BOOT_LABEL}"
        efibootmgr 2>/dev/null | grep "${BOOT_LABEL}"
    else
        log_warn "Boot entry not found"
    fi

    echo ""
    echo "════════════════════════════════════════════"
    echo "  Crolaaso Linux EFISTUB installation done."
    echo ""
    echo "  Reboot to test. If it fails:"
    echo "    1. Enter UEFI setup (F2/Del at POST)"
    echo "    2. Select '${BOOT_LABEL}' from boot menu"
    echo "    3. If missing, boot Arch and re-run this script"
    echo "════════════════════════════════════════════"
}

# ─── Main ─────────────────────────────────────────────────

main() {
    echo ""
    echo "═══════════════════════════════════════════════"
    echo "  Crolaaso Linux — EFISTUB Boot Installer"
    echo "═══════════════════════════════════════════════"
    echo ""

    preflight
    install_kernel
    if ! $DRY_RUN; then
        register_boot_entry
    else
        log_info "Skipping boot entry registration (dry-run)"
    fi
    verify
}

main
