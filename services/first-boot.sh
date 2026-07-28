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
        login passwd getty sulogin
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

    # ── Staged service daemons ────────────────────────────
    # Copy compiled service daemons and their libraries from
    # _staging/ into the rootfs. If _staging/ doesn't exist
    # (build.sh hasn't been run), skip gracefully.
    STAGING="${SCRIPT_DIR}/_staging"
    if [ -d "${STAGING}/usr" ]; then
        log_info "Installing staged service daemons..."

        # Copy binaries, libraries, and shared objects.
        # Exclude headers, docs, man pages, pkgconfig to save space.
        rsync -a \
            --exclude='include/' \
            --exclude='pkgconfig/' \
            --exclude='cmake/' \
            --exclude='share/doc/' \
            --exclude='share/man/' \
            --exclude='share/xml/' \
            --exclude='*.h' \
            --exclude='*.a' \
            --exclude='*.la' \
            "${STAGING}/usr/" "${OUTPUT}/usr/"

        # Count installed daemons.
        local daemon_count=0
        for daemon in seatd dbus-daemon chronyd pipewire wireplumber iwd; do
            if [ -f "${OUTPUT}/usr/bin/${daemon}" ] || [ -f "${OUTPUT}/usr/libexec/${daemon}" ]; then
                daemon_count=$((daemon_count + 1))
            fi
        done
        log_ok "Staged daemons installed (${daemon_count} daemons)"
    else
        log_info "No staging directory — skipping service daemons"
    fi

    # ── Shared library resolver ───────────────────────────
    # Service daemons are dynamically linked. We must copy
    # every required .so from the host into the rootfs, plus
    # the dynamic linker (ld-linux-x86-64.so.2).
    #
    # This is the same approach used by Buildroot and Yocto
    # for minimal rootfs images.
    log_info "Resolving shared library dependencies..."

    # Collect all ELF executables and .so files in the rootfs.
    local lib_dest="${OUTPUT}/usr/lib"
    local lib64_dest="${OUTPUT}/lib64"
    mkdir -p "${lib_dest}" "${lib64_dest}"

    # Find all needed host libs by scanning all ELF files.
    local all_libs
    all_libs=$(find "${OUTPUT}" \( -name "*.so*" -o -executable \) -type f 2>/dev/null | \
        while read -r elf; do
            ldd "${elf}" 2>/dev/null
        done | \
        grep "=> /" | awk '{print $3}' | sort -u | \
        grep "^/usr/lib\|^/lib" | \
        grep -v "${OUTPUT}" || true)

    local lib_count=0
    for lib in ${all_libs}; do
        local basename
        basename="$(basename "${lib}")"
        # Skip if already in rootfs (from staging).
        if [ ! -f "${lib_dest}/${basename}" ]; then
            cp -L "${lib}" "${lib_dest}/${basename}"
            lib_count=$((lib_count + 1))
        fi
    done

    # Copy the dynamic linker.
    if [ -f /usr/lib64/ld-linux-x86-64.so.2 ]; then
        cp -L /usr/lib64/ld-linux-x86-64.so.2 "${lib64_dest}/"
    elif [ -f /lib64/ld-linux-x86-64.so.2 ]; then
        cp -L /lib64/ld-linux-x86-64.so.2 "${lib64_dest}/"
    fi

    # Ensure lib64 -> /lib64 symlink exists at rootfs root.
    # Some binaries look for /lib64/ld-linux-x86-64.so.2 directly.
    if [ ! -L "${OUTPUT}/lib64" ] && [ ! -d "${OUTPUT}/lib64" ]; then
        ln -sfn lib64 "${OUTPUT}/lib64"
    fi

    log_ok "Shared libraries resolved (${lib_count} host libs copied)"

    # ── NSS modules (dlopen'd at runtime, invisible to ldd) ──
    # Daemons like chronyd and dbus-daemon call getpwnam()/getgrnam()
    # which use glibc's NSS via dlopen(). These .so files are never
    # listed by ldd, so the resolver above won't find them.
    log_info "Copying NSS modules for user/group resolution..."
    local nss_count=0
    for nss_lib in libnss_files.so.2 libnss_dns.so.2 libnss_compat.so.2 libresolv.so.2; do
        local host_lib
        host_lib=$(find /usr/lib /usr/lib64 /lib /lib64 -name "${nss_lib}" -type f 2>/dev/null | head -1)
        if [ -n "${host_lib}" ] && [ ! -f "${lib_dest}/${nss_lib}" ]; then
            cp -L "${host_lib}" "${lib_dest}/${nss_lib}"
            nss_count=$((nss_count + 1))
        fi
    done
    log_ok "NSS modules copied (${nss_count})"

    # nsswitch.conf tells glibc where to look for passwd/group/hosts.
    # Without this, getpwnam() falls back to compat mode which may
    # not work on a minimal system.
    cat > "${OUTPUT}/etc/nsswitch.conf" << 'EOF'
passwd: files
group:  files
shadow: files
hosts:  files dns
EOF
    log_ok "nsswitch.conf created"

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

    # ── D-Bus machine-id ──────────────────────────────────
    # WirePlumber and other D-Bus clients need a stable machine
    # identifier. Without this, they fail with "Unable to load
    # /var/lib/dbus/machine-id". Generate a random one for the
    # rootfs — the installer will regenerate it per-installation.
    mkdir -p "${OUTPUT}/var/lib/dbus"
    if command -v dbus-uuidgen >/dev/null 2>&1; then
        dbus-uuidgen > "${OUTPUT}/etc/machine-id"
    else
        # Fallback: 32 hex chars (128-bit random)
        head -c 16 /dev/urandom | xxd -p > "${OUTPUT}/etc/machine-id"
    fi
    cp "${OUTPUT}/etc/machine-id" "${OUTPUT}/var/lib/dbus/machine-id"
    log_ok "D-Bus machine-id generated"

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
    # D-Bus also needs its generated system.conf from the build.
    if [ -d "${STAGING}/usr/share/dbus-1" ]; then
        cp -rn "${STAGING}/usr/share/dbus-1/"* "${OUTPUT}/usr/share/dbus-1/" 2>/dev/null || true
    fi
    if [ -d "${STAGING}/etc/dbus-1" ]; then
        mkdir -p "${OUTPUT}/etc/dbus-1"
        cp -rn "${STAGING}/etc/dbus-1/"* "${OUTPUT}/etc/dbus-1/" 2>/dev/null || true
    fi
    # ── D-Bus policy for user-space services ────────────────
    # PipeWire and WirePlumber run as 'user' but need to communicate
    # on the system bus. Without this policy, they get "Did not
    # receive a reply" errors.
    cat > "${OUTPUT}/usr/share/dbus-1/system.d/crolaaso-user.conf" << 'DBUS_EOF'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <!-- Allow the 'user' account to send messages on the system bus.
       Required for PipeWire and WirePlumber to function without
       a separate session bus. -->
  <policy user="user">
    <allow send_destination="*"/>
    <allow receive_sender="*"/>
    <allow own_prefix="org.freedesktop"/>
  </policy>
</busconfig>
DBUS_EOF
    log_ok "D-Bus user policy installed"

    # ── PipeWire drop-in: disable session bus and portal ──────
    # Our minimal system has no session bus, RTKit, or XDG portal.
    # Disable D-Bus integration to eliminate all session bus errors.
    # RT priority is set directly via nice() in the module-rt config.
    mkdir -p "${OUTPUT}/usr/share/pipewire/pipewire.conf.d"
    cat > "${OUTPUT}/usr/share/pipewire/pipewire.conf.d/10-crolaaso.conf" << 'PW_EOF'
# Crolaaso Linux — no session bus, no RTKit, no portal.
context.properties = {
    support.dbus = false
}
PW_EOF
    log_ok "PipeWire drop-in config installed"

    # ── WirePlumber drop-in: systemwide session mode ────────
    # Use the built-in 'mixin.systemwide-session' to disable D-Bus
    # dependent features (logind, portal, reserve-device). Also
    # disable Bluetooth since we have no BlueZ SPA plugin.
    mkdir -p "${OUTPUT}/usr/share/wireplumber/wireplumber.conf.d"
    cat > "${OUTPUT}/usr/share/wireplumber/wireplumber.conf.d/10-crolaaso.conf" << 'WP_EOF'
# Crolaaso Linux — systemwide mode, no logind/portal/bluez.
wireplumber.profiles = {
  main = {
    inherits = [ base, mixin.systemwide-session ]
    metadata.sm-settings = required
    metadata.sm-objects = required
    policy.standard = required
    hardware.audio = required
    hardware.bluetooth = disabled
    hardware.video-capture = required
  }
}
WP_EOF
    log_ok "WirePlumber drop-in config installed"

    # ── Report ────────────────────────────────────────────
    echo ""
    echo "═══════════════════════════════════════════════"
    echo "  Crolaaso Linux rootfs assembled"
    echo "═══════════════════════════════════════════════"
    echo ""
    echo "  Size: $(du -sh "${OUTPUT}" | cut -f1)"
    echo ""
    echo "  Core binaries:"
    ls -lh "${OUTPUT}/usr/bin/crolaaso-init"
    ls -lh "${OUTPUT}/usr/bin/crolaaso-procmgr"
    ls -lh "${OUTPUT}/usr/bin/busybox"
    echo ""
    echo "  Service daemons:"
    for daemon in seatd dbus-daemon chronyd pipewire wireplumber iwd; do
        if [ -f "${OUTPUT}/usr/bin/${daemon}" ]; then
            echo "    ✅ ${daemon} ($(du -h "${OUTPUT}/usr/bin/${daemon}" | cut -f1))"
        elif [ -f "${OUTPUT}/usr/libexec/${daemon}" ]; then
            echo "    ✅ ${daemon} ($(du -h "${OUTPUT}/usr/libexec/${daemon}" | cut -f1))"
        else
            echo "    ❌ ${daemon} — not built"
        fi
    done
    echo ""
    echo "  Service configs: $(ls "${OUTPUT}/etc/crolaaso/services/"*.toml 2>/dev/null | wc -l)"
    echo "  Host libs: ${lib_count}"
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

