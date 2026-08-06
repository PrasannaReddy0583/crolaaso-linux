#!/bin/bash
# musl-phase1-libraries.sh — Build all static libraries (.a only).
# These are linked into binaries in later phases.
#
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/musl-common.sh"

log_phase "Phase 1: Core Static Libraries"
ensure_dirs

# ═══════════════════════════════════════════════════════════
# 1. zlib 1.3.1
# ═══════════════════════════════════════════════════════════
ZLIB_VER="1.3.1"
if ! is_built "zlib" "${ZLIB_VER}"; then
    begin_package "zlib" "${ZLIB_VER}"
    download "https://github.com/madler/zlib/releases/download/v${ZLIB_VER}/zlib-${ZLIB_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/zlib-${ZLIB_VER}"
    extract "zlib-${ZLIB_VER}.tar.gz"
    cd "${MUSL_WORK}/zlib-${ZLIB_VER}"

    CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
        ./configure --prefix=/usr --static
    musl_make
    make DESTDIR="${MUSL_STAGING}" install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 2. xz / liblzma 5.6.4
# ═══════════════════════════════════════════════════════════
XZ_VER="5.6.4"
if ! is_built "xz" "${XZ_VER}"; then
    begin_package "xz" "${XZ_VER}"
    download "https://github.com/tukaani-project/xz/releases/download/v${XZ_VER}/xz-${XZ_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/xz-${XZ_VER}"
    extract "xz-${XZ_VER}.tar.xz"
    cd "${MUSL_WORK}/xz-${XZ_VER}"

    musl_configure --disable-doc --disable-lzma-links
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 3. bzip2 1.0.8
# ═══════════════════════════════════════════════════════════
BZIP2_VER="1.0.8"
if ! is_built "bzip2" "${BZIP2_VER}"; then
    begin_package "bzip2" "${BZIP2_VER}"
    download "https://sourceware.org/pub/bzip2/bzip2-${BZIP2_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/bzip2-${BZIP2_VER}"
    extract "bzip2-${BZIP2_VER}.tar.gz"
    cd "${MUSL_WORK}/bzip2-${BZIP2_VER}"

    musl_make CC="${CC}" CFLAGS="${CFLAGS} ${CPPFLAGS}" LDFLAGS="${LDFLAGS}" \
        libbz2.a bzip2 bzip2recover
    install -Dm644 libbz2.a "${MUSL_STAGING}/usr/lib/libbz2.a"
    install -Dm644 bzlib.h "${MUSL_STAGING}/usr/include/bzlib.h"
    install -Dm755 bzip2 "${MUSL_STAGING}/usr/bin/bzip2"
    ln -sf bzip2 "${MUSL_STAGING}/usr/bin/bunzip2"
    ln -sf bzip2 "${MUSL_STAGING}/usr/bin/bzcat"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 4. zstd 1.5.6
# ═══════════════════════════════════════════════════════════
ZSTD_VER="1.5.6"
if ! is_built "zstd" "${ZSTD_VER}"; then
    begin_package "zstd" "${ZSTD_VER}"
    download "https://github.com/facebook/zstd/releases/download/v${ZSTD_VER}/zstd-${ZSTD_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/zstd-${ZSTD_VER}"
    extract "zstd-${ZSTD_VER}.tar.gz"
    cd "${MUSL_WORK}/zstd-${ZSTD_VER}"

    musl_make -C lib CC="${CC}" CFLAGS="${CFLAGS}" libzstd.a
    install -Dm644 lib/libzstd.a "${MUSL_STAGING}/usr/lib/libzstd.a"
    install -Dm644 lib/zstd.h "${MUSL_STAGING}/usr/include/zstd.h"
    install -Dm644 lib/zstd_errors.h "${MUSL_STAGING}/usr/include/zstd_errors.h"
    install -Dm644 lib/zdict.h "${MUSL_STAGING}/usr/include/zdict.h"

    # Build static zstd binary
    musl_make -C programs CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" zstd
    install -Dm755 programs/zstd "${MUSL_STAGING}/usr/bin/zstd"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 5. OpenSSL 3.5.0
# ═══════════════════════════════════════════════════════════
OPENSSL_VER="3.5.0"
if ! is_built "openssl" "${OPENSSL_VER}"; then
    begin_package "openssl" "${OPENSSL_VER}"
    download "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VER}/openssl-${OPENSSL_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/openssl-${OPENSSL_VER}"
    extract "openssl-${OPENSSL_VER}.tar.gz"
    cd "${MUSL_WORK}/openssl-${OPENSSL_VER}"

    CC="${CC}" ./Configure linux-x86_64 \
        --prefix=/usr \
        --openssldir=/etc/ssl \
        no-shared \
        no-dso \
        no-engine \
        no-tests \
        -static \
        -D_GNU_SOURCE \
        -Wno-int-conversion \
        ${CPPFLAGS}
    musl_make
    make DESTDIR="${MUSL_STAGING}" install_sw install_ssldirs
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 6. ncurses 6.5
# ═══════════════════════════════════════════════════════════
NCURSES_VER="6.5"
if ! is_built "ncurses" "${NCURSES_VER}"; then
    begin_package "ncurses" "${NCURSES_VER}"
    download "https://ftp.gnu.org/gnu/ncurses/ncurses-${NCURSES_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/ncurses-${NCURSES_VER}"
    extract "ncurses-${NCURSES_VER}.tar.gz"
    cd "${MUSL_WORK}/ncurses-${NCURSES_VER}"

    CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
    ./configure \
        --prefix=/usr \
        --without-shared \
        --with-normal \
        --without-debug \
        --without-cxx-binding \
        --enable-widec \
        --enable-pc-files \
        --with-pkg-config-libdir=/usr/lib/pkgconfig \
        --without-ada \
        --without-manpages \
        --without-tests
    musl_make
    make DESTDIR="${MUSL_STAGING}" install

    # Create compatibility symlinks (many programs look for -lncurses not -lncursesw)
    for lib in ncurses form panel menu; do
        ln -sf lib${lib}w.a "${MUSL_STAGING}/usr/lib/lib${lib}.a"
        if [ -f "${MUSL_STAGING}/usr/lib/pkgconfig/${lib}w.pc" ]; then
            ln -sf ${lib}w.pc "${MUSL_STAGING}/usr/lib/pkgconfig/${lib}.pc"
        fi
    done
    ln -sf libncursesw.a "${MUSL_STAGING}/usr/lib/libtinfo.a"
    ln -sf ncursesw.pc "${MUSL_STAGING}/usr/lib/pkgconfig/tinfo.pc" 2>/dev/null || true

    # curses.h compatibility — ensure headers actually exist
    # ncurses widec may install to ncursesw/ or flat; handle both
    if [ -d "${MUSL_STAGING}/usr/include/ncursesw" ]; then
        # ncurses installs curses.h (not ncurses.h) into ncursesw/ — create alias
        ln -sf curses.h "${MUSL_STAGING}/usr/include/ncursesw/ncurses.h"
        # Top-level symlinks for packages that include <curses.h> or <ncurses.h>
        ln -sf ncursesw/curses.h "${MUSL_STAGING}/usr/include/curses.h"
        ln -sf ncursesw/ncurses.h "${MUSL_STAGING}/usr/include/ncurses.h"
        ln -sf ncursesw/term.h "${MUSL_STAGING}/usr/include/term.h"
    else
        # Headers installed flat or only in build tree — copy from build
        NCBUILD="${MUSL_WORK}/ncurses-${NCURSES_VER}"
        mkdir -p "${MUSL_STAGING}/usr/include/ncursesw"
        for h in curses.h ncurses.h term.h ncurses_dll.h unctrl.h termcap.h; do
            # Try staging first, then build tree
            if [ -f "${MUSL_STAGING}/usr/include/$h" ] && [ ! -L "${MUSL_STAGING}/usr/include/$h" ]; then
                cp "${MUSL_STAGING}/usr/include/$h" "${MUSL_STAGING}/usr/include/ncursesw/$h" 2>/dev/null || true
            elif [ -f "${NCBUILD}/include/$h" ]; then
                cp "${NCBUILD}/include/$h" "${MUSL_STAGING}/usr/include/$h"
                cp "${NCBUILD}/include/$h" "${MUSL_STAGING}/usr/include/ncursesw/$h"
            fi
        done
        # Copy ncurses_cfg.h if exists
        [ -f "${NCBUILD}/include/ncurses_cfg.h" ] && \
            cp "${NCBUILD}/include/ncurses_cfg.h" "${MUSL_STAGING}/usr/include/" 2>/dev/null || true
    fi

    # Patch NCURSES_BOOL: change 'unsigned char' to '_Bool' so it matches stdbool.h
    for f in "${MUSL_STAGING}/usr/include/curses.h" "${MUSL_STAGING}/usr/include/ncursesw/curses.h"; do
        [ -f "$f" ] && sed -i 's/typedef unsigned char NCURSES_BOOL/typedef _Bool NCURSES_BOOL/' "$f"
    done
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 7. readline 8.2.13
# ═══════════════════════════════════════════════════════════
READLINE_VER="8.2.13"
if ! is_built "readline" "${READLINE_VER}"; then
    begin_package "readline" "${READLINE_VER}"
    download "https://ftp.gnu.org/gnu/readline/readline-${READLINE_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/readline-${READLINE_VER}"
    extract "readline-${READLINE_VER}.tar.gz"
    cd "${MUSL_WORK}/readline-${READLINE_VER}"

    musl_configure \
        --with-curses \
        --without-purify \
        bash_cv_wcwidth_broken=no
    musl_make SHLIB_LIBS="-lncursesw"
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 8. expat 2.7.1
# ═══════════════════════════════════════════════════════════
EXPAT_VER="2.7.1"
if ! is_built "expat" "${EXPAT_VER}"; then
    begin_package "expat" "${EXPAT_VER}"
    download "https://github.com/libexpat/libexpat/releases/download/R_2_7_1/expat-${EXPAT_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/expat-${EXPAT_VER}"
    extract "expat-${EXPAT_VER}.tar.xz"
    cd "${MUSL_WORK}/expat-${EXPAT_VER}"

    musl_configure --without-docbook --without-examples --without-tests
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 9. pcre2 10.45
# ═══════════════════════════════════════════════════════════
PCRE2_VER="10.45"
if ! is_built "pcre2" "${PCRE2_VER}"; then
    begin_package "pcre2" "${PCRE2_VER}"
    download "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-${PCRE2_VER}/pcre2-${PCRE2_VER}.tar.bz2"
    rm -rf "${MUSL_WORK}/pcre2-${PCRE2_VER}"
    extract "pcre2-${PCRE2_VER}.tar.bz2"
    cd "${MUSL_WORK}/pcre2-${PCRE2_VER}"

    musl_configure --enable-jit --enable-unicode
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 10. libcap 2.73
# ═══════════════════════════════════════════════════════════
LIBCAP_VER="2.73"
if ! is_built "libcap" "${LIBCAP_VER}"; then
    begin_package "libcap" "${LIBCAP_VER}"
    download "https://kernel.org/pub/linux/libs/security/linux-privs/libcap2/libcap-${LIBCAP_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/libcap-${LIBCAP_VER}"
    extract "libcap-${LIBCAP_VER}.tar.xz"
    cd "${MUSL_WORK}/libcap-${LIBCAP_VER}"

    musl_make CC="${CC}" BUILD_CC=gcc CFLAGS="${CFLAGS} ${CPPFLAGS}" \
        LDFLAGS="${LDFLAGS}" lib=lib SHARED=no DYNAMIC=no prefix=/usr
    musl_make DESTDIR="${MUSL_STAGING}" lib=lib SHARED=no DYNAMIC=no \
        prefix=/usr RAISE_SETFCAP=no install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 11. libmnl 1.0.5
# ═══════════════════════════════════════════════════════════
LIBMNL_VER="1.0.5"
if ! is_built "libmnl" "${LIBMNL_VER}"; then
    begin_package "libmnl" "${LIBMNL_VER}"
    download "https://netfilter.org/projects/libmnl/files/libmnl-${LIBMNL_VER}.tar.bz2"
    rm -rf "${MUSL_WORK}/libmnl-${LIBMNL_VER}"
    extract "libmnl-${LIBMNL_VER}.tar.bz2"
    cd "${MUSL_WORK}/libmnl-${LIBMNL_VER}"

    musl_configure
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 12. libell 0.72 (Embedded Linux Library — needed by iwd)
# ═══════════════════════════════════════════════════════════
ELL_VER="0.72"
if ! is_built "libell" "${ELL_VER}"; then
    begin_package "libell" "${ELL_VER}"
    download "https://mirrors.edge.kernel.org/pub/linux/libs/ell/ell-${ELL_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/ell-${ELL_VER}"
    extract "ell-${ELL_VER}.tar.xz"
    cd "${MUSL_WORK}/ell-${ELL_VER}"

    musl_configure --enable-glib=no
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 13. libffi 3.4.6
# ═══════════════════════════════════════════════════════════
LIBFFI_VER="3.4.6"
if ! is_built "libffi" "${LIBFFI_VER}"; then
    begin_package "libffi" "${LIBFFI_VER}"
    download "https://github.com/libffi/libffi/releases/download/v${LIBFFI_VER}/libffi-${LIBFFI_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/libffi-${LIBFFI_VER}"
    extract "libffi-${LIBFFI_VER}.tar.gz"
    cd "${MUSL_WORK}/libffi-${LIBFFI_VER}"

    musl_configure --disable-docs
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 14. libmd 1.1.0 (message digest — dependency of libbsd)
# ═══════════════════════════════════════════════════════════
LIBMD_VER="1.1.0"
if ! is_built "libmd" "${LIBMD_VER}"; then
    begin_package "libmd" "${LIBMD_VER}"
    download "https://archive.hadrons.org/software/libmd/libmd-${LIBMD_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/libmd-${LIBMD_VER}"
    extract "libmd-${LIBMD_VER}.tar.xz"
    cd "${MUSL_WORK}/libmd-${LIBMD_VER}"

    musl_configure
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 15. libbsd 0.12.2 (BSD compat — readpassphrase, freezero, strlcpy, etc.)
# ═══════════════════════════════════════════════════════════
LIBBSD_VER="0.12.2"
if ! is_built "libbsd" "${LIBBSD_VER}"; then
    begin_package "libbsd" "${LIBBSD_VER}"
    download "https://archive.hadrons.org/software/libbsd/libbsd-${LIBBSD_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/libbsd-${LIBBSD_VER}"
    extract "libbsd-${LIBBSD_VER}.tar.xz"
    cd "${MUSL_WORK}/libbsd-${LIBBSD_VER}"

    CFLAGS="${CFLAGS} -I${MUSL_STAGING}/usr/include" \
    LDFLAGS="${LDFLAGS} -L${MUSL_STAGING}/usr/lib" \
    musl_configure
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 15. libnl 3.11.0
# ═══════════════════════════════════════════════════════════
LIBNL_VER="3.11.0"
if ! is_built "libnl" "${LIBNL_VER}"; then
    begin_package "libnl" "${LIBNL_VER}"
    download "https://github.com/thom311/libnl/releases/download/libnl${LIBNL_VER//\./_}/libnl-${LIBNL_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/libnl-${LIBNL_VER}"
    extract "libnl-${LIBNL_VER}.tar.gz"
    cd "${MUSL_WORK}/libnl-${LIBNL_VER}"

    musl_configure --disable-cli --disable-pthreads
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 16. libusb 1.0.27
# ═══════════════════════════════════════════════════════════
LIBUSB_VER="1.0.27"
if ! is_built "libusb" "${LIBUSB_VER}"; then
    begin_package "libusb" "${LIBUSB_VER}"
    download "https://github.com/libusb/libusb/releases/download/v${LIBUSB_VER}/libusb-${LIBUSB_VER}.tar.bz2"
    rm -rf "${MUSL_WORK}/libusb-${LIBUSB_VER}"
    extract "libusb-${LIBUSB_VER}.tar.bz2"
    cd "${MUSL_WORK}/libusb-${LIBUSB_VER}"

    musl_configure --disable-udev
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# Done
# ═══════════════════════════════════════════════════════════
echo ""
log_phase "Phase 1 Complete — All Static Libraries Built"
echo "  Staging: ${MUSL_STAGING}"
echo "  Static libs:"
ls -1 "${MUSL_STAGING}/usr/lib/"*.a 2>/dev/null | while read -r f; do
    printf "    %-30s %s\n" "$(basename "$f")" "$(du -h "$f" | cut -f1)"
done
echo ""
echo "  Run next: ./build/scripts/musl-phase2-userspace.sh"
echo ""
