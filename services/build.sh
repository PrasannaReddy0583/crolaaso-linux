#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# build.sh — Compile all service daemons for Crolaaso Linux.
#
# Downloads source tarballs, configures, compiles, and strips
# each daemon into _staging/. Run this ONCE on your Arch dev
# machine before assembling the rootfs.
#
# Usage:
#   ./build.sh           Build all daemons
#   ./build.sh seatd     Build only seatd
#   ./build.sh clean     Remove _sources/ and _staging/
#
# Prerequisites (install on Arch):
#   pacman -S base-devel meson ninja git python expat glib2
#
# All binaries are compiled with the host toolchain (not cross-
# compiled). For real hardware deployment, ensure the host and
# target architectures match (both x86_64).

set -euo pipefail

# ─── Configuration ────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCES="${SCRIPT_DIR}/_sources"
STAGING="${SCRIPT_DIR}/_staging"
JOBS="$(nproc)"

# Source versions — pin to known-good releases.
SEATD_VERSION="0.9.1"
DBUS_VERSION="1.16.2"
PIPEWIRE_VERSION="1.4.3"
WIREPLUMBER_VERSION="0.5.8"
IWD_VERSION="3.5"
CHRONY_VERSION="4.6.1"
BUSYBOX_VERSION="1.37.0"

# Source URLs.
SEATD_URL="https://git.sr.ht/~kennylevinsen/seatd/archive/${SEATD_VERSION}.tar.gz"
DBUS_URL="https://dbus.freedesktop.org/releases/dbus/dbus-${DBUS_VERSION}.tar.xz"
PIPEWIRE_URL="https://gitlab.freedesktop.org/pipewire/pipewire/-/archive/${PIPEWIRE_VERSION}/pipewire-${PIPEWIRE_VERSION}.tar.gz"
WIREPLUMBER_URL="https://gitlab.freedesktop.org/pipewire/wireplumber/-/archive/${WIREPLUMBER_VERSION}/wireplumber-${WIREPLUMBER_VERSION}.tar.gz"
IWD_URL="https://mirrors.edge.kernel.org/pub/linux/network/wireless/iwd-${IWD_VERSION}.tar.xz"
CHRONY_URL="https://chrony-project.org/releases/chrony-${CHRONY_VERSION}.tar.gz"
BUSYBOX_URL="https://busybox.net/downloads/busybox-${BUSYBOX_VERSION}.tar.bz2"

# ─── Helpers ──────────────────────────────────────────────

log_ok()   { printf '\033[32m[OK]\033[0m    %s\n'   "$1"; }
log_info() { printf '\033[34m[INFO]\033[0m  %s\n'   "$1"; }
log_err()  { printf '\033[31m[ERROR]\033[0m %s\n'   "$1" >&2; }

# Download and extract a source tarball.
# Usage: fetch_source <name> <url> <expected_dir>
fetch_source() {
    local name="$1" url="$2" expected_dir="$3"
    local archive="${SOURCES}/$(basename "${url}")"

    if [ -d "${SOURCES}/${expected_dir}" ]; then
        log_info "${name}: source already extracted"
        return 0
    fi

    mkdir -p "${SOURCES}"

    if [ ! -f "${archive}" ]; then
        log_info "${name}: downloading..."
        curl -fSL -o "${archive}" "${url}"
    fi

    log_info "${name}: extracting..."
    tar -xf "${archive}" -C "${SOURCES}"
    log_ok "${name}: source ready"
}

# ─── Build Functions ──────────────────────────────────────
#
# Each function: configure → compile → install to _staging.
# Binaries go to _staging/usr/libexec/ (daemons) or
# _staging/usr/bin/ (tools).

build_seatd() {
    log_info "Building seatd ${SEATD_VERSION}"
    local src="${SOURCES}/seatd-${SEATD_VERSION}"
    fetch_source "seatd" "${SEATD_URL}" "seatd-${SEATD_VERSION}"

    meson setup "${src}/build" "${src}" \
        --prefix=/usr \
        --libexecdir=libexec \
        -Dlibseat-logind=disabled \
        -Dlibseat-seatd=enabled \
        -Dlibseat-builtin=enabled \
        -Dserver=enabled \
        -Dexamples=disabled \
        -Dman-pages=disabled \
        --reconfigure 2>/dev/null || \
    meson setup "${src}/build" "${src}" \
        --prefix=/usr \
        --libexecdir=libexec \
        -Dlibseat-logind=disabled \
        -Dlibseat-seatd=enabled \
        -Dlibseat-builtin=enabled \
        -Dserver=enabled \
        -Dexamples=disabled \
        -Dman-pages=disabled

    ninja -C "${src}/build" -j"${JOBS}"
    DESTDIR="${STAGING}" ninja -C "${src}/build" install
    strip "${STAGING}/usr/libexec/seatd" 2>/dev/null || true
    log_ok "seatd built"
}

build_dbus() {
    log_info "Building dbus ${DBUS_VERSION}"
    local src="${SOURCES}/dbus-${DBUS_VERSION}"
    fetch_source "dbus" "${DBUS_URL}" "dbus-${DBUS_VERSION}"

    meson setup "${src}/build" "${src}" \
        --prefix=/usr \
        --libexecdir=libexec \
        -Dsystemd=disabled \
        -Dapparmor=disabled \
        -Dselinux=disabled \
        -Dx11_autolaunch=disabled \
        -Dqt_help=disabled \
        -Ddoxygen_docs=disabled \
        -Dxml_docs=disabled \
        --reconfigure 2>/dev/null || \
    meson setup "${src}/build" "${src}" \
        --prefix=/usr \
        --libexecdir=libexec \
        -Dsystemd=disabled \
        -Dapparmor=disabled \
        -Dselinux=disabled \
        -Dx11_autolaunch=disabled \
        -Dqt_help=disabled \
        -Ddoxygen_docs=disabled \
        -Dxml_docs=disabled

    ninja -C "${src}/build" -j"${JOBS}"
    DESTDIR="${STAGING}" ninja -C "${src}/build" install
    strip "${STAGING}/usr/libexec/dbus-daemon" 2>/dev/null || true
    log_ok "dbus built"
}

build_pipewire() {
    log_info "Building pipewire ${PIPEWIRE_VERSION}"
    local src="${SOURCES}/pipewire-${PIPEWIRE_VERSION}"
    fetch_source "pipewire" "${PIPEWIRE_URL}" "pipewire-${PIPEWIRE_VERSION}"

    meson setup "${src}/build" "${src}" \
        --prefix=/usr \
        --libexecdir=libexec \
        -Dsession-managers=[] \
        -Ddocs=disabled \
        -Dman=disabled \
        -Dtests=disabled \
        -Dexamples=disabled \
        -Dsystemd=disabled \
        -Dpipewire-jack=disabled \
        -Djack=disabled \
        -Dv4l2=disabled \
        -Dlibcamera=disabled \
        -Dlibcanberra=disabled \
        -Dsdl2=disabled \
        -Droc=disabled \
        -Davahi=disabled \
        -Dflatpak=disabled \
        -Dpw-cat=disabled \
        --reconfigure 2>/dev/null || \
    meson setup "${src}/build" "${src}" \
        --prefix=/usr \
        --libexecdir=libexec \
        -Dsession-managers=[] \
        -Ddocs=disabled \
        -Dman=disabled \
        -Dtests=disabled \
        -Dexamples=disabled \
        -Dsystemd=disabled \
        -Dpipewire-jack=disabled \
        -Djack=disabled \
        -Dv4l2=disabled \
        -Dlibcamera=disabled \
        -Dlibcanberra=disabled \
        -Dsdl2=disabled \
        -Droc=disabled \
        -Davahi=disabled \
        -Dflatpak=disabled \
        -Dpw-cat=disabled

    ninja -C "${src}/build" -j"${JOBS}"
    DESTDIR="${STAGING}" ninja -C "${src}/build" install
    strip "${STAGING}/usr/libexec/pipewire" 2>/dev/null || true
    log_ok "pipewire built"
}

build_wireplumber() {
    log_info "Building wireplumber ${WIREPLUMBER_VERSION}"
    local src="${SOURCES}/wireplumber-${WIREPLUMBER_VERSION}"
    fetch_source "wireplumber" "${WIREPLUMBER_URL}" "wireplumber-${WIREPLUMBER_VERSION}"

    # WirePlumber links against PipeWire. Point pkg-config at
    # our staged PipeWire build.
    export PKG_CONFIG_PATH="${STAGING}/usr/lib/pkgconfig:${PKG_CONFIG_PATH:-}"

    meson setup "${src}/build" "${src}" \
        --prefix=/usr \
        --libexecdir=libexec \
        -Dsystemd=disabled \
        -Ddoc=disabled \
        -Dtests=disabled \
        -Dintrospection=disabled \
        --reconfigure 2>/dev/null || \
    meson setup "${src}/build" "${src}" \
        --prefix=/usr \
        --libexecdir=libexec \
        -Dsystemd=disabled \
        -Ddoc=disabled \
        -Dtests=disabled \
        -Dintrospection=disabled

    ninja -C "${src}/build" -j"${JOBS}"
    DESTDIR="${STAGING}" ninja -C "${src}/build" install
    strip "${STAGING}/usr/libexec/wireplumber" 2>/dev/null || true
    log_ok "wireplumber built"
}

build_iwd() {
    log_info "Building iwd ${IWD_VERSION}"
    local src="${SOURCES}/iwd-${IWD_VERSION}"
    fetch_source "iwd" "${IWD_URL}" "iwd-${IWD_VERSION}"

    cd "${src}"

    # iwd uses autotools. Configure with minimal features.
    if [ ! -f Makefile ]; then
        ./configure \
            --prefix=/usr \
            --libexecdir=/usr/libexec \
            --disable-systemd-service \
            --disable-manual-pages \
            --enable-dbus-policy
    fi

    make -j"${JOBS}"
    make DESTDIR="${STAGING}" install
    strip "${STAGING}/usr/libexec/iwd" 2>/dev/null || true
    cd "${SCRIPT_DIR}"
    log_ok "iwd built"
}

build_chrony() {
    log_info "Building chrony ${CHRONY_VERSION}"
    local src="${SOURCES}/chrony-${CHRONY_VERSION}"
    fetch_source "chrony" "${CHRONY_URL}" "chrony-${CHRONY_VERSION}"

    cd "${src}"

    if [ ! -f Makefile ]; then
        ./configure \
            --prefix=/usr \
            --sbindir=/usr/libexec \
            --without-editline \
            --without-nettle \
            --without-gnutls \
            --without-nss \
            --without-seccomp \
            --disable-cmdmon
    fi

    make -j"${JOBS}"
    make DESTDIR="${STAGING}" install
    strip "${STAGING}/usr/libexec/chronyd" 2>/dev/null || true
    cd "${SCRIPT_DIR}"
    log_ok "chrony built"
}

build_busybox() {
    log_info "Building busybox ${BUSYBOX_VERSION}"
    local src="${SOURCES}/busybox-${BUSYBOX_VERSION}"
    fetch_source "busybox" "${BUSYBOX_URL}" "busybox-${BUSYBOX_VERSION}"

    cd "${src}"

    # Start from default config, then customize.
    if [ ! -f .config ]; then
        make defconfig

        # Enable static linking for a standalone binary.
        sed -i 's/# CONFIG_STATIC is not set/CONFIG_STATIC=y/' .config

        # Disable init applets (we have our own init).
        sed -i 's/CONFIG_INIT=y/# CONFIG_INIT is not set/' .config
        sed -i 's/CONFIG_LINUXRC=y/# CONFIG_LINUXRC is not set/' .config
    fi

    make -j"${JOBS}"
    mkdir -p "${STAGING}/usr/bin"
    cp busybox "${STAGING}/usr/bin/busybox"
    strip "${STAGING}/usr/bin/busybox"
    cd "${SCRIPT_DIR}"
    log_ok "busybox built"
}

# ─── Main ─────────────────────────────────────────────────

main() {
    local target="${1:-all}"

    case "${target}" in
        clean)
            log_info "Removing _sources/ and _staging/"
            rm -rf "${SOURCES}" "${STAGING}"
            log_ok "Clean complete"
            exit 0
            ;;
        all)
            build_seatd
            build_dbus
            build_pipewire
            build_wireplumber
            build_iwd
            build_chrony
            build_busybox
            ;;
        seatd)       build_seatd ;;
        dbus)        build_dbus ;;
        pipewire)    build_pipewire ;;
        wireplumber) build_wireplumber ;;
        iwd)         build_iwd ;;
        chrony)      build_chrony ;;
        busybox)     build_busybox ;;
        *)
            log_err "Unknown target: ${target}"
            echo "Usage: $0 [all|seatd|dbus|pipewire|wireplumber|iwd|chrony|busybox|clean]"
            exit 1
            ;;
    esac

    echo ""
    log_ok "All builds complete. Staging directory:"
    du -sh "${STAGING}" 2>/dev/null || true
    echo ""
    log_info "Run ./rootfs.sh to assemble the final rootfs."
}

main "$@"
