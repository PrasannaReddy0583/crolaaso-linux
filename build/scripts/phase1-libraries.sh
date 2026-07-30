#!/bin/bash
# build/scripts/phase1-libraries.sh
#
# Phase 1: Build all foundation libraries from source.
# These are dependencies for everything else.
#
# Build order matters — each package may depend on the
# previous ones being installed in STAGING.
#
# Usage: ./build/scripts/phase1-libraries.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/../config.sh"

mkdir -p "${WORK}" "${STAGING}/usr/lib" "${STAGING}/usr/include"

# ═══════════════════════════════════════════════════════════
# 1. zlib — compression library (needed by everything)
# ═══════════════════════════════════════════════════════════
ZLIB_VER="1.3.1"
download "https://github.com/madler/zlib/releases/download/v${ZLIB_VER}/zlib-${ZLIB_VER}.tar.gz"
begin_package "zlib" "${ZLIB_VER}"
rm -rf "${WORK}/zlib-${ZLIB_VER}"
extract "zlib-${ZLIB_VER}.tar.gz"
cd "${WORK}/zlib-${ZLIB_VER}"
./configure --prefix=/usr
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "zlib"

# ═══════════════════════════════════════════════════════════
# 2. bzip2 — compression (needed by tar, Python)
# ═══════════════════════════════════════════════════════════
BZIP2_VER="1.0.8"
download "https://sourceware.org/pub/bzip2/bzip2-${BZIP2_VER}.tar.gz"
begin_package "bzip2" "${BZIP2_VER}"
rm -rf "${WORK}/bzip2-${BZIP2_VER}"
extract "bzip2-${BZIP2_VER}.tar.gz"
cd "${WORK}/bzip2-${BZIP2_VER}"
# bzip2 doesn't use autoconf. Build shared library manually.
make -j${JOBS} -f Makefile-libbz2_so
make -j${JOBS}
make PREFIX="${STAGING}/usr" install
# Install shared library
cp -a libbz2.so* "${STAGING}/usr/lib/"
ln -sf libbz2.so.1.0 "${STAGING}/usr/lib/libbz2.so"
end_package "bzip2"

# ═══════════════════════════════════════════════════════════
# 3. xz — LZMA compression (needed by tar, kmod)
# ═══════════════════════════════════════════════════════════
XZ_VER="5.6.4"
download "https://github.com/tukaani-project/xz/releases/download/v${XZ_VER}/xz-${XZ_VER}.tar.gz"
begin_package "xz" "${XZ_VER}"
rm -rf "${WORK}/xz-${XZ_VER}"
extract "xz-${XZ_VER}.tar.gz"
cd "${WORK}/xz-${XZ_VER}"
./configure --prefix=/usr --disable-static
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "xz"

# ═══════════════════════════════════════════════════════════
# 4. zstd — Zstandard compression (needed by kmod, kernel modules)
# ═══════════════════════════════════════════════════════════
ZSTD_VER="1.5.6"
download "https://github.com/facebook/zstd/releases/download/v${ZSTD_VER}/zstd-${ZSTD_VER}.tar.gz"
begin_package "zstd" "${ZSTD_VER}"
rm -rf "${WORK}/zstd-${ZSTD_VER}"
extract "zstd-${ZSTD_VER}.tar.gz"
cd "${WORK}/zstd-${ZSTD_VER}"
make -j${JOBS} prefix=/usr
make prefix=/usr DESTDIR="${STAGING}" install
end_package "zstd"

# ═══════════════════════════════════════════════════════════
# 5. ncurses — terminal handling (needed by bash, less, htop, nano)
# ═══════════════════════════════════════════════════════════
NCURSES_VER="6.5"
download "https://ftp.gnu.org/gnu/ncurses/ncurses-${NCURSES_VER}.tar.gz"
begin_package "ncurses" "${NCURSES_VER}"
rm -rf "${WORK}/ncurses-${NCURSES_VER}"
extract "ncurses-${NCURSES_VER}.tar.gz"
cd "${WORK}/ncurses-${NCURSES_VER}"
# --without-cxx: GCC 16 concepts header conflicts with NCURSES_BOOL (unsigned char).
# C++ bindings are not needed — we only use the C libraries.
./configure --prefix=/usr \
    --with-shared \
    --without-debug \
    --without-normal \
    --without-cxx \
    --without-cxx-binding \
    --enable-widec \
    --enable-pc-files \
    --with-pkg-config-libdir=/usr/lib/pkgconfig
make -j${JOBS}
make DESTDIR="${STAGING}" install
# Many programs expect -lncurses to link. Create compatibility symlinks.
for lib in ncurses form panel menu; do
    ln -sf "lib${lib}w.so" "${STAGING}/usr/lib/lib${lib}.so"
    ln -sf "${lib}w.pc" "${STAGING}/usr/lib/pkgconfig/${lib}.pc"
done
# Also create libcurses symlink
ln -sf libncursesw.so "${STAGING}/usr/lib/libcurses.so"
end_package "ncurses"

# ═══════════════════════════════════════════════════════════
# 6. readline — line editing (needed by bash)
# ═══════════════════════════════════════════════════════════
READLINE_VER="8.2"
download "https://ftp.gnu.org/gnu/readline/readline-${READLINE_VER}.tar.gz"
begin_package "readline" "${READLINE_VER}"
rm -rf "${WORK}/readline-${READLINE_VER}"
extract "readline-${READLINE_VER}.tar.gz"
cd "${WORK}/readline-${READLINE_VER}"
./configure --prefix=/usr \
    --with-curses \
    --disable-static
make -j${JOBS} SHLIB_LIBS="-lncursesw"
make DESTDIR="${STAGING}" SHLIB_LIBS="-lncursesw" install
end_package "readline"

# ═══════════════════════════════════════════════════════════
# 7. pcre2 — regular expressions (needed by grep)
# ═══════════════════════════════════════════════════════════
PCRE2_VER="10.44"
download "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-${PCRE2_VER}/pcre2-${PCRE2_VER}.tar.gz"
begin_package "pcre2" "${PCRE2_VER}"
rm -rf "${WORK}/pcre2-${PCRE2_VER}"
extract "pcre2-${PCRE2_VER}.tar.gz"
cd "${WORK}/pcre2-${PCRE2_VER}"
./configure --prefix=/usr \
    --enable-unicode \
    --enable-jit \
    --enable-pcre2-16 \
    --enable-pcre2-32 \
    --disable-static
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "pcre2"

# ═══════════════════════════════════════════════════════════
# 8. openssl — cryptography (needed by curl)
# ═══════════════════════════════════════════════════════════
OPENSSL_VER="3.4.1"
download "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VER}/openssl-${OPENSSL_VER}.tar.gz"
begin_package "openssl" "${OPENSSL_VER}"
rm -rf "${WORK}/openssl-${OPENSSL_VER}"
extract "openssl-${OPENSSL_VER}.tar.gz"
cd "${WORK}/openssl-${OPENSSL_VER}"
./Configure --prefix=/usr \
    --openssldir=/etc/ssl \
    --libdir=lib \
    linux-x86_64 \
    shared \
    no-tests
make -j${JOBS}
make DESTDIR="${STAGING}" install_sw install_ssldirs
end_package "openssl"

# ═══════════════════════════════════════════════════════════
# 9. expat — XML parser (needed by dbus)
# ═══════════════════════════════════════════════════════════
EXPAT_VER="2.6.4"
download "https://github.com/libexpat/libexpat/releases/download/R_2_6_4/expat-${EXPAT_VER}.tar.gz"
begin_package "expat" "${EXPAT_VER}"
rm -rf "${WORK}/expat-${EXPAT_VER}"
extract "expat-${EXPAT_VER}.tar.gz"
cd "${WORK}/expat-${EXPAT_VER}"
./configure --prefix=/usr --disable-static
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "expat"

# ═══════════════════════════════════════════════════════════
# 10. libmnl — Netlink library (needed by iproute2)
# ═══════════════════════════════════════════════════════════
LIBMNL_VER="1.0.5"
download "https://netfilter.org/projects/libmnl/files/libmnl-${LIBMNL_VER}.tar.bz2"
begin_package "libmnl" "${LIBMNL_VER}"
rm -rf "${WORK}/libmnl-${LIBMNL_VER}"
cd "${WORK}" && tar xf "${SOURCES}/libmnl-${LIBMNL_VER}.tar.bz2"
cd "${WORK}/libmnl-${LIBMNL_VER}"
./configure --prefix=/usr --disable-static
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "libmnl"

# ═══════════════════════════════════════════════════════════
# 11. elfutils (libelf) — ELF handling (needed by kmod, iproute2)
# ═══════════════════════════════════════════════════════════
ELFUTILS_VER="0.192"
download "https://sourceware.org/elfutils/ftp/${ELFUTILS_VER}/elfutils-${ELFUTILS_VER}.tar.bz2"
begin_package "elfutils" "${ELFUTILS_VER}"
rm -rf "${WORK}/elfutils-${ELFUTILS_VER}"
cd "${WORK}" && tar xf "${SOURCES}/elfutils-${ELFUTILS_VER}.tar.bz2"
cd "${WORK}/elfutils-${ELFUTILS_VER}"
./configure --prefix=/usr \
    --disable-debuginfod \
    --disable-libdebuginfod \
    --disable-static
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "elfutils"

# ═══════════════════════════════════════════════════════════
# 12. libffi — Foreign function interface (needed by glib)
# ═══════════════════════════════════════════════════════════
LIBFFI_VER="3.4.7"
download "https://github.com/libffi/libffi/releases/download/v${LIBFFI_VER}/libffi-${LIBFFI_VER}.tar.gz"
begin_package "libffi" "${LIBFFI_VER}"
rm -rf "${WORK}/libffi-${LIBFFI_VER}"
extract "libffi-${LIBFFI_VER}.tar.gz"
cd "${WORK}/libffi-${LIBFFI_VER}"
./configure --prefix=/usr --disable-static
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "libffi"

# ═══════════════════════════════════════════════════════════
# Summary
# ═══════════════════════════════════════════════════════════
echo ""
echo "═══════════════════════════════════════════════"
echo "  Phase 1 Complete: 12 libraries built"
echo "═══════════════════════════════════════════════"
echo ""
echo "Installed to: ${STAGING}/usr/lib/"
echo ""
ls -la "${STAGING}/usr/lib/"*.so* 2>/dev/null | wc -l
echo " shared libraries built"
echo ""
echo "Next: ./build/scripts/phase2-coreutils.sh"
