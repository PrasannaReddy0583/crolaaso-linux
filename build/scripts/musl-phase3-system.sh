#!/bin/bash
# musl-phase3-system.sh — Build system/hardware tools and dbus (all static).
#
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/musl-common.sh"

log_phase "Phase 3: System & Hardware Tools"
ensure_dirs

# Inherit CFLAGS from musl-common.sh, add staging paths
export LDFLAGS="-static -L${MUSL_STAGING}/usr/lib"
export CFLAGS="${CFLAGS} -I${MUSL_STAGING}/usr/include -I${MUSL_STAGING}/usr/include/ncursesw"

# ═══════════════════════════════════════════════════════════
# 1. kmod 33 (modprobe, lsmod, insmod, rmmod)
#    EXCEPTION: kmod refuses --enable-static. Built dynamically
#    against musl. Requires /lib/ld-musl-x86_64.so.1 in rootfs.
# ═══════════════════════════════════════════════════════════
KMOD_VER="33"
if ! is_built "kmod" "${KMOD_VER}"; then
    begin_package "kmod" "${KMOD_VER}"
    download "https://kernel.org/pub/linux/utils/kernel/kmod/kmod-${KMOD_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/kmod-${KMOD_VER}"
    extract "kmod-${KMOD_VER}.tar.xz"
    cd "${MUSL_WORK}/kmod-${KMOD_VER}"

    # Build dynamically — remove -static from LDFLAGS for this package only
    CC="${CC}" \
    CFLAGS="${CFLAGS}" \
    LDFLAGS="-L${MUSL_STAGING}/usr/lib" \
    CPPFLAGS="-I${MUSL_STAGING}/usr/include" \
    PKG_CONFIG_PATH="${MUSL_STAGING}/usr/lib/pkgconfig" \
    ./configure \
        --prefix=/usr \
        --host=x86_64-linux-musl \
        --disable-manpages \
        --with-zlib \
        --with-xz \
        --with-zstd \
        --without-openssl \
        libzstd_CFLAGS="-I${MUSL_STAGING}/usr/include" \
        libzstd_LIBS="-L${MUSL_STAGING}/usr/lib -lzstd" \
        liblzma_CFLAGS="-I${MUSL_STAGING}/usr/include" \
        liblzma_LIBS="-L${MUSL_STAGING}/usr/lib -llzma" \
        zlib_CFLAGS="-I${MUSL_STAGING}/usr/include" \
        zlib_LIBS="-L${MUSL_STAGING}/usr/lib -lz"

    # Fix libtool host paths
    if [ -f libtool ]; then
        sed -i '/^sys_lib_search_path_spec=/c\sys_lib_search_path_spec="'"${MUSL_STAGING}/usr/lib"'"' libtool
        sed -i '/^sys_lib_dlsearch_path_spec=/c\sys_lib_dlsearch_path_spec=""' libtool
    fi

    make -j$(nproc)
    make DESTDIR="${MUSL_STAGING}" install

    # Create standard symlinks
    for tool in modprobe lsmod insmod rmmod depmod modinfo; do
        ln -sf kmod "${MUSL_STAGING}/usr/bin/${tool}"
    done

    # Install musl dynamic linker (needed for kmod at runtime)
    MUSL_DYNLINKER="/usr/lib/musl/lib/ld-musl-x86_64.so.1"
    if [ -f "$MUSL_DYNLINKER" ]; then
        mkdir -p "${MUSL_STAGING}/lib"
        cp "$MUSL_DYNLINKER" "${MUSL_STAGING}/lib/ld-musl-x86_64.so.1"
        # Also install musl libc.so (the dynamic linker IS libc for musl)
        cp "$MUSL_DYNLINKER" "${MUSL_STAGING}/lib/libc.musl-x86_64.so.1" 2>/dev/null || true
    fi

    # Copy shared libs kmod depends on
    for lib in libkmod.so* libz.so* liblzma.so* libzstd.so*; do
        find "${MUSL_STAGING}/usr/lib" -name "$lib" -exec cp {} "${MUSL_STAGING}/usr/lib/" \; 2>/dev/null || true
    done

    log_info "kmod built as DYNAMIC exception (requires musl dynamic linker)"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 2. eudev 3.2.14 (udevd, udevadm — device manager)
# ═══════════════════════════════════════════════════════════
EUDEV_VER="3.2.14"
if ! is_built "eudev" "${EUDEV_VER}"; then
    begin_package "eudev" "${EUDEV_VER}"
    download "https://github.com/eudev-project/eudev/releases/download/v${EUDEV_VER}/eudev-${EUDEV_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/eudev-${EUDEV_VER}"
    extract "eudev-${EUDEV_VER}.tar.gz"
    cd "${MUSL_WORK}/eudev-${EUDEV_VER}"

    musl_configure \
        --disable-manpages \
        --disable-blkid \
        --disable-kmod \
        --disable-introspection \
        --enable-hwdb
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/udevadm" 2>/dev/null || \
    verify_static "${MUSL_STAGING}/usr/sbin/udevd" 2>/dev/null || true
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 3. e2fsprogs 1.47.2 (mkfs.ext4, fsck.ext4, etc.)
# ═══════════════════════════════════════════════════════════
E2FS_VER="1.47.2"
if ! is_built "e2fsprogs" "${E2FS_VER}"; then
    begin_package "e2fsprogs" "${E2FS_VER}"
    download "https://kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v${E2FS_VER}/e2fsprogs-${E2FS_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/e2fsprogs-${E2FS_VER}"
    extract "e2fsprogs-${E2FS_VER}.tar.xz"
    cd "${MUSL_WORK}/e2fsprogs-${E2FS_VER}"

    CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
    ./configure \
        --prefix=/usr \
        --host=x86_64-linux-musl \
        --enable-static \
        --disable-shared \
        --disable-nls \
        --disable-uuidd \
        --disable-fsck \
        --disable-libuuid \
        --disable-libblkid \
        --disable-defrag \
        --disable-fuse2fs \
        --disable-debugfs
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 4. dosfstools 4.2 (mkfs.fat, fsck.fat)
# ═══════════════════════════════════════════════════════════
DOSFST_VER="4.2"
if ! is_built "dosfstools" "${DOSFST_VER}"; then
    begin_package "dosfstools" "${DOSFST_VER}"
    download "https://github.com/dosfstools/dosfstools/releases/download/v${DOSFST_VER}/dosfstools-${DOSFST_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/dosfstools-${DOSFST_VER}"
    extract "dosfstools-${DOSFST_VER}.tar.gz"
    cd "${MUSL_WORK}/dosfstools-${DOSFST_VER}"

    musl_configure --without-udev
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 5. pciutils 3.13.0 (lspci)
# ═══════════════════════════════════════════════════════════
PCIUTILS_VER="3.13.0"
if ! is_built "pciutils" "${PCIUTILS_VER}"; then
    begin_package "pciutils" "${PCIUTILS_VER}"
    download "https://mj.ucw.cz/download/linux/pci/pciutils-${PCIUTILS_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/pciutils-${PCIUTILS_VER}"
    extract "pciutils-${PCIUTILS_VER}.tar.gz"
    cd "${MUSL_WORK}/pciutils-${PCIUTILS_VER}"

    musl_make CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
        SHARED=no ZLIB=no DNS=no HWDB=no LIBKMOD=no
    install -Dm755 lspci "${MUSL_STAGING}/usr/bin/lspci"
    install -Dm755 setpci "${MUSL_STAGING}/usr/bin/setpci"
    verify_static "${MUSL_STAGING}/usr/bin/lspci"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 6. usbutils 018 (lsusb)
# ═══════════════════════════════════════════════════════════
# Skipped: requires libusb-1.0 (not built). Add later if needed.
USBUTILS_VER="018"
if ! is_built "usbutils" "${USBUTILS_VER}"; then
    begin_package "usbutils" "${USBUTILS_VER}"
    download "https://kernel.org/pub/linux/utils/usb/usbutils/usbutils-${USBUTILS_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/usbutils-${USBUTILS_VER}"
    extract "usbutils-${USBUTILS_VER}.tar.xz"
    cd "${MUSL_WORK}/usbutils-${USBUTILS_VER}"

    if command -v meson &>/dev/null; then
        CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
        PKG_CONFIG_PATH="${MUSL_STAGING}/usr/lib/pkgconfig" \
        meson setup _build --prefix=/usr --default-library=static \
            -Dc_link_args="${LDFLAGS}" 2>/dev/null || true
        if [ -d _build ]; then
            ninja -C _build
            DESTDIR="${MUSL_STAGING}" ninja -C _build install
            verify_static "${MUSL_STAGING}/usr/bin/lsusb" 2>/dev/null || true
        fi
    else
        log_warn "meson not found, skipping usbutils"
    fi
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 7. dbus 1.16.2 (needed by iwd for WiFi)
# ═══════════════════════════════════════════════════════════
DBUS_VER="1.16.2"
if ! is_built "dbus" "${DBUS_VER}"; then
    begin_package "dbus" "${DBUS_VER}"
    download "https://dbus.freedesktop.org/releases/dbus/dbus-${DBUS_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/dbus-${DBUS_VER}"
    extract "dbus-${DBUS_VER}.tar.xz"
    cd "${MUSL_WORK}/dbus-${DBUS_VER}"

    CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
    PKG_CONFIG_PATH="${MUSL_STAGING}/usr/lib/pkgconfig" \
    meson setup _build --prefix=/usr --default-library=static \
        -Dsystemd=disabled -Dx11_autolaunch=disabled \
        -Dmodular_tests=disabled \
        -Dsystem_socket=/run/dbus/system_bus_socket \
        -Dsystem_pid_file=/run/dbus/pid
    ninja -C _build
    DESTDIR="${MUSL_STAGING}" ninja -C _build install
    verify_static "${MUSL_STAGING}/usr/bin/dbus-daemon" 2>/dev/null || true
    end_package
fi

# ═══════════════════════════════════════════════════════════
# Done
# ═══════════════════════════════════════════════════════════
echo ""
log_phase "Phase 3 Complete — System Tools Built"
echo "  Static verification:"
for cmd in kmod udevadm lspci dbus-daemon mkfs.ext4 mkfs.fat; do
    bin=$(find "${MUSL_STAGING}/usr/bin" "${MUSL_STAGING}/usr/sbin" -name "$cmd" 2>/dev/null | head -1)
    if [ -n "$bin" ]; then
        verify_static "$bin"
    else
        printf "    ❌ %-15s not found\n" "$cmd"
    fi
done
echo ""
echo "  Run next: ./build/scripts/musl-phase4-networking.sh"
echo ""
