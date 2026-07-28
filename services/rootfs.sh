#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# rootfs.sh — Assemble the Crolaaso Linux root filesystem.
#
# Takes compiled binaries from:
#   - init/target/release/crolaaso-init
#   - procmgr/target/release/crolaaso-procmgr
#   - services/_staging/ (service daemons from build.sh)
#
# Plus config files from:
#   - services/configs/
#
# And produces a complete rootfs directory at the specified
# output path (default: _rootfs/).
#
# Usage:
#   ./rootfs.sh                   Assemble to _rootfs/
#   ./rootfs.sh --output /mnt     Assemble to /mnt
#   ./rootfs.sh --dry-run         Show what would be done
#
# After running this, you can:
#   - Boot it in QEMU (as initramfs or disk image)
#   - dd it to a USB stick
#   - rsync it to a real partition

set -euo pipefail

# ─── Configuration ────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "${SCRIPT_DIR}")"
STAGING="${SCRIPT_DIR}/_staging"
CONFIGS="${SCRIPT_DIR}/configs"

# Output directory.
OUTPUT="${1:-${SCRIPT_DIR}/_rootfs}"
if [ "${1:-}" = "--output" ]; then
    OUTPUT="${2:?Missing output path}"
    shift 2
fi

DRY_RUN=false
if [ "${1:-}" = "--dry-run" ]; then
    DRY_RUN=true
fi

# Paths to our custom binaries (statically linked via musl).
INIT_BIN="${PROJECT_ROOT}/init/target/x86_64-unknown-linux-musl/release/crolaaso-init"
PROCMGR_BIN="${PROJECT_ROOT}/procmgr/target/x86_64-unknown-linux-musl/release/crolaaso-procmgr"

# ─── Helpers ──────────────────────────────────────────────

log_ok()   { printf '\033[32m[OK]\033[0m    %s\n'   "$1"; }
log_info() { printf '\033[34m[INFO]\033[0m  %s\n'   "$1"; }
log_err()  { printf '\033[31m[ERROR]\033[0m %s\n'   "$1" >&2; }
log_warn() { printf '\033[33m[WARN]\033[0m  %s\n'   "$1"; }

# Install a file with specific permissions.
# Usage: install_file <src> <dest> <mode>
install_file() {
    local src="$1" dest="$2" mode="$3"
    if $DRY_RUN; then
        echo "  INSTALL ${dest} (mode ${mode})"
        return
    fi
    mkdir -p "$(dirname "${dest}")"
    cp "${src}" "${dest}"
    chmod "${mode}" "${dest}"
}

# Create a directory with specific permissions.
# Usage: make_dir <path> <mode>
make_dir() {
    local path="$1" mode="$2"
    if $DRY_RUN; then
        echo "  MKDIR   ${path} (mode ${mode})"
        return
    fi
    mkdir -p "${path}"
    chmod "${mode}" "${path}"
}

# ─── Preflight Checks ────────────────────────────────────

preflight() {
    local missing=0

    if [ ! -f "${INIT_BIN}" ]; then
        log_warn "Init binary not found at ${INIT_BIN}"
        log_info "Build it with: cd init && cargo build --release"
        missing=1
    fi

    if [ ! -f "${PROCMGR_BIN}" ]; then
        log_warn "Procmgr binary not found at ${PROCMGR_BIN}"
        log_info "Build it with: cd procmgr && cargo build --release"
        missing=1
    fi

    if [ ! -d "${STAGING}/usr" ]; then
        log_warn "Staging directory not found at ${STAGING}"
        log_info "Build service daemons with: cd services && ./build.sh"
        missing=1
    fi

    if [ "${missing}" -eq 1 ] && ! $DRY_RUN; then
        log_err "Missing binaries. Build them first (see above)."
        exit 1
    fi
}

# ─── Assembly ─────────────────────────────────────────────

assemble() {
    log_info "Assembling rootfs at: ${OUTPUT}"

    # ── 1. Directory tree ─────────────────────────────────
    log_info "Creating directory tree..."

    # Standard FHS directories.
    make_dir "${OUTPUT}/usr/bin"      755
    make_dir "${OUTPUT}/usr/lib"      755
    make_dir "${OUTPUT}/usr/libexec"  755
    make_dir "${OUTPUT}/usr/share"    755

    # System configuration.
    make_dir "${OUTPUT}/etc"                 755
    make_dir "${OUTPUT}/etc/crolaaso"        755
    make_dir "${OUTPUT}/etc/crolaaso/services" 755

    # Variable data.
    make_dir "${OUTPUT}/var/log"             755
    make_dir "${OUTPUT}/var/lib/iwd"         700
    make_dir "${OUTPUT}/var/lib/chrony"      755

    # User home.
    make_dir "${OUTPUT}/home/user"           700
    make_dir "${OUTPUT}/root"                700

    # Empty mount points (populated by init at boot).
    make_dir "${OUTPUT}/proc"  555
    make_dir "${OUTPUT}/sys"   555
    make_dir "${OUTPUT}/dev"   755
    make_dir "${OUTPUT}/tmp"   1777
    make_dir "${OUTPUT}/run"   755
    make_dir "${OUTPUT}/boot"  755

    # D-Bus directories.
    make_dir "${OUTPUT}/usr/share/dbus-1/system.d" 755
    make_dir "${OUTPUT}/run/dbus"                  755

    log_ok "Directory tree created"

    # ── 2. Custom binaries ────────────────────────────────
    log_info "Installing Crolaaso binaries..."

    if [ -f "${INIT_BIN}" ]; then
        install_file "${INIT_BIN}" "${OUTPUT}/usr/bin/crolaaso-init" 755
        log_ok "crolaaso-init installed"
    fi

    if [ -f "${PROCMGR_BIN}" ]; then
        install_file "${PROCMGR_BIN}" "${OUTPUT}/usr/bin/crolaaso-procmgr" 755
        log_ok "crolaaso-procmgr installed"
    fi

    # ── 3. Service daemons from staging ───────────────────
    log_info "Installing service daemons..."

    if [ -d "${STAGING}/usr" ]; then
        # Copy all compiled binaries and libraries.
        # Use rsync for efficient, permission-preserving copy.
        if command -v rsync &>/dev/null; then
            rsync -a "${STAGING}/usr/" "${OUTPUT}/usr/"
        else
            cp -a "${STAGING}/usr/"* "${OUTPUT}/usr/"
        fi
        log_ok "Service daemons installed"
    fi

    # ── 4. BusyBox symlinks ───────────────────────────────
    log_info "Creating BusyBox symlinks..."

    if [ -f "${OUTPUT}/usr/bin/busybox" ]; then
        # Core utilities that must exist for a functional system.
        local applets=(
            sh ash ls cat echo mkdir rm cp mv ln
            mount umount grep sed awk head tail
            ps kill sleep date hostname dmesg
            ifconfig route ping ip
            vi less more wc sort uniq tr cut
            chmod chown chgrp id whoami su
            tar gzip gunzip xz
            find xargs tee
            reboot poweroff halt
            true false test
        )

        for applet in "${applets[@]}"; do
            if $DRY_RUN; then
                echo "  SYMLINK ${OUTPUT}/usr/bin/${applet} -> busybox"
            else
                ln -sf busybox "${OUTPUT}/usr/bin/${applet}"
            fi
        done

        # Create /bin -> /usr/bin symlink for compatibility.
        if ! $DRY_RUN; then
            ln -sfn usr/bin "${OUTPUT}/bin"
            ln -sfn usr/lib "${OUTPUT}/lib"
            ln -sfn usr/libexec "${OUTPUT}/sbin"
        fi

        log_ok "BusyBox symlinks created (${#applets[@]} applets)"
    fi

    # ── 5. Service TOML configs ───────────────────────────
    log_info "Installing service configs..."

    for toml_file in "${CONFIGS}/services/"*.toml; do
        if [ -f "${toml_file}" ]; then
            local name
            name="$(basename "${toml_file}")"
            install_file "${toml_file}" "${OUTPUT}/etc/crolaaso/services/${name}" 644
        fi
    done
    log_ok "Service configs installed"

    # ── 6. System configuration files ─────────────────────
    log_info "Installing system configs..."

    install_file "${CONFIGS}/system/system.toml" "${OUTPUT}/etc/crolaaso/system.toml" 644
    install_file "${CONFIGS}/system/passwd"      "${OUTPUT}/etc/passwd"               644
    install_file "${CONFIGS}/system/group"        "${OUTPUT}/etc/group"                644
    install_file "${CONFIGS}/system/shadow"       "${OUTPUT}/etc/shadow"               600
    install_file "${CONFIGS}/system/hostname"     "${OUTPUT}/etc/hostname"             644
    install_file "${CONFIGS}/system/resolv.conf"  "${OUTPUT}/etc/resolv.conf"          644
    install_file "${CONFIGS}/system/fstab"        "${OUTPUT}/etc/fstab"                644
    install_file "${CONFIGS}/system/chrony.conf"  "${OUTPUT}/etc/chrony.conf"          644
    log_ok "System configs installed"

    # ── 7. Kernel module loading config ───────────────────
    log_info "Installing module and sysctl configs..."

    make_dir "${OUTPUT}/etc/modules-load.d" 755
    make_dir "${OUTPUT}/etc/sysctl.d" 755

    for conf_file in "${CONFIGS}/system/modules-load.d/"*.conf; do
        if [ -f "${conf_file}" ]; then
            local name
            name="$(basename "${conf_file}")"
            install_file "${conf_file}" "${OUTPUT}/etc/modules-load.d/${name}" 644
        fi
    done

    for conf_file in "${CONFIGS}/system/sysctl.d/"*.conf; do
        if [ -f "${conf_file}" ]; then
            local name
            name="$(basename "${conf_file}")"
            install_file "${conf_file}" "${OUTPUT}/etc/sysctl.d/${name}" 644
        fi
    done
    log_ok "Module and sysctl configs installed"

    # ── 8. D-Bus configuration ────────────────────────────
    install_file "${CONFIGS}/dbus/system.conf" "${OUTPUT}/usr/share/dbus-1/system.conf" 644
    log_ok "D-Bus config installed"

    # ── 9. Additional BusyBox applets for Phase B ─────────
    # modprobe symlink is needed by modules.rs for loading
    # kernel modules. BusyBox provides a modprobe applet.
    if [ -f "${OUTPUT}/usr/bin/busybox" ]; then
        if ! $DRY_RUN; then
            ln -sf busybox "${OUTPUT}/usr/bin/modprobe"
            ln -sf busybox "${OUTPUT}/usr/bin/insmod"
            ln -sf busybox "${OUTPUT}/usr/bin/rmmod"
            ln -sf busybox "${OUTPUT}/usr/bin/lsmod"
            ln -sf busybox "${OUTPUT}/usr/bin/depmod"
            ln -sf busybox "${OUTPUT}/usr/bin/login"
        fi
        log_ok "Module management symlinks created"
    fi

    # ── 10. Permissions audit ─────────────────────────────
    log_info "Setting final permissions..."

    if ! $DRY_RUN; then
        # /etc/shadow must be root-readable only.
        chmod 600 "${OUTPUT}/etc/shadow"

        # /tmp must have sticky bit.
        chmod 1777 "${OUTPUT}/tmp"

        # iwd credential store must be private.
        chmod 700 "${OUTPUT}/var/lib/iwd"

        # User home must be private.
        chmod 700 "${OUTPUT}/home/user"
        chmod 700 "${OUTPUT}/root"
    fi
    log_ok "Permissions set"
}

# ─── Report ───────────────────────────────────────────────

report() {
    echo ""
    echo "═══════════════════════════════════════════════════"
    echo "  Crolaaso Linux rootfs assembled at: ${OUTPUT}"
    echo "═══════════════════════════════════════════════════"
    echo ""

    if ! $DRY_RUN && [ -d "${OUTPUT}" ]; then
        echo "Size:"
        du -sh "${OUTPUT}"
        echo ""

        echo "Binaries:"
        ls -lh "${OUTPUT}/usr/bin/crolaaso-init"    2>/dev/null || echo "  (missing: crolaaso-init)"
        ls -lh "${OUTPUT}/usr/bin/crolaaso-procmgr" 2>/dev/null || echo "  (missing: crolaaso-procmgr)"
        ls -lh "${OUTPUT}/usr/bin/busybox"          2>/dev/null || echo "  (missing: busybox)"
        echo ""

        echo "Service configs:"
        ls "${OUTPUT}/etc/crolaaso/services/"*.toml 2>/dev/null | wc -l | xargs -I{} echo "  {} service definitions"
        echo ""

        echo "Security:"
        local shadow_mode
        shadow_mode=$(stat -c %a "${OUTPUT}/etc/shadow" 2>/dev/null || echo "???")
        echo "  /etc/shadow mode: ${shadow_mode} (must be 600)"
        echo ""

        echo "Next steps:"
        echo "  1. Set passwords:  openssl passwd -6 'yourpassword'"
        echo "     Edit ${OUTPUT}/etc/shadow with the hash."
        echo "  2. Set fstab UUIDs: blkid /dev/nvme0n1p*"
        echo "     Edit ${OUTPUT}/etc/fstab with real PARTUUIDs."
        echo "  3. Boot in QEMU or install to disk."
    fi
}

# ─── Main ─────────────────────────────────────────────────

main() {
    preflight
    assemble
    report
}

main
