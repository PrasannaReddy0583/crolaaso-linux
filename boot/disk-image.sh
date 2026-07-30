#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# disk-image.sh — Build a GPT disk image for UEFI boot.
#
# Creates a raw disk image with:
#   Partition 1:  ESP   (FAT32, 128 MB) — kernel as EFI stub
#   Partition 2:  root  (ext4,  ~384 MB) — Crolaaso rootfs
#
# The kernel is copied to /EFI/BOOT/BOOTX64.EFI on the ESP.
# UEFI firmware finds and executes it automatically without
# any bootloader (GRUB, systemd-boot, etc.).
#
# Requires: sgdisk, mkfs.fat, mkfs.ext4, losetup, mount
# Run as root (needs losetup + mount).
#
# Usage:
#   sudo ./disk-image.sh                     # defaults
#   sudo ./disk-image.sh --rootfs /path      # custom rootfs
#   sudo ./disk-image.sh --output disk.img   # custom output

set -euo pipefail

# ─── Configuration ────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "${SCRIPT_DIR}")"

KERNEL="${PROJECT_ROOT}/kernel/linux-6.15.4/arch/x86/boot/bzImage"
ROOTFS="${PROJECT_ROOT}/services/_first-boot-rootfs"
OUTPUT="${SCRIPT_DIR}/_crolaaso-disk.img"
DISK_SIZE_MB=4096

# ─── Argument Parsing ────────────────────────────────────

while [ $# -gt 0 ]; do
    case "$1" in
        --rootfs)     ROOTFS="$2"; shift 2 ;;
        --kernel)     KERNEL="$2"; shift 2 ;;
        --output)     OUTPUT="$2"; shift 2 ;;
        --size)       DISK_SIZE_MB="$2"; shift 2 ;;
        --help|-h)
            echo "Usage: $0 [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --rootfs PATH   Path to rootfs directory (default: services/_first-boot-rootfs)"
            echo "  --kernel PATH   Path to kernel bzImage"
            echo "  --output PATH   Output disk image path"
            echo "  --size MB       Disk size in MB (default: 512)"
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

cleanup() {
    # Unmount and detach loop device on exit (success or failure).
    set +e
    if [ -n "${MOUNT_ESP:-}" ] && mountpoint -q "${MOUNT_ESP}" 2>/dev/null; then
        umount "${MOUNT_ESP}"
    fi
    if [ -n "${MOUNT_ROOT:-}" ] && mountpoint -q "${MOUNT_ROOT}" 2>/dev/null; then
        umount "${MOUNT_ROOT}"
    fi
    if [ -n "${LOOP:-}" ]; then
        losetup -d "${LOOP}" 2>/dev/null
    fi
    if [ -n "${TMPDIR_MOUNT:-}" ]; then
        rm -rf "${TMPDIR_MOUNT}"
    fi
    set -e
}
trap cleanup EXIT

# ─── Preflight ────────────────────────────────────────────

if [ "$(id -u)" -ne 0 ]; then
    log_err "This script must be run as root (needs losetup + mount)."
    log_info "Usage: sudo $0"
    exit 1
fi

for tool in sgdisk mkfs.fat mkfs.ext4 losetup; do
    if ! command -v "${tool}" &>/dev/null; then
        log_err "Missing tool: ${tool}"
        exit 1
    fi
done

if [ ! -f "${KERNEL}" ]; then
    log_err "Kernel not found: ${KERNEL}"
    exit 1
fi

if [ ! -d "${ROOTFS}" ]; then
    log_err "Rootfs not found: ${ROOTFS}"
    log_info "Build it with: cd services && ./first-boot.sh"
    exit 1
fi

echo ""
echo "═══════════════════════════════════════════════"
echo "  Crolaaso Linux — Disk Image Builder"
echo "═══════════════════════════════════════════════"
echo ""
log_info "Kernel:  ${KERNEL}"
log_info "Rootfs:  ${ROOTFS}"
log_info "Output:  ${OUTPUT}"
log_info "Size:    ${DISK_SIZE_MB} MB"
echo ""

# ─── Step 1: Create raw disk image ───────────────────────

log_info "Creating ${DISK_SIZE_MB} MB raw disk image..."
dd if=/dev/zero of="${OUTPUT}" bs=1M count="${DISK_SIZE_MB}" status=none
log_ok "Disk image created"

# ─── Step 2: Partition (GPT) ─────────────────────────────
#
# GPT layout:
#   Partition 1: ESP   (EFI System Partition)  128 MB  FAT32
#   Partition 2: root  (Linux filesystem)      rest    ext4

log_info "Creating GPT partition table..."
sgdisk --clear "${OUTPUT}" >/dev/null
sgdisk --new=1:2048:+128M --typecode=1:ef00 --change-name=1:"ESP"       "${OUTPUT}" >/dev/null
sgdisk --new=2:0:0        --typecode=2:8300 --change-name=2:"Crolaaso"  "${OUTPUT}" >/dev/null
sgdisk --print "${OUTPUT}" 2>/dev/null | grep -E "^\s+[12]"
log_ok "GPT partitioned: ESP (128 MB) + root ($(( DISK_SIZE_MB - 128 - 1 )) MB)"

# ─── Step 3: Attach loop device ──────────────────────────

log_info "Attaching loop device..."
LOOP=$(losetup --find --show --partscan "${OUTPUT}")
log_ok "Loop device: ${LOOP}"

# Wait for partition devices to appear.
sleep 1
PART1="${LOOP}p1"
PART2="${LOOP}p2"

if [ ! -b "${PART1}" ] || [ ! -b "${PART2}" ]; then
    # Retry with partprobe.
    partprobe "${LOOP}" 2>/dev/null || true
    sleep 1
fi

if [ ! -b "${PART1}" ] || [ ! -b "${PART2}" ]; then
    log_err "Partition devices not found: ${PART1}, ${PART2}"
    log_info "Try: modprobe loop && partprobe ${LOOP}"
    exit 1
fi

# ─── Step 4: Format partitions ───────────────────────────

log_info "Formatting ESP as FAT32..."
mkfs.fat -F 32 -n "ESP" "${PART1}" >/dev/null
log_ok "ESP formatted"

log_info "Formatting root as ext4..."
mkfs.ext4 -L "Crolaaso" -q "${PART2}"
log_ok "Root formatted"

# ─── Step 5: Mount partitions ────────────────────────────

TMPDIR_MOUNT=$(mktemp -d)
MOUNT_ROOT="${TMPDIR_MOUNT}/root"
MOUNT_ESP="${TMPDIR_MOUNT}/esp"
mkdir -p "${MOUNT_ROOT}" "${MOUNT_ESP}"

mount "${PART2}" "${MOUNT_ROOT}"
mount "${PART1}" "${MOUNT_ESP}"
log_ok "Partitions mounted"

# ─── Step 6: Copy kernel to ESP ──────────────────────────
#
# UEFI firmware auto-discovers /EFI/BOOT/BOOTX64.EFI as the
# default boot binary. Since our kernel is compiled with
# CONFIG_EFI_STUB=y, it IS the bootloader.

log_info "Installing kernel to ESP..."
mkdir -p "${MOUNT_ESP}/EFI/BOOT"
cp "${KERNEL}" "${MOUNT_ESP}/EFI/BOOT/BOOTX64.EFI"

# Get the root partition UUID for the kernel command line.
ROOT_PARTUUID=$(blkid -s PARTUUID -o value "${PART2}")
log_ok "Kernel installed (root PARTUUID=${ROOT_PARTUUID})"

# ─── Step 7: Write kernel command line ────────────────────
#
# EFISTUB reads its command line from a file or it can be
# passed via UEFI shell / boot manager. For QEMU, we pass
# it via -append. For real hardware, efibootmgr sets it.
#
# We create a startup.nsh script as a fallback that the EFI
# shell can run.

cat > "${MOUNT_ESP}/startup.nsh" << EOF
\\EFI\\BOOT\\BOOTX64.EFI root=PARTUUID=${ROOT_PARTUUID} rootwait rw init=/usr/bin/crolaaso-init console=ttyS0 console=tty0 loglevel=4
EOF
log_ok "EFI startup script written"

# Save the kernel command line for manual efibootmgr registration.
# When dd-ing to USB, EFISTUB has no built-in command line.
# The user must run efibootmgr from their host OS to register
# the boot entry with the correct command line.
echo "root=PARTUUID=${ROOT_PARTUUID} rootwait rw init=/usr/bin/crolaaso-init console=ttyS0 console=tty0 loglevel=4" \
    > "${MOUNT_ESP}/cmdline.txt"
log_ok "Kernel cmdline saved to ESP/cmdline.txt"

# ─── Step 8: Copy rootfs ─────────────────────────────────

log_info "Copying rootfs to root partition..."
cp -a "${ROOTFS}/." "${MOUNT_ROOT}/"

# Write the real fstab with correct PARTUUIDs.
ESP_PARTUUID=$(blkid -s PARTUUID -o value "${PART1}")
cat > "${MOUNT_ROOT}/etc/fstab" << EOF
# Crolaaso Linux — filesystem mount table.
#
# Virtual filesystems (proc, sys, dev, tmp, run) are mounted
# by crolaaso-init directly in mount.rs, NOT from this file.
#
# <device>                                <mount>  <type>  <options>           <dump> <pass>
PARTUUID=${ROOT_PARTUUID}                 /        ext4    rw,relatime         0      1
PARTUUID=${ESP_PARTUUID}                  /boot    vfat    rw,nodev,nosuid,noexec,umask=0077 0 2
EOF
log_ok "Rootfs copied with real fstab (${ROOT_PARTUUID})"

# ─── Step 9: Sync and unmount ─────────────────────────────

log_info "Syncing..."
sync
umount "${MOUNT_ESP}"
MOUNT_ESP=""
umount "${MOUNT_ROOT}"
MOUNT_ROOT=""
losetup -d "${LOOP}"
LOOP=""

# Fix ownership — sudo creates root-owned files, but the user
# needs to read the image without sudo (e.g. for QEMU).
if [ -n "${SUDO_UID:-}" ] && [ -n "${SUDO_GID:-}" ]; then
    chown "${SUDO_UID}:${SUDO_GID}" "${OUTPUT}"
fi
log_ok "Disk image finalized"

# ─── Report ──────────────────────────────────────────────

echo ""
echo "═══════════════════════════════════════════════"
echo "  Disk image ready: ${OUTPUT}"
echo "═══════════════════════════════════════════════"
echo ""
echo "  Size:          $(du -h "${OUTPUT}" | cut -f1)"
echo "  ESP PARTUUID:  ${ESP_PARTUUID}"
echo "  Root PARTUUID: ${ROOT_PARTUUID}"
echo ""
echo "  Boot in QEMU:"
echo "    ./qemu-boot.sh --disk ${OUTPUT}"
echo ""
echo "  Write to USB:"
echo "    sudo dd if=${OUTPUT} of=/dev/sdX bs=4M status=progress"
echo ""
