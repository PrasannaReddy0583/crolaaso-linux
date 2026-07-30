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

    # ── Production system binaries ────────────────────────
    # Real distros (Arch, Debian, Fedora) use proper packages,
    # not BusyBox. We copy the production binaries from the host
    # Arch system. The shared library resolver (below) handles
    # all .so dependencies automatically.
    #
    # Packages and what they provide:
    #   kmod        — modprobe, depmod, insmod, lsmod, rmmod
    #                 (handles .ko.zst, proper dependency resolution)
    #   bash        — /usr/bin/bash (POSIX shell + extensions)
    #   coreutils   — ls, cp, cat, chmod, mkdir, rm, mv, ln, etc.
    #   util-linux  — mount, umount, login, su, dmesg, lsblk, etc.
    #   shadow      — passwd, useradd, groupadd, chpasswd
    #   iproute2    — ip, ss
    #   procps-ng   — ps, top, free, pgrep, pkill, uptime, sysctl
    #   grep        — grep, egrep, fgrep
    #   sed         — sed
    #   gawk        — awk
    #   findutils   — find, xargs
    #   less        — less
    #   file        — file (magic number detection)
    #   kexec-tools — kexec (fast reboot, optional)
    log_info "Installing production system binaries from host..."

    # Helper: copy a host binary if it exists.
    copy_host_binary() {
        local bin_name="$1"
        local src
        # Try standard paths.
        for prefix in /usr/bin /usr/sbin /bin /sbin; do
            if [ -f "${prefix}/${bin_name}" ]; then
                src="${prefix}/${bin_name}"
                break
            fi
        done
        if [ -n "${src:-}" ]; then
            cp -L "${src}" "${OUTPUT}/usr/bin/${bin_name}"
            chmod 755 "${OUTPUT}/usr/bin/${bin_name}"
            return 0
        fi
        return 1
    }

    local prod_count=0
    local prod_missing=""

    # ── kmod (module loading — replaces BusyBox modprobe) ──
    # kmod is a multi-call binary like busybox. The main binary
    # is /usr/bin/kmod, and modprobe/depmod/etc are symlinks to it.
    if copy_host_binary kmod; then
        for kmod_link in modprobe depmod insmod rmmod lsmod modinfo; do
            ln -sf kmod "${OUTPUT}/usr/bin/${kmod_link}"
        done
        prod_count=$((prod_count + 7))
    else
        prod_missing="${prod_missing} kmod"
    fi

    # ── bash (production shell) ────────────────────────────
    if copy_host_binary bash; then
        ln -sf bash "${OUTPUT}/usr/bin/sh"
        prod_count=$((prod_count + 2))
    else
        prod_missing="${prod_missing} bash"
    fi

    # ── GNU coreutils ──────────────────────────────────────
    local coreutils_bins=(
        ls cat echo mkdir rm rmdir cp mv ln
        chmod chown chgrp touch stat
        head tail wc sort uniq tr cut
        tee pwd env printenv id whoami
        date sleep sync true false test
        basename dirname readlink realpath
        uname hostname nproc seq expr
        du df mktemp yes stty dd
        md5sum sha256sum sha512sum
        base64 factor fold comm paste
        install mknod nohup nice
    )
    for bin in "${coreutils_bins[@]}"; do
        if copy_host_binary "${bin}"; then
            prod_count=$((prod_count + 1))
        fi
    done
    # coreutils also provides [ as a binary
    if [ -f /usr/bin/\[ ]; then
        cp -L "/usr/bin/[" "${OUTPUT}/usr/bin/["
        chmod 755 "${OUTPUT}/usr/bin/["
        prod_count=$((prod_count + 1))
    fi

    # ── util-linux (system utilities) ──────────────────────
    local utillinux_bins=(
        mount umount login su
        dmesg lsblk blkid findmnt
        setsid flock getopt
        kill reboot poweroff halt
        hwclock cal column
        nsenter unshare
        more rev
        lscpu lsmem
        agetty sulogin
    )
    for bin in "${utillinux_bins[@]}"; do
        if copy_host_binary "${bin}"; then
            prod_count=$((prod_count + 1))
        fi
    done

    # ── shadow (user management) ───────────────────────────
    local shadow_bins=(
        passwd useradd userdel usermod
        groupadd groupdel groupmod
        chpasswd newgrp chage
    )
    for bin in "${shadow_bins[@]}"; do
        if copy_host_binary "${bin}"; then
            prod_count=$((prod_count + 1))
        fi
    done

    # ── iproute2 (networking) ──────────────────────────────
    for bin in ip ss; do
        if copy_host_binary "${bin}"; then
            prod_count=$((prod_count + 1))
        fi
    done

    # ── procps-ng (process & system info) ──────────────────
    local procps_bins=(
        ps top free pgrep pkill
        uptime w vmstat sysctl
        pmap pidof watch
    )
    for bin in "${procps_bins[@]}"; do
        if copy_host_binary "${bin}"; then
            prod_count=$((prod_count + 1))
        fi
    done

    # ── Text processing (grep, sed, awk) ───────────────────
    for bin in grep egrep fgrep sed awk gawk; do
        if copy_host_binary "${bin}"; then
            prod_count=$((prod_count + 1))
        fi
    done

    # ── Other essential tools ──────────────────────────────
    for bin in less file tar gzip gunzip bzip2 zstd xz vi find xargs diff; do
        if copy_host_binary "${bin}"; then
            prod_count=$((prod_count + 1))
        fi
    done

    # ── ping/traceroute (from iputils) ─────────────────────
    for bin in ping traceroute; do
        if copy_host_binary "${bin}"; then
            prod_count=$((prod_count + 1))
        fi
    done

    log_ok "Production binaries installed (${prod_count} tools)"
    if [ -n "${prod_missing}" ]; then
        log_warn "Not found on host:${prod_missing}"
    fi

    # ── BusyBox (rescue fallback) ─────────────────────────
    # Keep BusyBox as a last-resort rescue shell. It's NOT used
    # for normal operation — all tools above are production-grade.
    # Access via: /usr/bin/busybox sh
    cp "${BUSYBOX}" "${OUTPUT}/usr/bin/busybox"
    chmod 755 "${OUTPUT}/usr/bin/busybox"
    log_ok "BusyBox installed as rescue fallback"

    # Compatibility symlinks — standard FHS layout.
    ln -sfn usr/bin     "${OUTPUT}/bin"
    ln -sfn usr/lib     "${OUTPUT}/lib"
    ln -sfn usr/libexec "${OUTPUT}/sbin"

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

    # ── PAM (Pluggable Authentication Modules) ────────────
    # Production login (util-linux) requires PAM for authentication.
    # Without PAM libs and config, login silently exits.
    #
    # We create a minimal standalone PAM config that doesn't
    # depend on Arch's chain of system-auth → system-local-login
    # includes. Only pam_unix.so is needed for /etc/shadow auth.
    log_info "Installing PAM for login authentication..."

    # PAM libraries (dlopen'd, not visible to ldd).
    mkdir -p "${OUTPUT}/usr/lib/security"
    local pam_count=0

    # Core PAM libraries.
    for pam_lib in libpam.so.0 libpam_misc.so.0; do
        local host_lib
        host_lib=$(find /usr/lib /usr/lib64 /lib /lib64 -name "${pam_lib}" -type f 2>/dev/null | head -1)
        if [ -n "${host_lib}" ] && [ ! -f "${lib_dest}/${pam_lib}" ]; then
            cp -L "${host_lib}" "${lib_dest}/${pam_lib}"
            pam_count=$((pam_count + 1))
        fi
    done

    # PAM modules — only what we actually use.
    # pam_unix: authenticates against /etc/shadow (the core one)
    # pam_permit: unconditional permit (for account/session)
    # pam_deny: unconditional deny (secure fallback)
    # pam_nologin: checks /etc/nologin (blocks non-root login)
    # pam_securetty: restricts root login to secure ttys
    # pam_env: sets environment variables from /etc/environment
    # pam_limits: applies resource limits from /etc/security/limits.conf
    # pam_lastlog2: records last login time
    # pam_faillock: tracks failed login attempts
    # pam_warn: logs PAM warnings to syslog
    for pam_mod in pam_unix.so pam_permit.so pam_deny.so pam_nologin.so \
                   pam_securetty.so pam_env.so pam_limits.so pam_lastlog2.so \
                   pam_faillock.so pam_warn.so pam_motd.so pam_mail.so \
                   pam_keyinit.so pam_loginuid.so pam_namespace.so; do
        local host_mod
        host_mod=$(find /usr/lib/security /usr/lib64/security 2>/dev/null -name "${pam_mod}" -type f | head -1)
        if [ -n "${host_mod:-}" ]; then
            cp -L "${host_mod}" "${OUTPUT}/usr/lib/security/${pam_mod}"
            pam_count=$((pam_count + 1))
        fi
    done

    # Also copy shared libs that PAM modules depend on. These are
    # dlopen'd (invisible to ldd of main binaries), so the shared
    # library resolver above won't find them. Must be listed manually.
    #
    # pam_unix.so needs: libcrypt, libaudit, libcap-ng, libtirpc,
    #   libnsl, libgssapi_krb5, libkrb5, libk5crypto, libcom_err,
    #   libkrb5support, libkeyutils, libresolv
    for pam_dep_lib in libcrypt.so.2 libcrypt.so.1 libaudit.so.1 \
                       libcap-ng.so.0 libtirpc.so.3 libnsl.so.3 \
                       libgssapi_krb5.so.2 libkrb5.so.3 libk5crypto.so.3 \
                       libcom_err.so.2 libkrb5support.so.0 libkeyutils.so.1; do
        local host_dep
        host_dep=$(find /usr/lib /usr/lib64 /lib /lib64 -name "${pam_dep_lib}" -type f 2>/dev/null | head -1)
        if [ -n "${host_dep:-}" ] && [ ! -f "${lib_dest}/${pam_dep_lib}" ]; then
            cp -L "${host_dep}" "${lib_dest}/${pam_dep_lib}"
            pam_count=$((pam_count + 1))
        fi
    done

    # unix_chkpwd: setuid helper that pam_unix.so uses to read
    # /etc/shadow. Without it, pam_unix CANNOT verify passwords
    # and login always fails with "Login incorrect".
    if [ -f /usr/bin/unix_chkpwd ]; then
        cp -L /usr/bin/unix_chkpwd "${OUTPUT}/usr/bin/unix_chkpwd"
        chmod 4755 "${OUTPUT}/usr/bin/unix_chkpwd"
        pam_count=$((pam_count + 1))
    fi
    # unix_chkpwd needs libcap-ng
    for caplib in libcap-ng.so.0; do
        local host_cap
        host_cap=$(find /usr/lib /usr/lib64 /lib /lib64 -name "${caplib}" -type f 2>/dev/null | head -1)
        if [ -n "${host_cap:-}" ] && [ ! -f "${lib_dest}/${caplib}" ]; then
            cp -L "${host_cap}" "${lib_dest}/${caplib}"
        fi
    done

    # PAM config — standalone login config that doesn't depend
    # on Arch's include chain (system-auth → system-local-login).
    mkdir -p "${OUTPUT}/etc/pam.d"

    # /etc/pam.d/login — the main login PAM config
    cat > "${OUTPUT}/etc/pam.d/login" << 'PAMEOF'
#%PAM-1.0
# Crolaaso Linux — PAM config for /bin/login
# Standalone config, no includes to Arch-specific system-auth.

# Authentication: check password against /etc/shadow
auth       requisite    pam_nologin.so
auth       required     pam_unix.so

# Account: verify account is valid and not expired
account    required     pam_unix.so

# Session: set up user session environment
session    required     pam_unix.so

# Password: handle password changes
password   required     pam_unix.so sha512 shadow
PAMEOF

    # /etc/pam.d/other — fallback for any PAM service without
    # its own config. Deny everything for security.
    cat > "${OUTPUT}/etc/pam.d/other" << 'PAMEOF'
#%PAM-1.0
# Default: deny everything not explicitly configured.
auth       required     pam_deny.so
account    required     pam_deny.so
session    required     pam_deny.so
password   required     pam_deny.so
PAMEOF

    # /etc/pam.d/su — needed if su is used
    cat > "${OUTPUT}/etc/pam.d/su" << 'PAMEOF'
#%PAM-1.0
auth       required     pam_unix.so
account    required     pam_unix.so
session    required     pam_unix.so
PAMEOF

    # /etc/pam.d/passwd — needed for password changes
    cat > "${OUTPUT}/etc/pam.d/passwd" << 'PAMEOF'
#%PAM-1.0
password   required     pam_unix.so sha512 shadow
PAMEOF

    # /etc/security directory for PAM module configs
    mkdir -p "${OUTPUT}/etc/security"

    # securetty — list of terminals where root can login.
    # Without this, pam_securetty.so blocks root on all ttys.
    cat > "${OUTPUT}/etc/securetty" << 'SECEOF'
# /dev/console — used by init when spawning login directly
console
# Virtual consoles
tty1
tty2
tty3
tty4
tty5
tty6
tty7
tty8
# Serial consoles
ttyS0
ttyS1
ttyAMA0
# QEMU virtio console
hvc0
# Pseudoterminals (for SSH, screen, tmux)
pts/0
pts/1
pts/2
pts/3
SECEOF
    chmod 600 "${OUTPUT}/etc/securetty"

    log_ok "PAM installed (${pam_count} modules/libs)"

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

    # ── Kernel modules ───────────────────────────────────
    # Install compiled kernel modules (.ko files) into the rootfs.
    # kmod's modprobe handles .ko.zst natively (unlike BusyBox),
    # so we keep modules compressed to save disk space.
    KERNEL_BUILD="${PROJECT_ROOT}/kernel/linux-6.15.4"
    if [ -f "${KERNEL_BUILD}/modules.order" ]; then
        log_info "Installing kernel modules..."
        make -C "${KERNEL_BUILD}" \
            INSTALL_MOD_PATH="${OUTPUT}" \
            INSTALL_MOD_STRIP=1 \
            modules_install 2>&1 | tail -1
        # Remove the build/source symlinks (they point to the host).
        rm -f "${OUTPUT}/lib/modules/"*/build
        rm -f "${OUTPUT}/lib/modules/"*/source

        # Run depmod to generate dependency map files.
        local kver
        kver=$(ls "${OUTPUT}/lib/modules/" | head -1)
        if [ -n "${kver}" ]; then
            depmod -b "${OUTPUT}" "${kver}" 2>/dev/null || true
            local dep_lines
            dep_lines=$(grep -c ':' "${OUTPUT}/lib/modules/${kver}/modules.dep" 2>/dev/null || echo 0)
            log_ok "depmod: ${dep_lines} dependency entries generated"
        fi

        local mod_count
        mod_count=$(find "${OUTPUT}/lib/modules" -name '*.ko*' 2>/dev/null | wc -l)
        log_ok "Kernel modules installed (${mod_count} modules)"
    else
        log_warn "No kernel build found — skipping module install"
    fi

    # ── Hardware firmware ─────────────────────────────────
    # Copy firmware blobs that hardware drivers request via
    # request_firmware(). Without these, drivers load but the
    # hardware doesn't function (no display, no WiFi, no audio).
    #
    # We only copy firmware for the target hardware to keep the
    # rootfs small. Add entries here for other hardware.
    log_info "Copying hardware firmware..."
    mkdir -p "${OUTPUT}/lib/firmware/i915"
    mkdir -p "${OUTPUT}/lib/firmware/intel/sof"
    mkdir -p "${OUTPUT}/lib/firmware/intel/sof-tplg"

    local fw_count=0

    # GPU: Intel i915 (TigerLake)
    for fw in /lib/firmware/i915/tgl_*; do
        if [ -f "${fw}" ]; then
            local dest="${OUTPUT}/lib/firmware/i915/$(basename "${fw}" .zst)"
            if [[ "${fw}" == *.zst ]]; then
                zstd -d -q -f "${fw}" -o "${dest}" 2>/dev/null && fw_count=$((fw_count + 1))
            else
                cp "${fw}" "${dest}" && fw_count=$((fw_count + 1))
            fi
        fi
    done

    # WiFi: Intel iwlwifi (AX201 — QuZ-a0-hr-b0 firmware)
    mkdir -p "${OUTPUT}/lib/firmware"
    for fw in /lib/firmware/iwlwifi-QuZ-a0-hr-b0-*.ucode*; do
        if [ -f "${fw}" ]; then
            local dest="${OUTPUT}/lib/firmware/$(basename "${fw}" .zst)"
            if [[ "${fw}" == *.zst ]]; then
                zstd -d -q -f "${fw}" -o "${dest}" 2>/dev/null && fw_count=$((fw_count + 1))
            else
                cp "${fw}" "${dest}" && fw_count=$((fw_count + 1))
            fi
        fi
    done

    # Audio: Intel SOF (TigerLake)
    for fw in /lib/firmware/intel/sof/sof-tgl*; do
        if [ -f "${fw}" ]; then
            local dest="${OUTPUT}/lib/firmware/intel/sof/$(basename "${fw}" .zst)"
            if [[ "${fw}" == *.zst ]]; then
                zstd -d -q -f "${fw}" -o "${dest}" 2>/dev/null && fw_count=$((fw_count + 1))
            else
                cp "${fw}" "${dest}" && fw_count=$((fw_count + 1))
            fi
        fi
    done
    # SOF topology files (describe audio routes for the hardware)
    for fw in /lib/firmware/intel/sof-tplg/sof-tgl-*; do
        if [ -f "${fw}" ]; then
            local dest="${OUTPUT}/lib/firmware/intel/sof-tplg/$(basename "${fw}" .zst)"
            if [[ "${fw}" == *.zst ]]; then
                zstd -d -q -f "${fw}" -o "${dest}" 2>/dev/null && fw_count=$((fw_count + 1))
            else
                cp "${fw}" "${dest}" && fw_count=$((fw_count + 1))
            fi
        fi
    done
    # SOF HDA generic topology — Tiger Lake with HDA codec uses
    # skl_hda_dsp_generic machine driver which loads sof-hda-generic-*.tplg
    for fw in /lib/firmware/intel/sof-tplg/sof-hda-generic*; do
        if [ -f "${fw}" ]; then
            local dest="${OUTPUT}/lib/firmware/intel/sof-tplg/$(basename "${fw}" .zst)"
            if [[ "${fw}" == *.zst ]]; then
                zstd -d -q -f "${fw}" -o "${dest}" 2>/dev/null && fw_count=$((fw_count + 1))
            else
                cp "${fw}" "${dest}" && fw_count=$((fw_count + 1))
            fi
        fi
    done

    # WiFi: Regulatory database (country-specific channel/frequency rules)
    for reg_fw in /lib/firmware/regulatory.db /lib/firmware/regulatory.db.p7s; do
        if [ -f "${reg_fw}" ]; then
            cp "${reg_fw}" "${OUTPUT}/lib/firmware/"
            fw_count=$((fw_count + 1))
        fi
        # Also check for compressed versions.
        if [ -f "${reg_fw}.zst" ]; then
            zstd -d -q -f "${reg_fw}.zst" -o "${OUTPUT}/lib/firmware/$(basename "${reg_fw}")" 2>/dev/null && fw_count=$((fw_count + 1))
        fi
    done

    log_ok "Hardware firmware installed (${fw_count} files)"

    # ── System utility scripts ───────────────────────────────
    # clear command — simple ANSI escape sequence, safe as script
    cat > "${OUTPUT}/usr/bin/clear" << 'CLEOF'
#!/bin/bash
printf '\033[2J\033[H'
CLEOF
    chmod +x "${OUTPUT}/usr/bin/clear"

    # NOTE: poweroff/reboot from util-linux work with -f flag
    # (calls reboot() syscall directly, bypasses systemd).
    # Proper Rust binaries for graceful poweroff/reboot will
    # be built as part of the system toolkit.

    # ── Shell environment ──────────────────────────────────
    # These files make bash feel "complete" — proper prompt,
    # key bindings, history, colors, terminal support.
    # Without them, bash works but feels raw and broken.
    log_info "Setting up shell environment..."

    # /etc/profile — login shell setup (PATH, umask, profile.d)
    cat > "${OUTPUT}/etc/profile" << 'PROFEOF'
# /etc/profile — Crolaaso Linux login shell setup

append_path() {
    case ":$PATH:" in
        *:"$1":*) ;;
        *) PATH="${PATH:+$PATH:}$1" ;;
    esac
}

append_path '/usr/bin'
append_path '/usr/sbin'
export PATH
unset -f append_path

umask 022

if [ -d /etc/profile.d/ ]; then
    for profile in /etc/profile.d/*.sh; do
        [ -r "$profile" ] && . "$profile"
    done
    unset profile
fi

export EDITOR=nano
export VISUAL=nano
export HISTSIZE=10000
export HISTFILESIZE=20000
export HISTCONTROL=ignoreboth:erasedups
PROFEOF

    # /etc/bash.bashrc — interactive shell setup
    cat > "${OUTPUT}/etc/bash.bashrc" << 'RCEOF'
# /etc/bash.bashrc — Crolaaso Linux interactive shell setup
[[ $- != *i* ]] && return

# Colored prompt: red for root, green for user
if [ "$(id -u)" -eq 0 ]; then
    PS1='\[\033[1;31m\]\u@\h\[\033[0m\]:\[\033[1;34m\]\w\[\033[0m\]# '
else
    PS1='\[\033[1;32m\]\u@\h\[\033[0m\]:\[\033[1;34m\]\w\[\033[0m\]$ '
fi

# Terminal title for GUI terminal emulators
case ${TERM} in
    xterm*|rxvt*|alacritty*|foot*|tmux*|screen*)
        PROMPT_COMMAND='printf "\033]0;%s@%s:%s\007" "${USER}" "${HOSTNAME%%.*}" "${PWD/#$HOME/\~}"'
        ;;
esac

# Color aliases
alias ls='ls --color=auto'
alias ll='ls -lah'
alias la='ls -A'
alias l='ls -CF'
alias grep='grep --color=auto'
alias fgrep='fgrep --color=auto'
alias egrep='egrep --color=auto'

# Safety aliases
alias rm='rm -i'
alias cp='cp -i'
alias mv='mv -i'

shopt -s histappend
shopt -s checkwinsize

if [ -r /usr/share/bash-completion/bash_completion ]; then
    . /usr/share/bash-completion/bash_completion
fi
RCEOF

    # /etc/inputrc — readline key bindings
    cat > "${OUTPUT}/etc/inputrc" << 'INRCEOF'
# /etc/inputrc — Crolaaso Linux readline configuration
set meta-flag on
set input-meta on
set convert-meta off
set output-meta on
set bell-style none
set show-all-if-ambiguous on
set completion-ignore-case on
set colored-stats on
set mark-directories on
set mark-symlinked-directories on

$if mode=emacs
"\e[1~": beginning-of-line
"\e[4~": end-of-line
"\e[7~": beginning-of-line
"\e[8~": end-of-line
"\eOH":  beginning-of-line
"\eOF":  end-of-line
"\e[H":  beginning-of-line
"\e[F":  end-of-line
"\e[3~": delete-char
"\e[2~": quoted-insert
"\e[5~": history-search-backward
"\e[6~": history-search-forward
"\e[1;5C": forward-word
"\e[1;5D": backward-word
"\e[5C":   forward-word
"\e[5D":   backward-word
"\e\e[C":  forward-word
"\e\e[D":  backward-word
"\e[3;5~": kill-word
"\e.": yank-last-arg
$endif
INRCEOF

    # /root/.bashrc — root user shell config
    mkdir -p "${OUTPUT}/root"
    cat > "${OUTPUT}/root/.bashrc" << 'ROOTRCEOF'
# Source system bashrc
[ -f /etc/bash.bashrc ] && . /etc/bash.bashrc
ROOTRCEOF

    # /root/.bash_profile — login shell sources .bashrc
    cat > "${OUTPUT}/root/.bash_profile" << 'ROOTPROFEOF'
# Source .bashrc for login shells too
[ -f ~/.bashrc ] && . ~/.bashrc
ROOTPROFEOF

    # /home/user — same for regular user
    mkdir -p "${OUTPUT}/home/user"
    cp "${OUTPUT}/root/.bashrc" "${OUTPUT}/home/user/.bashrc"
    cp "${OUTPUT}/root/.bash_profile" "${OUTPUT}/home/user/.bash_profile"
    chown -R 1000:1000 "${OUTPUT}/home/user"

    # /etc/profile.d/ — modular login scripts
    mkdir -p "${OUTPUT}/etc/profile.d"

    # Terminfo — terminal capability database. Without this,
    # ncurses apps (less, top, htop) can't control the terminal.
    mkdir -p "${OUTPUT}/usr/share/terminfo/l" \
             "${OUTPUT}/usr/share/terminfo/x" \
             "${OUTPUT}/usr/share/terminfo/v"
    for ti in /usr/share/terminfo/l/linux \
              /usr/share/terminfo/v/vt100 \
              /usr/share/terminfo/x/xterm \
              /usr/share/terminfo/x/xterm-256color; do
        if [ -f "${ti}" ]; then
            cp "${ti}" "${OUTPUT}${ti}"
        fi
    done

    # /etc/os-release — system identification
    cat > "${OUTPUT}/etc/os-release" << 'OSREOF'
NAME="Crolaaso Linux"
ID=crolaaso
VERSION="0.1"
VERSION_ID="0.1"
PRETTY_NAME="Crolaaso Linux 0.1"
HOME_URL="https://crolaaso.dev"
OSREOF

    # /etc/nsswitch.conf — name service switch
    cat > "${OUTPUT}/etc/nsswitch.conf" << 'NSSEOF'
passwd: files
group:  files
shadow: files
hosts:  files dns
NSSEOF

    # /etc/resolv.conf — DNS resolver (Cloudflare + Google)
    cat > "${OUTPUT}/etc/resolv.conf" << 'DNSEOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
DNSEOF

    # Locale — default to UTF-8
    mkdir -p "${OUTPUT}/etc"
    echo "LANG=C.UTF-8" > "${OUTPUT}/etc/locale.conf"

    # Timezone — default to UTC (user changes later)
    ln -sf /usr/share/zoneinfo/UTC "${OUTPUT}/etc/localtime" 2>/dev/null || true
    echo "UTC" > "${OUTPUT}/etc/timezone"

    log_ok "Shell environment configured"

    # ── Missing commands (copy from host) ─────────────────
    # Commands that every production Linux system needs but
    # aren't part of coreutils/util-linux/procps-ng.
    log_info "Copying essential commands..."
    local cmd_count=0
    for cmd in which nano hostname htop lspci lsusb curl; do
        local host_cmd
        host_cmd=$(command -v "${cmd}" 2>/dev/null || true)
        if [ -n "${host_cmd}" ] && [ -f "${host_cmd}" ]; then
            cp -L "${host_cmd}" "${OUTPUT}/usr/bin/${cmd}"
            cmd_count=$((cmd_count + 1))
        fi
    done
    # e2fsprogs tools
    for cmd in mkfs.ext4 e2fsck fsck.ext4 tune2fs; do
        local host_cmd
        host_cmd=$(command -v "${cmd}" 2>/dev/null || true)
        if [ -n "${host_cmd}" ] && [ -f "${host_cmd}" ]; then
            cp -L "${host_cmd}" "${OUTPUT}/usr/bin/${cmd}"
            cmd_count=$((cmd_count + 1))
        fi
    done
    log_ok "Essential commands installed (${cmd_count})"

    # Resolve shared library dependencies for newly added commands.
    # These commands may need libraries not already in the rootfs.
    log_info "Resolving dependencies for new commands..."
    local lib_dest="${OUTPUT}/usr/lib"
    local new_dep_count=0
    for bin in "${OUTPUT}"/usr/bin/nano "${OUTPUT}"/usr/bin/curl \
               "${OUTPUT}"/usr/bin/htop "${OUTPUT}"/usr/bin/lspci \
               "${OUTPUT}"/usr/bin/lsusb "${OUTPUT}"/usr/bin/hostname; do
        [ -f "${bin}" ] || continue
        local needed
        needed=$(ldd "${bin}" 2>/dev/null | grep "=> /" | awk '{print $3}' || true)
        for dep in ${needed}; do
            local dep_name
            dep_name=$(basename "${dep}")
            if [ ! -f "${lib_dest}/${dep_name}" ]; then
                cp -L "${dep}" "${lib_dest}/${dep_name}" 2>/dev/null && \
                    new_dep_count=$((new_dep_count + 1))
            fi
        done
    done
    log_ok "New library dependencies resolved (${new_dep_count})"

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

