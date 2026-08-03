#!/bin/bash
# build/scripts/phase2-coreutils.sh
#
# Phase 2: Build core userspace tools from source.
# These are the commands every Linux user expects.
#
# ALL packages are at their latest stable versions as of 2026-08.
# Tested with GCC 16 (C23 default).
#
# Depends on Phase 1 libraries being built and in STAGING.
#
# Usage: ./build/scripts/phase2-coreutils.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/../config.sh"

mkdir -p "${WORK}"

# Verify Phase 1 completed
if [ ! -f "${STAGING}/usr/lib/pkgconfig/ncursesw.pc" ]; then
    log_err "Phase 1 not complete. Run phase1-libraries.sh first."
    exit 1
fi
log_ok "Phase 1 libraries verified"

# ═══════════════════════════════════════════════════════════
# 1. coreutils 9.11 — ls, cp, mv, rm, cat, chmod, chown, etc.
# ═══════════════════════════════════════════════════════════
COREUTILS_VER="9.11"
download "https://ftp.gnu.org/gnu/coreutils/coreutils-${COREUTILS_VER}.tar.xz"
begin_package "coreutils" "${COREUTILS_VER}"
rm -rf "${WORK}/coreutils-${COREUTILS_VER}"
cd "${WORK}" && tar xf "${SOURCES}/coreutils-${COREUTILS_VER}.tar.xz"
cd "${WORK}/coreutils-${COREUTILS_VER}"
./configure --prefix=/usr \
    --enable-no-install-program=kill,uptime
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "coreutils"

# ═══════════════════════════════════════════════════════════
# 2. bash 5.3 — the shell itself (C23-compatible release)
# ═══════════════════════════════════════════════════════════
BASH_VER="5.3"
download "https://ftp.gnu.org/gnu/bash/bash-${BASH_VER}.tar.gz"
begin_package "bash" "${BASH_VER}"
rm -rf "${WORK}/bash-${BASH_VER}"
extract "bash-${BASH_VER}.tar.gz"
cd "${WORK}/bash-${BASH_VER}"
./configure --prefix=/usr \
    --without-bash-malloc \
    --with-installed-readline
make -j${JOBS}
make DESTDIR="${STAGING}" install
# Create /bin/bash symlink (many scripts use #!/bin/bash)
mkdir -p "${STAGING}/bin"
ln -sf /usr/bin/bash "${STAGING}/bin/bash"
ln -sf /usr/bin/bash "${STAGING}/bin/sh"
end_package "bash"

# ═══════════════════════════════════════════════════════════
# 3. util-linux 2.42.2 — mount, umount, fdisk, lsblk, blkid, etc.
#    (2.42 fixes glibc bsearch macro conflict in lsfd)
# ═══════════════════════════════════════════════════════════
UTILLINUX_VER="2.42.2"
download "https://mirrors.edge.kernel.org/pub/linux/utils/util-linux/v2.42/util-linux-${UTILLINUX_VER}.tar.xz"
begin_package "util-linux" "${UTILLINUX_VER}"
rm -rf "${WORK}/util-linux-${UTILLINUX_VER}"
cd "${WORK}" && tar xf "${SOURCES}/util-linux-${UTILLINUX_VER}.tar.xz"
cd "${WORK}/util-linux-${UTILLINUX_VER}"
./configure --prefix=/usr \
    --bindir=/usr/bin \
    --sbindir=/usr/sbin \
    --libdir=/usr/lib \
    --sysconfdir=/etc \
    --disable-chfn-chsh \
    --disable-login \
    --disable-nologin \
    --disable-su \
    --disable-setpriv \
    --disable-runuser \
    --disable-pylibmount \
    --disable-static \
    --disable-makeinstall-chown \
    --disable-makeinstall-setuid \
    --without-python \
    --without-systemd \
    --without-systemdsystemunitdir \
    ADJTIME_PATH=/var/lib/hwclock/adjtime
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "util-linux"

# ═══════════════════════════════════════════════════════════
# 4. procps-ng 4.0.5 — ps, top, free, uptime, kill, pgrep, pkill
# ═══════════════════════════════════════════════════════════
PROCPS_VER="4.0.5"
# sourceforge redirects, handle manually
if [ ! -f "${SOURCES}/procps-ng-${PROCPS_VER}.tar.xz" ]; then
    log_info "Downloading: procps-ng-${PROCPS_VER}.tar.xz"
    curl -fSL -o "${SOURCES}/procps-ng-${PROCPS_VER}.tar.xz" \
        "https://sourceforge.net/projects/procps-ng/files/Production/procps-ng-${PROCPS_VER}.tar.xz/download"
    log_ok "Downloaded: procps-ng-${PROCPS_VER}.tar.xz"
else
    log_info "Already downloaded: procps-ng-${PROCPS_VER}.tar.xz"
fi
begin_package "procps-ng" "${PROCPS_VER}"
rm -rf "${WORK}/procps-ng-${PROCPS_VER}"
cd "${WORK}" && tar xf "${SOURCES}/procps-ng-${PROCPS_VER}.tar.xz"
cd "${WORK}/procps-ng-${PROCPS_VER}"
./configure --prefix=/usr \
    --disable-static \
    --disable-kill \
    --without-systemd \
    --with-ncurses
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "procps-ng"

# ═══════════════════════════════════════════════════════════
# 5. grep 3.12 — pattern matching
# ═══════════════════════════════════════════════════════════
GREP_VER="3.12"
download "https://ftp.gnu.org/gnu/grep/grep-${GREP_VER}.tar.xz"
begin_package "grep" "${GREP_VER}"
rm -rf "${WORK}/grep-${GREP_VER}"
cd "${WORK}" && tar xf "${SOURCES}/grep-${GREP_VER}.tar.xz"
cd "${WORK}/grep-${GREP_VER}"
./configure --prefix=/usr
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "grep"

# ═══════════════════════════════════════════════════════════
# 6. sed 4.10 — stream editor
# ═══════════════════════════════════════════════════════════
SED_VER="4.10"
download "https://ftp.gnu.org/gnu/sed/sed-${SED_VER}.tar.xz"
begin_package "sed" "${SED_VER}"
rm -rf "${WORK}/sed-${SED_VER}"
cd "${WORK}" && tar xf "${SOURCES}/sed-${SED_VER}.tar.xz"
cd "${WORK}/sed-${SED_VER}"
./configure --prefix=/usr
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "sed"

# ═══════════════════════════════════════════════════════════
# 7. gawk 5.4.1 — GNU awk
# ═══════════════════════════════════════════════════════════
GAWK_VER="5.4.1"
download "https://ftp.gnu.org/gnu/gawk/gawk-${GAWK_VER}.tar.xz"
begin_package "gawk" "${GAWK_VER}"
rm -rf "${WORK}/gawk-${GAWK_VER}"
cd "${WORK}" && tar xf "${SOURCES}/gawk-${GAWK_VER}.tar.xz"
cd "${WORK}/gawk-${GAWK_VER}"
./configure --prefix=/usr
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "gawk"

# ═══════════════════════════════════════════════════════════
# 8. findutils 4.11.0 — find, xargs
# ═══════════════════════════════════════════════════════════
FINDUTILS_VER="4.11.0"
download "https://ftp.gnu.org/gnu/findutils/findutils-${FINDUTILS_VER}.tar.xz"
begin_package "findutils" "${FINDUTILS_VER}"
rm -rf "${WORK}/findutils-${FINDUTILS_VER}"
cd "${WORK}" && tar xf "${SOURCES}/findutils-${FINDUTILS_VER}.tar.xz"
cd "${WORK}/findutils-${FINDUTILS_VER}"
./configure --prefix=/usr
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "findutils"

# ═══════════════════════════════════════════════════════════
# 9. diffutils 3.12 — diff, cmp
# ═══════════════════════════════════════════════════════════
DIFFUTILS_VER="3.12"
download "https://ftp.gnu.org/gnu/diffutils/diffutils-${DIFFUTILS_VER}.tar.xz"
begin_package "diffutils" "${DIFFUTILS_VER}"
rm -rf "${WORK}/diffutils-${DIFFUTILS_VER}"
cd "${WORK}" && tar xf "${SOURCES}/diffutils-${DIFFUTILS_VER}.tar.xz"
cd "${WORK}/diffutils-${DIFFUTILS_VER}"
./configure --prefix=/usr
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "diffutils"

# ═══════════════════════════════════════════════════════════
# 10. tar 1.35 — archiver (latest stable)
# ═══════════════════════════════════════════════════════════
TAR_VER="1.35"
download "https://ftp.gnu.org/gnu/tar/tar-${TAR_VER}.tar.xz"
begin_package "tar" "${TAR_VER}"
rm -rf "${WORK}/tar-${TAR_VER}"
cd "${WORK}" && tar xf "${SOURCES}/tar-${TAR_VER}.tar.xz"
cd "${WORK}/tar-${TAR_VER}"
./configure --prefix=/usr --without-posix-acls
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "tar"

# ═══════════════════════════════════════════════════════════
# 11. gzip 1.14 — compression
# ═══════════════════════════════════════════════════════════
GZIP_VER="1.14"
download "https://ftp.gnu.org/gnu/gzip/gzip-${GZIP_VER}.tar.xz"
begin_package "gzip" "${GZIP_VER}"
rm -rf "${WORK}/gzip-${GZIP_VER}"
cd "${WORK}" && tar xf "${SOURCES}/gzip-${GZIP_VER}.tar.xz"
cd "${WORK}/gzip-${GZIP_VER}"
./configure --prefix=/usr
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "gzip"

# ═══════════════════════════════════════════════════════════
# 12. less 668 — pager (latest stable)
# ═══════════════════════════════════════════════════════════
LESS_VER="668"
download "https://www.greenwoodsoftware.com/less/less-${LESS_VER}.tar.gz"
begin_package "less" "${LESS_VER}"
rm -rf "${WORK}/less-${LESS_VER}"
extract "less-${LESS_VER}.tar.gz"
cd "${WORK}/less-${LESS_VER}"
./configure --prefix=/usr --sysconfdir=/etc
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "less"

# ═══════════════════════════════════════════════════════════
# 13. file 5.46 — identify file types (latest stable)
# ═══════════════════════════════════════════════════════════
FILE_VER="5.46"
download "https://deb.debian.org/debian/pool/main/f/file/file_${FILE_VER}.orig.tar.gz"
begin_package "file" "${FILE_VER}"
rm -rf "${WORK}/file-${FILE_VER}"
extract "file_${FILE_VER}.orig.tar.gz"
cd "${WORK}/file-${FILE_VER}"
./configure --prefix=/usr
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "file"

# ═══════════════════════════════════════════════════════════
# 14. which 2.25 — find command location
# ═══════════════════════════════════════════════════════════
WHICH_VER="2.25"
download "https://ftp.gnu.org/gnu/which/which-${WHICH_VER}.tar.gz"
begin_package "which" "${WHICH_VER}"
rm -rf "${WORK}/which-${WHICH_VER}"
extract "which-${WHICH_VER}.tar.gz"
cd "${WORK}/which-${WHICH_VER}"
./configure --prefix=/usr
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "which"

# ═══════════════════════════════════════════════════════════
# 15. patch 2.8 — apply patches
# ═══════════════════════════════════════════════════════════
PATCH_VER="2.8"
download "https://ftp.gnu.org/gnu/patch/patch-${PATCH_VER}.tar.xz"
begin_package "patch" "${PATCH_VER}"
rm -rf "${WORK}/patch-${PATCH_VER}"
cd "${WORK}" && tar xf "${SOURCES}/patch-${PATCH_VER}.tar.xz"
cd "${WORK}/patch-${PATCH_VER}"
./configure --prefix=/usr
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "patch"

# ═══════════════════════════════════════════════════════════
# Summary
# ═══════════════════════════════════════════════════════════
echo ""
echo "═══════════════════════════════════════════════"
echo "  Phase 2 Complete: 15 packages built"
echo "═══════════════════════════════════════════════"
echo ""
echo "Key binaries installed:"
for bin in ls cp mv rm cat bash mount fdisk lsblk ps top free \
           grep sed awk find diff tar gzip less file which patch; do
    if [ -f "${STAGING}/usr/bin/${bin}" ]; then
        echo "  ✅ ${bin}"
    elif [ -f "${STAGING}/usr/sbin/${bin}" ]; then
        echo "  ✅ ${bin} (sbin)"
    else
        echo "  ❌ ${bin}"
    fi
done
echo ""
echo "Next: ./build/scripts/phase3-network-hardware.sh"
