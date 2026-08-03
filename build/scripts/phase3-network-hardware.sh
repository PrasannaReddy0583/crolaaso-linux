#!/bin/bash
# build/scripts/phase3-network-hardware.sh
#
# Phase 3: Build network and hardware tools from source.
# These enable auto hardware detection, network config,
# filesystem creation, and kernel module management.
#
# Depends on Phase 1 + Phase 2 being built and in STAGING.
#
# Usage: ./build/scripts/phase3-network-hardware.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/../config.sh"

mkdir -p "${WORK}"

# Verify Phase 2 completed
if [ ! -f "${STAGING}/usr/bin/bash" ]; then
    log_err "Phase 2 not complete. Run phase2-coreutils.sh first."
    exit 1
fi
log_ok "Phase 2 binaries verified"

# ═══════════════════════════════════════════════════════════
# 1. kmod — modprobe, lsmod, insmod, depmod
#    Kernel module management. Critical for hardware drivers.
# ═══════════════════════════════════════════════════════════
KMOD_VER="34"
download "https://mirrors.edge.kernel.org/pub/linux/utils/kernel/kmod/kmod-${KMOD_VER}.tar.xz"
begin_package "kmod" "${KMOD_VER}"
rm -rf "${WORK}/kmod-${KMOD_VER}"
cd "${WORK}" && tar xf "${SOURCES}/kmod-${KMOD_VER}.tar.xz"
cd "${WORK}/kmod-${KMOD_VER}"
# kmod 33+ uses meson, not autotools
meson setup builddir --prefix=/usr \
    --sysconfdir=/etc \
    -Dxz=enabled \
    -Dzstd=enabled \
    -Dzlib=enabled \
    -Dopenssl=enabled \
    -Dmanpages=false
meson compile -C builddir
DESTDIR="${STAGING}" meson install -C builddir
# Create symlinks that the kernel and init scripts expect
mkdir -p "${STAGING}/usr/sbin"
for tool in modprobe insmod rmmod lsmod depmod modinfo; do
    ln -sf ../bin/kmod "${STAGING}/usr/sbin/${tool}"
done
end_package "kmod"

# ═══════════════════════════════════════════════════════════
# 2. iproute2 — ip, ss, bridge, tc
#    Modern network configuration.
# ═══════════════════════════════════════════════════════════
IPROUTE2_VER="6.12.0"
download "https://mirrors.edge.kernel.org/pub/linux/utils/net/iproute2/iproute2-${IPROUTE2_VER}.tar.xz"
begin_package "iproute2" "${IPROUTE2_VER}"
rm -rf "${WORK}/iproute2-${IPROUTE2_VER}"
cd "${WORK}" && tar xf "${SOURCES}/iproute2-${IPROUTE2_VER}.tar.xz"
cd "${WORK}/iproute2-${IPROUTE2_VER}"
./configure --prefix=/usr
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "iproute2"

# ═══════════════════════════════════════════════════════════
# 3. curl — HTTP/HTTPS client
#    Needed for downloading, package management, NTP fallback.
# ═══════════════════════════════════════════════════════════
CURL_VER="8.12.1"
download "https://curl.se/download/curl-${CURL_VER}.tar.xz"
begin_package "curl" "${CURL_VER}"
rm -rf "${WORK}/curl-${CURL_VER}"
cd "${WORK}" && tar xf "${SOURCES}/curl-${CURL_VER}.tar.xz"
cd "${WORK}/curl-${CURL_VER}"
./configure --prefix=/usr \
    --with-openssl \
    --enable-threaded-resolver \
    --disable-static
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "curl"

# ═══════════════════════════════════════════════════════════
# 4. pciutils — lspci
#    PCI device listing. Useful for debugging hardware.
# ═══════════════════════════════════════════════════════════
PCIUTILS_VER="3.13.0"
download "https://mirrors.edge.kernel.org/pub/software/utils/pciutils/pciutils-${PCIUTILS_VER}.tar.xz"
begin_package "pciutils" "${PCIUTILS_VER}"
rm -rf "${WORK}/pciutils-${PCIUTILS_VER}"
cd "${WORK}" && tar xf "${SOURCES}/pciutils-${PCIUTILS_VER}.tar.xz"
cd "${WORK}/pciutils-${PCIUTILS_VER}"
# pciutils uses plain Makefile, not autoconf
make -j${JOBS} PREFIX=/usr SHARED=yes ZLIB=yes
make PREFIX=/usr SHARED=yes DESTDIR="${STAGING}" install install-lib
end_package "pciutils"

# ═══════════════════════════════════════════════════════════
# 5. usbutils — lsusb
#    USB device listing.
# ═══════════════════════════════════════════════════════════
USBUTILS_VER="018"
download "https://mirrors.edge.kernel.org/pub/linux/utils/usb/usbutils/usbutils-${USBUTILS_VER}.tar.xz"
begin_package "usbutils" "${USBUTILS_VER}"
rm -rf "${WORK}/usbutils-${USBUTILS_VER}"
cd "${WORK}" && tar xf "${SOURCES}/usbutils-${USBUTILS_VER}.tar.xz"
cd "${WORK}/usbutils-${USBUTILS_VER}"
# usbutils uses meson now
meson setup builddir --prefix=/usr
meson compile -C builddir
DESTDIR="${STAGING}" meson install -C builddir
end_package "usbutils"

# ═══════════════════════════════════════════════════════════
# 6. e2fsprogs — mkfs.ext4, fsck.ext4, tune2fs
#    ext4 filesystem tools. Critical for disk management.
# ═══════════════════════════════════════════════════════════
E2FSPROGS_VER="1.47.2"
download "https://mirrors.edge.kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v${E2FSPROGS_VER}/e2fsprogs-${E2FSPROGS_VER}.tar.xz"
begin_package "e2fsprogs" "${E2FSPROGS_VER}"
rm -rf "${WORK}/e2fsprogs-${E2FSPROGS_VER}"
cd "${WORK}" && tar xf "${SOURCES}/e2fsprogs-${E2FSPROGS_VER}.tar.xz"
cd "${WORK}/e2fsprogs-${E2FSPROGS_VER}"
./configure --prefix=/usr \
    --sysconfdir=/etc \
    --enable-elf-shlibs \
    --disable-libblkid \
    --disable-libuuid \
    --disable-uuidd \
    --disable-fsck
make -j${JOBS}
make DESTDIR="${STAGING}" LDCONFIG=true install install-libs
end_package "e2fsprogs"

# ═══════════════════════════════════════════════════════════
# 7. dosfstools — mkfs.fat, fsck.fat
#    FAT32 filesystem tools. Needed for EFI System Partition.
# ═══════════════════════════════════════════════════════════
DOSFSTOOLS_VER="4.2"
download "https://github.com/dosfstools/dosfstools/releases/download/v${DOSFSTOOLS_VER}/dosfstools-${DOSFSTOOLS_VER}.tar.gz"
begin_package "dosfstools" "${DOSFSTOOLS_VER}"
rm -rf "${WORK}/dosfstools-${DOSFSTOOLS_VER}"
extract "dosfstools-${DOSFSTOOLS_VER}.tar.gz"
cd "${WORK}/dosfstools-${DOSFSTOOLS_VER}"
./configure --prefix=/usr \
    --sbindir=/usr/sbin \
    --mandir=/usr/share/man \
    --enable-compat-symlinks
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "dosfstools"

# ═══════════════════════════════════════════════════════════
# 8. eudev — udevd, udevadm
#    Device manager. Auto-detects hardware and loads drivers.
#    This is what makes "works on any x86" possible.
# ═══════════════════════════════════════════════════════════
EUDEV_VER="3.2.14"
download "https://github.com/eudev-project/eudev/releases/download/v${EUDEV_VER}/eudev-${EUDEV_VER}.tar.gz"
begin_package "eudev" "${EUDEV_VER}"
rm -rf "${WORK}/eudev-${EUDEV_VER}"
extract "eudev-${EUDEV_VER}.tar.gz"
cd "${WORK}/eudev-${EUDEV_VER}"
./configure --prefix=/usr \
    --sysconfdir=/etc \
    --with-rootprefix= \
    --with-rootlibdir=/usr/lib \
    --enable-manpages \
    --disable-static \
    --enable-kmod
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "eudev"

# ═══════════════════════════════════════════════════════════
# 9. nano — text editor
# ═══════════════════════════════════════════════════════════
NANO_VER="8.3"
download "https://ftp.gnu.org/gnu/nano/nano-${NANO_VER}.tar.xz"
begin_package "nano" "${NANO_VER}"
rm -rf "${WORK}/nano-${NANO_VER}"
cd "${WORK}" && tar xf "${SOURCES}/nano-${NANO_VER}.tar.xz"
cd "${WORK}/nano-${NANO_VER}"
./configure --prefix=/usr \
    --sysconfdir=/etc \
    --enable-utf8
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "nano"

# ═══════════════════════════════════════════════════════════
# 10. htop — interactive process monitor
# ═══════════════════════════════════════════════════════════
HTOP_VER="3.4.0"
download "https://github.com/htop-dev/htop/releases/download/${HTOP_VER}/htop-${HTOP_VER}.tar.xz"
begin_package "htop" "${HTOP_VER}"
rm -rf "${WORK}/htop-${HTOP_VER}"
cd "${WORK}" && tar xf "${SOURCES}/htop-${HTOP_VER}.tar.xz"
cd "${WORK}/htop-${HTOP_VER}"
./configure --prefix=/usr \
    --sysconfdir=/etc \
    --enable-unicode
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "htop"

# ═══════════════════════════════════════════════════════════
# 11. iputils — ping, traceroute
# ═══════════════════════════════════════════════════════════
IPUTILS_VER="20240905"
download "https://github.com/iputils/iputils/archive/refs/tags/${IPUTILS_VER}.tar.gz"
begin_package "iputils" "${IPUTILS_VER}"
rm -rf "${WORK}/iputils-${IPUTILS_VER}"
extract "${IPUTILS_VER}.tar.gz"
cd "${WORK}/iputils-${IPUTILS_VER}"
# iputils uses meson, but we can build ping manually if meson not available
if command -v meson &>/dev/null; then
    meson setup builddir --prefix=/usr \
        -DBUILD_MANS=false \
        -DUSE_CAP=false \
        -DUSE_IDN=false \
        -DNO_SETCAP_OR_SUID=true
    meson compile -C builddir
    DESTDIR="${STAGING}" meson install -C builddir
else
    # Fallback: compile ping directly
    gcc ${CFLAGS} ${LDFLAGS} -o ping ping/ping.c ping/ping_common.c \
        ping/ping4_linux.c ping/ping6_linux.c \
        -I. -DPACKAGE_NAME=\"iputils\" -DHAVE_LIBCAP \
        -lm -lresolv 2>/dev/null || log_info "ping: meson required, skipping"
    if [ -f ping ]; then
        install -Dm755 ping "${STAGING}/usr/bin/ping"
    fi
fi
end_package "iputils"

# ═══════════════════════════════════════════════════════════
# Summary
# ═══════════════════════════════════════════════════════════
echo ""
echo "═══════════════════════════════════════════════"
echo "  Phase 3 Complete: 11 packages built"
echo "═══════════════════════════════════════════════"
echo ""
echo "Key binaries installed:"
for bin in modprobe lsmod depmod ip ss curl lspci lsusb \
           mkfs.ext4 fsck.ext4 mkfs.fat udevd udevadm \
           nano htop ping; do
    found=0
    for dir in usr/bin usr/sbin sbin bin; do
        if [ -f "${STAGING}/${dir}/${bin}" ]; then
            echo "  ✅ ${bin}"
            found=1
            break
        fi
    done
    [ ${found} -eq 0 ] && echo "  ❌ ${bin}"
done
echo ""
echo "Next: ./build/scripts/phase4-services.sh"
