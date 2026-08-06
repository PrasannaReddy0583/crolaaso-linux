#!/bin/bash
# musl-phase2-userspace.sh — Build core userspace binaries (all static).
#
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/musl-common.sh"

log_phase "Phase 2: Core Userspace (Static Binaries)"
ensure_dirs

# Add staging libs/headers to search path for all builds
export LDFLAGS="-static -L${MUSL_STAGING}/usr/lib"
export CFLAGS="${CFLAGS} -I${MUSL_STAGING}/usr/include -I${MUSL_STAGING}/usr/include/ncursesw"

# GCC 16 compat flags for host build tools (mkbuiltins etc.)
# -std=gnu11 is critical: GCC 16 defaults to C23 which removed K&R function defs
export BUILD_CFLAGS="-std=gnu11 -Wno-old-style-definition -Wno-implicit-function-declaration -Wno-implicit-int -Wno-return-mismatch -Wno-int-conversion"

# ═══════════════════════════════════════════════════════════
# 1. bash 5.2.37
# ═══════════════════════════════════════════════════════════
BASH_VER="5.2.37"
if ! is_built "bash" "${BASH_VER}"; then
    begin_package "bash" "${BASH_VER}"
    download "https://ftp.gnu.org/gnu/bash/bash-${BASH_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/bash-${BASH_VER}"
    extract "bash-${BASH_VER}.tar.gz"
    cd "${MUSL_WORK}/bash-${BASH_VER}"

    CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
    CC_FOR_BUILD="gcc ${BUILD_CFLAGS}" \
    ./configure \
        --prefix=/usr \
        --host=x86_64-linux-musl \
        --enable-static-link \
        --without-bash-malloc \
        --disable-nls \
        --with-installed-readline="${MUSL_STAGING}/usr" \
        bash_cv_getenv_redef=no \
        bash_cv_getcwd_malloc=yes
    musl_make CC_FOR_BUILD="gcc ${BUILD_CFLAGS}"
    install -Dm755 bash "${MUSL_STAGING}/usr/bin/bash"
    verify_static "${MUSL_STAGING}/usr/bin/bash"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 2. coreutils 9.6
# ═══════════════════════════════════════════════════════════
COREUTILS_VER="9.6"
if ! is_built "coreutils" "${COREUTILS_VER}"; then
    begin_package "coreutils" "${COREUTILS_VER}"
    download "https://ftp.gnu.org/gnu/coreutils/coreutils-${COREUTILS_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/coreutils-${COREUTILS_VER}"
    extract "coreutils-${COREUTILS_VER}.tar.xz"
    cd "${MUSL_WORK}/coreutils-${COREUTILS_VER}"

    CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
    FORCE_UNSAFE_CONFIGURE=1 \
    ./configure \
        --prefix=/usr \
        --host=x86_64-linux-musl \
        --enable-single-binary=symlinks \
        --enable-no-install-program=stdbuf \
        --disable-nls \
        --without-gmp \
        --without-openssl
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/ls"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 3. util-linux 2.40.4
# ═══════════════════════════════════════════════════════════
UTILLINUX_VER="2.40.4"
if ! is_built "util-linux" "${UTILLINUX_VER}"; then
    begin_package "util-linux" "${UTILLINUX_VER}"
    download "https://kernel.org/pub/linux/utils/util-linux/v2.40/util-linux-${UTILLINUX_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/util-linux-${UTILLINUX_VER}"
    extract "util-linux-${UTILLINUX_VER}.tar.xz"
    cd "${MUSL_WORK}/util-linux-${UTILLINUX_VER}"

    musl_configure \
        --disable-pylibmount \
        --disable-makeinstall-chown \
        --disable-makeinstall-setuid \
        --disable-asciidoc \
        --disable-poman \
        --disable-login \
        --disable-su \
        --disable-sulogin \
        --disable-nologin \
        --disable-chfn-chsh \
        --disable-last \
        --disable-utmpdump \
        --disable-mesg \
        --disable-write \
        --disable-cramfs \
        --disable-bfs \
        --disable-minix \
        --disable-pg \
        --disable-raw \
        --disable-fdformat \
        --disable-lsfd \
        --disable-lslogins \
        --disable-wdctl \
        --disable-setpriv \
        --disable-hardlink \
        --disable-scriptutils \
        --disable-cal \
        --disable-logger \
        --disable-pipesz \
        --disable-waitpid \
        --disable-enosys \
        --disable-irqtop \
        --disable-lsirq \
        --disable-lsns \
        --disable-eject \
        --disable-uuidd \
        --disable-liblastlog2 \
        --without-systemd \
        --without-udev \
        --without-python \
        --without-cap-ng \
        --without-btrfs \
        --without-ncursesw \
        --without-ncurses \
        --without-tinfo \
        --without-slang

    musl_make
    musl_install

    # Verify key binaries
    for b in mount umount lsblk fdisk sfdisk dmesg kill blkid mkswap swapoff hwclock agetty switch_root fsck losetup lscpu; do
        bin=$(find "${MUSL_STAGING}" -name "$b" -not -path "*/work/*" 2>/dev/null | head -1)
        if [ -n "$bin" ]; then
            verify_static "$bin"
        else
            log_warn "util-linux: $b not found"
        fi
    done
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 4. grep 3.11
# ═══════════════════════════════════════════════════════════
GREP_VER="3.11"
if ! is_built "grep" "${GREP_VER}"; then
    begin_package "grep" "${GREP_VER}"
    download "https://ftp.gnu.org/gnu/grep/grep-${GREP_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/grep-${GREP_VER}"
    extract "grep-${GREP_VER}.tar.xz"
    cd "${MUSL_WORK}/grep-${GREP_VER}"

    musl_configure --disable-perl-regexp
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/grep"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 5. sed 4.9
# ═══════════════════════════════════════════════════════════
SED_VER="4.9"
if ! is_built "sed" "${SED_VER}"; then
    begin_package "sed" "${SED_VER}"
    download "https://ftp.gnu.org/gnu/sed/sed-${SED_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/sed-${SED_VER}"
    extract "sed-${SED_VER}.tar.xz"
    cd "${MUSL_WORK}/sed-${SED_VER}"

    musl_configure
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/sed"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 6. gawk 5.3.1
# ═══════════════════════════════════════════════════════════
GAWK_VER="5.3.1"
if ! is_built "gawk" "${GAWK_VER}"; then
    begin_package "gawk" "${GAWK_VER}"
    download "https://ftp.gnu.org/gnu/gawk/gawk-${GAWK_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/gawk-${GAWK_VER}"
    extract "gawk-${GAWK_VER}.tar.xz"
    cd "${MUSL_WORK}/gawk-${GAWK_VER}"

    musl_configure --disable-extensions --disable-mpfr
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/gawk"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 7. findutils 4.10
# ═══════════════════════════════════════════════════════════
FINDUTILS_VER="4.10.0"
if ! is_built "findutils" "${FINDUTILS_VER}"; then
    begin_package "findutils" "${FINDUTILS_VER}"
    download "https://ftp.gnu.org/gnu/findutils/findutils-${FINDUTILS_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/findutils-${FINDUTILS_VER}"
    extract "findutils-${FINDUTILS_VER}.tar.xz"
    cd "${MUSL_WORK}/findutils-${FINDUTILS_VER}"

    musl_configure --localstatedir=/var/lib/locate
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/find"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 8. diffutils 3.10
# ═══════════════════════════════════════════════════════════
DIFFUTILS_VER="3.10"
if ! is_built "diffutils" "${DIFFUTILS_VER}"; then
    begin_package "diffutils" "${DIFFUTILS_VER}"
    download "https://ftp.gnu.org/gnu/diffutils/diffutils-${DIFFUTILS_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/diffutils-${DIFFUTILS_VER}"
    extract "diffutils-${DIFFUTILS_VER}.tar.xz"
    cd "${MUSL_WORK}/diffutils-${DIFFUTILS_VER}"

    musl_configure
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/diff"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 9. file 5.46
# ═══════════════════════════════════════════════════════════
FILE_VER="5.46"
if ! is_built "file" "${FILE_VER}"; then
    begin_package "file" "${FILE_VER}"
    download "https://deb.debian.org/debian/pool/main/f/file/file_5.46.orig.tar.gz"
    rm -rf "${MUSL_WORK}/file-${FILE_VER}"
    # Debian names it file_5.46 not file-5.46
    [ -f "${MUSL_SOURCES}/file_5.46.orig.tar.gz" ] && \
        ln -sf "file_5.46.orig.tar.gz" "${MUSL_SOURCES}/file-${FILE_VER}.tar.gz" 2>/dev/null || true
    extract "file_5.46.orig.tar.gz"
    cd "${MUSL_WORK}/file-${FILE_VER}"

    musl_configure --enable-static=yes
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/file"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 10. less 668
# ═══════════════════════════════════════════════════════════
LESS_VER="668"
if ! is_built "less" "${LESS_VER}"; then
    begin_package "less" "${LESS_VER}"
    download "https://www.greenwoodsoftware.com/less/less-${LESS_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/less-${LESS_VER}"
    extract "less-${LESS_VER}.tar.gz"
    cd "${MUSL_WORK}/less-${LESS_VER}"

    musl_configure
    musl_make
    install -Dm755 less "${MUSL_STAGING}/usr/bin/less"
    install -Dm755 lesskey "${MUSL_STAGING}/usr/bin/lesskey"
    install -Dm755 lessecho "${MUSL_STAGING}/usr/bin/lessecho"
    verify_static "${MUSL_STAGING}/usr/bin/less"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 11. which 2.21
# ═══════════════════════════════════════════════════════════
WHICH_VER="2.21"
if ! is_built "which" "${WHICH_VER}"; then
    begin_package "which" "${WHICH_VER}"
    download "https://ftp.gnu.org/gnu/which/which-${WHICH_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/which-${WHICH_VER}"
    extract "which-${WHICH_VER}.tar.gz"
    cd "${MUSL_WORK}/which-${WHICH_VER}"

    musl_configure
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/which"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 12. shadow 4.17.3 (passwd, useradd, groupadd, login, su)
# ═══════════════════════════════════════════════════════════
SHADOW_VER="4.17.3"
if ! is_built "shadow" "${SHADOW_VER}"; then
    begin_package "shadow" "${SHADOW_VER}"
    download "https://github.com/shadow-maint/shadow/releases/download/${SHADOW_VER}/shadow-${SHADOW_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/shadow-${SHADOW_VER}"
    extract "shadow-${SHADOW_VER}.tar.xz"
    cd "${MUSL_WORK}/shadow-${SHADOW_VER}"

    musl_configure \
        --without-pam \
        --without-selinux \
        --without-audit \
        --without-libcrack \
        --without-acl \
        --without-attr \
        --without-tcb \
        --without-nscd \
        --without-libbsd \
        --disable-subordinate-ids \
        --disable-account-tools-setuid

    # musl has dlopen/dlsym in libc — remove -ldl references
    find . -name Makefile -exec sed -i 's/-ldl//g' {} \;
    # Remove -leconf if present (we don't have it)
    find . -name Makefile -exec sed -i 's/-leconf//g' {} \;

    musl_make
    musl_install

    # Verify key binaries installed
    for b in passwd useradd groupadd chpasswd chage gpasswd; do
        if [ -f "${MUSL_STAGING}/usr/bin/$b" ] || [ -f "${MUSL_STAGING}/usr/sbin/$b" ]; then
            verify_static "$(find "${MUSL_STAGING}" -name "$b" -not -path "*/work/*" | head -1)"
        else
            log_warn "shadow: $b not installed"
        fi
    done
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 13. procps-ng 4.0.5 (ps, top, free, pgrep, pkill)
# ═══════════════════════════════════════════════════════════
PROCPS_VER="4.0.5"
if ! is_built "procps-ng" "${PROCPS_VER}"; then
    begin_package "procps-ng" "${PROCPS_VER}"
    download "https://sourceforge.net/projects/procps-ng/files/Production/procps-ng-${PROCPS_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/procps-ng-${PROCPS_VER}"
    extract "procps-ng-${PROCPS_VER}.tar.xz"
    cd "${MUSL_WORK}/procps-ng-${PROCPS_VER}"

    NCURSES_CFLAGS="-I${MUSL_STAGING}/usr/include -I${MUSL_STAGING}/usr/include/ncursesw" \
    NCURSES_LIBS="-L${MUSL_STAGING}/usr/lib -lncursesw" \
    CFLAGS="${CFLAGS} ${CPPFLAGS} -include stdbool.h" \
    musl_configure \
        --disable-modern-top \
        --with-ncurses \
        --without-systemd \
        --disable-pidof

    # musl has dlopen in libc — remove -ldl
    find . -name Makefile -exec sed -i 's/-ldl//g' {} \;

    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/ps"
    verify_static "${MUSL_STAGING}/usr/bin/top" 2>/dev/null || log_warn "top not found"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 14. psmisc 23.7 (killall, fuser, pstree)
# ═══════════════════════════════════════════════════════════
PSMISC_VER="23.7"
if ! is_built "psmisc" "${PSMISC_VER}"; then
    begin_package "psmisc" "${PSMISC_VER}"
    download "https://sourceforge.net/projects/psmisc/files/psmisc/psmisc-${PSMISC_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/psmisc-${PSMISC_VER}"
    extract "psmisc-${PSMISC_VER}.tar.xz"
    cd "${MUSL_WORK}/psmisc-${PSMISC_VER}"

    CFLAGS="${CFLAGS} -include stdbool.h" musl_configure \
        NCURSES_CFLAGS="-I${MUSL_STAGING}/usr/include -I${MUSL_STAGING}/usr/include/ncursesw" \
        NCURSES_LIBS="-L${MUSL_STAGING}/usr/lib -lncursesw"
    musl_make
    musl_install
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 15. tar 1.35
# ═══════════════════════════════════════════════════════════
TAR_VER="1.35"
if ! is_built "tar" "${TAR_VER}"; then
    begin_package "tar" "${TAR_VER}"
    download "https://ftp.gnu.org/gnu/tar/tar-${TAR_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/tar-${TAR_VER}"
    extract "tar-${TAR_VER}.tar.xz"
    cd "${MUSL_WORK}/tar-${TAR_VER}"

    FORCE_UNSAFE_CONFIGURE=1 musl_configure
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/tar"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 16. gzip 1.14
# ═══════════════════════════════════════════════════════════
GZIP_VER="1.14"
if ! is_built "gzip" "${GZIP_VER}"; then
    begin_package "gzip" "${GZIP_VER}"
    download "https://ftp.gnu.org/gnu/gzip/gzip-${GZIP_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/gzip-${GZIP_VER}"
    extract "gzip-${GZIP_VER}.tar.xz"
    cd "${MUSL_WORK}/gzip-${GZIP_VER}"

    musl_configure
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/gzip"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 17. nano 8.3
# ═══════════════════════════════════════════════════════════
NANO_VER="8.3"
if ! is_built "nano" "${NANO_VER}"; then
    begin_package "nano" "${NANO_VER}"
    download "https://nano-editor.org/dist/v8/nano-${NANO_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/nano-${NANO_VER}"
    extract "nano-${NANO_VER}.tar.xz"
    cd "${MUSL_WORK}/nano-${NANO_VER}"

    musl_configure --disable-browser --disable-speller --disable-extra
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/nano"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 18. htop 3.3.0
# ═══════════════════════════════════════════════════════════
HTOP_VER="3.3.0"
if ! is_built "htop" "${HTOP_VER}"; then
    begin_package "htop" "${HTOP_VER}"
    download "https://github.com/htop-dev/htop/releases/download/${HTOP_VER}/htop-${HTOP_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/htop-${HTOP_VER}"
    extract "htop-${HTOP_VER}.tar.xz"
    cd "${MUSL_WORK}/htop-${HTOP_VER}"

    CFLAGS="${CFLAGS} -include stdbool.h" musl_configure --disable-unicode --enable-static
    musl_make
    install -Dm755 htop "${MUSL_STAGING}/usr/bin/htop"
    verify_static "${MUSL_STAGING}/usr/bin/htop"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 19. OpenDoas 6.8.2 (lightweight sudo replacement)
# ═══════════════════════════════════════════════════════════
DOAS_VER="6.8.2"
if ! is_built "doas" "${DOAS_VER}"; then
    begin_package "doas" "${DOAS_VER}"
    download "https://github.com/Duncaen/OpenDoas/releases/download/v${DOAS_VER}/opendoas-${DOAS_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/opendoas-${DOAS_VER}"
    extract "opendoas-${DOAS_VER}.tar.xz"
    cd "${MUSL_WORK}/opendoas-${DOAS_VER}"

    CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
    ./configure \
        --prefix=/usr \
        --without-pam \
        --with-timestamp
    musl_make
    install -Dm4755 doas "${MUSL_STAGING}/usr/bin/doas"
    install -Dm644 doas.1 "${MUSL_STAGING}/usr/share/man/man1/doas.1" 2>/dev/null || true
    install -Dm644 doas.conf.5 "${MUSL_STAGING}/usr/share/man/man5/doas.conf.5" 2>/dev/null || true
    # Create sudo compatibility alias
    ln -sf doas "${MUSL_STAGING}/usr/bin/sudo"
    verify_static "${MUSL_STAGING}/usr/bin/doas"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 20. patch 2.7.6
# ═══════════════════════════════════════════════════════════
PATCH_VER="2.7.6"
if ! is_built "patch" "${PATCH_VER}"; then
    begin_package "patch" "${PATCH_VER}"
    download "https://ftp.gnu.org/gnu/patch/patch-${PATCH_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/patch-${PATCH_VER}"
    extract "patch-${PATCH_VER}.tar.xz"
    cd "${MUSL_WORK}/patch-${PATCH_VER}"

    musl_configure
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/patch"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# Done
# ═══════════════════════════════════════════════════════════
echo ""
log_phase "Phase 2 Complete — Core Userspace Built"
echo "  Static verification:"
for cmd in bash ls cat cp mv rm mkdir grep sed gawk find diff tar gzip less nano htop doas patch; do
    bin=$(find "${MUSL_STAGING}/usr/bin" "${MUSL_STAGING}/usr/sbin" -name "$cmd" 2>/dev/null | head -1)
    if [ -n "$bin" ]; then
        if file "$bin" | grep -q "statically linked\|static-pie"; then
            printf "    ✅ %-12s %s\n" "$cmd" "$(du -h "$bin" | cut -f1)"
        else
            printf "    ⚠️  %-12s NOT STATIC\n" "$cmd"
        fi
    else
        printf "    ❌ %-12s not found\n" "$cmd"
    fi
done
echo ""
echo "  Run next: ./build/scripts/musl-phase3-system.sh"
echo ""
