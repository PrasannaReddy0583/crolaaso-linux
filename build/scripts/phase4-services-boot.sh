#!/bin/bash
# build/scripts/phase4-services-boot.sh
#
# Phase 4: Build service daemons, auth tools, and bootloader.
# After this phase, we have everything needed to assemble
# a bootable Crolaaso Linux system.
#
# Depends on Phase 1 + Phase 2 + Phase 3 being built and in STAGING.
#
# Usage: ./build/scripts/phase4-services-boot.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/../config.sh"

mkdir -p "${WORK}"

# Verify Phase 3 completed
if [ ! -f "${STAGING}/usr/sbin/modprobe" ] || [ ! -L "${STAGING}/usr/sbin/modprobe" ]; then
    log_err "Phase 3 not complete. Run phase3-network-hardware.sh first."
    exit 1
fi
log_ok "Phase 3 binaries verified"

# ═══════════════════════════════════════════════════════════
# 1. shadow — login, passwd, useradd, groupadd
#    User authentication and account management.
# ═══════════════════════════════════════════════════════════
SHADOW_VER="4.17.4"
download "https://github.com/shadow-maint/shadow/releases/download/${SHADOW_VER}/shadow-${SHADOW_VER}.tar.xz"
begin_package "shadow" "${SHADOW_VER}"
rm -rf "${WORK}/shadow-${SHADOW_VER}"
cd "${WORK}" && tar xf "${SOURCES}/shadow-${SHADOW_VER}.tar.xz"
cd "${WORK}/shadow-${SHADOW_VER}"
./configure --prefix=/usr \
    --sysconfdir=/etc \
    --disable-static \
    --without-libbsd \
    --with-{b,yes}crypt \
    --without-selinux \
    --without-audit \
    --without-libpam
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "shadow"

# ═══════════════════════════════════════════════════════════
# 2. dhcpcd — DHCP client daemon
#    Automatic IP address assignment. Essential for networking.
# ═══════════════════════════════════════════════════════════
DHCPCD_VER="10.2.3"
download "https://github.com/NetworkConfiguration/dhcpcd/releases/download/v${DHCPCD_VER}/dhcpcd-${DHCPCD_VER}.tar.xz"
begin_package "dhcpcd" "${DHCPCD_VER}"
rm -rf "${WORK}/dhcpcd-${DHCPCD_VER}"
cd "${WORK}" && tar xf "${SOURCES}/dhcpcd-${DHCPCD_VER}.tar.xz"
cd "${WORK}/dhcpcd-${DHCPCD_VER}"
./configure --prefix=/usr \
    --sysconfdir=/etc \
    --sbindir=/usr/sbin \
    --dbdir=/var/lib/dhcpcd \
    --runstatedir=/run/dhcpcd \
    --without-udev
make -j${JOBS}
make DESTDIR="${STAGING}" install
end_package "dhcpcd"

# ═══════════════════════════════════════════════════════════
# 3. iwd — Wireless daemon (Intel/open-source WiFi)
#    Lightweight WiFi client. Replaces wpa_supplicant.
# ═══════════════════════════════════════════════════════════
IWD_VER="3.5"
download "https://mirrors.edge.kernel.org/pub/linux/network/wireless/iwd-${IWD_VER}.tar.xz"
begin_package "iwd" "${IWD_VER}"
rm -rf "${WORK}/iwd-${IWD_VER}"
cd "${WORK}" && tar xf "${SOURCES}/iwd-${IWD_VER}.tar.xz"
cd "${WORK}/iwd-${IWD_VER}"
./configure --prefix=/usr \
    --sysconfdir=/etc \
    --localstatedir=/var \
    --disable-systemd-service \
    --disable-manual-pages \
    --enable-external-ell
make -j${JOBS} || {
    # If external ell fails, try with built-in ell
    log_info "Retrying iwd with built-in ell..."
    make clean
    ./configure --prefix=/usr \
        --sysconfdir=/etc \
        --localstatedir=/var \
        --disable-systemd-service \
        --disable-manual-pages
    make -j${JOBS}
}
make DESTDIR="${STAGING}" install
end_package "iwd"

# ═══════════════════════════════════════════════════════════
# 4. chrony — NTP client/server
#    Time synchronization. Important for TLS certificates.
# ═══════════════════════════════════════════════════════════
CHRONY_VER="4.8"
download "https://chrony-project.org/releases/chrony-${CHRONY_VER}.tar.gz"
begin_package "chrony" "${CHRONY_VER}"
rm -rf "${WORK}/chrony-${CHRONY_VER}"
extract "chrony-${CHRONY_VER}.tar.gz"
cd "${WORK}/chrony-${CHRONY_VER}"
./configure --prefix=/usr \
    --sysconfdir=/etc/chrony \
    --without-editline \
    --disable-cmdmon \
    --without-nettle
make -j${JOBS}
make DESTDIR="${STAGING}" install
# Install default config
mkdir -p "${STAGING}/etc/chrony"
cat > "${STAGING}/etc/chrony/chrony.conf" << 'CONF'
# Crolaaso Linux — NTP configuration
server pool.ntp.org iburst
driftfile /var/lib/chrony/drift
makestep 1.0 3
rtcsync
CONF
end_package "chrony"

# ═══════════════════════════════════════════════════════════
# 5. GRUB — SKIPPED
#    rEFInd handles UEFI boot (macOS-like GUI).
#    Every x86_64 machine from ~2012+ has UEFI, so GRUB
#    is not needed. If legacy BIOS support is ever required,
#    the host system's grub-install can be used.
# ═══════════════════════════════════════════════════════════
log_info "GRUB: Skipped (rEFInd handles all UEFI boot)"

# ═══════════════════════════════════════════════════════════
# 6. rEFInd — UEFI boot manager (macOS-like GUI)
#    Prebuilt EFI binary. Shows OS icons in a horizontal row
#    exactly like macOS boot picker. No compilation needed.
# ═══════════════════════════════════════════════════════════
REFIND_VER="0.14.2"
download "https://sourceforge.net/projects/refind/files/${REFIND_VER}/refind-bin-${REFIND_VER}.zip/download"
# SourceForge redirects — handle manually
if [ ! -f "${SOURCES}/refind-bin-${REFIND_VER}.zip" ]; then
    log_info "Downloading: refind-bin-${REFIND_VER}.zip"
    curl -fSL -o "${SOURCES}/refind-bin-${REFIND_VER}.zip" \
        "https://sourceforge.net/projects/refind/files/${REFIND_VER}/refind-bin-${REFIND_VER}.zip/download"
    log_ok "Downloaded: refind-bin-${REFIND_VER}.zip"
else
    log_info "Already downloaded: refind-bin-${REFIND_VER}.zip"
fi
begin_package "rEFInd" "${REFIND_VER}"
rm -rf "${WORK}/refind-bin-${REFIND_VER}"
cd "${WORK}" && unzip -qo "${SOURCES}/refind-bin-${REFIND_VER}.zip"
# Stage the rEFInd EFI binaries for rootfs assembly
mkdir -p "${STAGING}/usr/share/refind"
cp -r "${WORK}/refind-bin-${REFIND_VER}/refind"/* "${STAGING}/usr/share/refind/"
log_ok "rEFInd EFI binaries staged to /usr/share/refind"
end_package "rEFInd"

# ═══════════════════════════════════════════════════════════
# 7. efivar + efibootmgr — EFI boot entry management
#    Manage UEFI boot entries from within the running OS.
# ═══════════════════════════════════════════════════════════
EFIVAR_VER="39"
if [ ! -f "${SOURCES}/efivar-${EFIVAR_VER}.tar.gz" ]; then
    log_info "Downloading: efivar-${EFIVAR_VER}.tar.gz"
    curl -fSL -o "${SOURCES}/efivar-${EFIVAR_VER}.tar.gz" \
        "https://github.com/rhboot/efivar/archive/refs/tags/${EFIVAR_VER}.tar.gz"
    log_ok "Downloaded: efivar-${EFIVAR_VER}.tar.gz"
else
    log_info "Already downloaded: efivar-${EFIVAR_VER}.tar.gz"
fi
begin_package "efivar" "${EFIVAR_VER}"
rm -rf "${WORK}/efivar-${EFIVAR_VER}"
cd "${WORK}" && tar xf "${SOURCES}/efivar-${EFIVAR_VER}.tar.gz"
cd "${WORK}/efivar-${EFIVAR_VER}"
make -j${JOBS} PREFIX=/usr libdir=/usr/lib SUBDIRS=src
make DESTDIR="${STAGING}" PREFIX=/usr libdir=/usr/lib SUBDIRS=src install
end_package "efivar"

EFIBOOTMGR_VER="18"
if [ ! -f "${SOURCES}/efibootmgr-${EFIBOOTMGR_VER}.tar.gz" ]; then
    log_info "Downloading: efibootmgr-${EFIBOOTMGR_VER}.tar.gz"
    curl -fSL -o "${SOURCES}/efibootmgr-${EFIBOOTMGR_VER}.tar.gz" \
        "https://github.com/rhboot/efibootmgr/archive/refs/tags/${EFIBOOTMGR_VER}.tar.gz"
    log_ok "Downloaded: efibootmgr-${EFIBOOTMGR_VER}.tar.gz"
else
    log_info "Already downloaded: efibootmgr-${EFIBOOTMGR_VER}.tar.gz"
fi
begin_package "efibootmgr" "${EFIBOOTMGR_VER}"
rm -rf "${WORK}/efibootmgr-${EFIBOOTMGR_VER}"
cd "${WORK}" && tar xf "${SOURCES}/efibootmgr-${EFIBOOTMGR_VER}.tar.gz"
cd "${WORK}/efibootmgr-${EFIBOOTMGR_VER}"
make EFIDIR=crolaaso PREFIX=/usr libdir=/usr/lib \
    EFI_LOADER=refind_x64.efi -j${JOBS}
make DESTDIR="${STAGING}" EFIDIR=crolaaso PREFIX=/usr libdir=/usr/lib install
end_package "efibootmgr"

# ═══════════════════════════════════════════════════════════
# Summary
# ═══════════════════════════════════════════════════════════
echo ""
echo "═══════════════════════════════════════════════"
echo "  Phase 4 Complete: 7 packages built"
echo "═══════════════════════════════════════════════"
echo ""
echo "Boot strategy:"
echo "  🖥️  UEFI → rEFInd (macOS-like icon picker)"
echo ""
echo "Key binaries installed:"
for bin in login passwd useradd groupadd \
           dhcpcd iwctl iwmon \
           chronyd chronyc \
           efibootmgr; do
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
# Check rEFInd separately (it's EFI binaries, not executables)
if [ -f "${STAGING}/usr/share/refind/refind_x64.efi" ]; then
    echo "  ✅ refind_x64.efi"
else
    echo "  ❌ refind_x64.efi"
fi
echo ""
echo "═══════════════════════════════════════════════"
echo "  ALL BUILD PHASES COMPLETE"
echo "═══════════════════════════════════════════════"
echo ""
echo "Next: ./build/scripts/phase5-rootfs-assembly.sh"
echo "  → Assembles everything into a bootable system image"

