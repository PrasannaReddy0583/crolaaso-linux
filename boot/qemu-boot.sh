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
#   ./qemu-boot.sh --initramfs             Boot as initramfs (fast dev loop)
#   ./qemu-boot.sh --disk                  Build + boot from UEFI disk image
#   ./qemu-boot.sh --disk /path/to/img     Boot existing disk image
#   ./qemu-boot.sh --graphic               Use graphical output
#   ./qemu-boot.sh --mem 4G                Custom memory size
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
ROOTFS="${PROJECT_ROOT}/services/_first-boot-rootfs"
MEM="2G"
CPUS="2"
GRAPHIC=false
INITRAMFS_MODE=false
DISK_MODE=false
DISK_IMAGE=""

# OVMF firmware paths (varies by distro).
# Prefer the .4m.fd variant (4 MB pflash) for modern QEMU.
OVMF_CODE=""
OVMF_VARS=""
for prefix in \
    "/usr/share/edk2/x64" \
    "/usr/share/edk2-ovmf/x64" \
    "/usr/share/OVMF" \
    "/usr/share/qemu"; do
    if [ -f "${prefix}/OVMF_CODE.4m.fd" ]; then
        OVMF_CODE="${prefix}/OVMF_CODE.4m.fd"
        OVMF_VARS="${prefix}/OVMF_VARS.4m.fd"
        break
    elif [ -f "${prefix}/OVMF_CODE.fd" ]; then
        OVMF_CODE="${prefix}/OVMF_CODE.fd"
        OVMF_VARS="${prefix}/OVMF_VARS.fd"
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
        --disk)
            DISK_MODE=true
            # Optional: next arg can be a path to an existing image.
            if [ ${2+x} ] && [ -n "$2" ] && [[ ! "$2" == --* ]]; then
                DISK_IMAGE="$2"
                shift
            fi
            shift
            ;;
        --help|-h)
            echo "Usage: $0 [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --rootfs PATH     Path to rootfs directory"
            echo "  --kernel PATH     Path to kernel bzImage"
            echo "  --mem SIZE        Memory size (default: 2G)"
            echo "  --cpus NUM        CPU count (default: 2)"
            echo "  --graphic         Use graphical output (default: serial)"
            echo "  --initramfs       Boot as initramfs (no disk image)"
            echo "  --disk [PATH]     Boot from UEFI disk image (build if PATH omitted)"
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

    if [ ! -d "${ROOTFS}" ] && $INITRAMFS_MODE; then
        log_err "Rootfs not found: ${ROOTFS}"
        log_info "Build it with: cd services && ./first-boot.sh"
        exit 1
    fi

    if $DISK_MODE && [ -z "${OVMF_CODE}" ]; then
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

# ─── Disk Image Mode (UEFI EFISTUB) ──────────────────────

boot_disk() {
    local disk_img="${DISK_IMAGE}"

    # If no disk image specified, build one.
    if [ -z "${disk_img}" ]; then
        disk_img="${SCRIPT_DIR}/_crolaaso-disk.img"

        if [ ! -f "${disk_img}" ]; then
            log_info "No disk image found — building with disk-image.sh..."
            sudo "${SCRIPT_DIR}/disk-image.sh" \
                --rootfs "${ROOTFS}" \
                --kernel "${KERNEL}" \
                --output "${disk_img}"
        else
            log_ok "Using existing disk image: ${disk_img}"
        fi
    fi

    if [ ! -f "${disk_img}" ]; then
        log_err "Disk image not found: ${disk_img}"
        exit 1
    fi

    # OVMF pflash requires a writable VARS file per VM instance.
    # Copy the template so QEMU can write UEFI variables to it.
    local vars_local="${SCRIPT_DIR}/_OVMF_VARS.fd"
    if [ ! -f "${vars_local}" ]; then
        cp "${OVMF_VARS}" "${vars_local}"
        log_ok "OVMF VARS copied for this VM"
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

    log_info "Booting QEMU (UEFI disk mode)..."
    log_info "  Disk:    ${disk_img}"
    log_info "  OVMF:    ${OVMF_CODE}"
    log_info "  Memory:  ${MEM}, CPUs: ${CPUS}"
    echo ""
    echo "════════════════════════════════════════════"
    echo "  Press Ctrl+A then X to exit QEMU"
    echo "════════════════════════════════════════════"
    echo ""

    # Extract the root PARTUUID from the disk image's partition table.
    # sgdisk prints GUID for partition 2; blkid needs the loop device
    # which we don't want to set up here. Instead, read the fstab we
    # embedded in the image — it has the correct PARTUUID.
    #
    # For QEMU, we use -kernel + -append to pass the kernel command
    # line directly. EFISTUB without efibootmgr NVRAM entries can't
    # receive a cmdline from OVMF. True EFISTUB boot (where the
    # firmware executes the kernel from ESP with stored boot vars)
    # is tested on real hardware via efibootmgr after USB boot.
    #
    # This approach still tests everything important:
    #   - Root filesystem mounted from real disk partition
    #   - /etc/fstab parsing with real PARTUUIDs
    #   - vfat module loading for /boot mount
    #   - Login gate on a persistent rootfs

    # Find root PARTUUID from the embedded fstab.
    local root_partuuid=""
    root_partuuid=$(python3 -c "
import subprocess, re
result = subprocess.run(
    ['sgdisk', '--info=2', '${disk_img}'],
    capture_output=True, text=True)
for line in result.stdout.splitlines():
    m = re.search(r'Partition unique GUID: (.+)', line)
    if m:
        print(m.group(1).strip().lower())
        break
" 2>/dev/null || true)

    local root_arg=""
    if [ -n "${root_partuuid}" ]; then
        root_arg="root=PARTUUID=${root_partuuid}"
        log_ok "Root PARTUUID: ${root_partuuid}"
    else
        # Fallback: use virtio device directly.
        root_arg="root=/dev/vda2"
        log_warn "Could not read PARTUUID — using /dev/vda2"
    fi

    log_info "Booting QEMU (disk mode)..."
    log_info "  Kernel:  ${KERNEL}"
    log_info "  Disk:    ${disk_img}"
    log_info "  Root:    ${root_arg}"
    log_info "  Memory:  ${MEM}, CPUs: ${CPUS}"
    echo ""
    echo "════════════════════════════════════════════"
    echo "  Press Ctrl+A then X to exit QEMU"
    echo "════════════════════════════════════════════"
    echo ""

    # UEFI firmware (pflash) + kernel loaded by QEMU + disk as rootfs.
    # The kernel mounts root from the disk partition, fstab handles
    # /boot (ESP), and the login gate authenticates users.
    qemu-system-x86_64 \
        -drive if=pflash,format=raw,readonly=on,file="${OVMF_CODE}" \
        -drive if=pflash,format=raw,file="${vars_local}" \
        -drive file="${disk_img}",format=raw,if=virtio \
        -kernel "${KERNEL}" \
        -append "${root_arg} rw init=/usr/bin/crolaaso-init ${console_args} loglevel=4" \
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
    elif $DISK_MODE; then
        boot_disk
    else
        # Default: initramfs mode for fastest dev loop.
        boot_initramfs
    fi
}

main
