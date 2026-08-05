#!/bin/bash
# musl-phase4-networking.sh — Build networking stack (all static).
#
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/musl-common.sh"

log_phase "Phase 4: Networking Stack"
ensure_dirs

# Inherit CFLAGS from musl-common.sh, add staging paths
export LDFLAGS="-static -L${MUSL_STAGING}/usr/lib"
export CFLAGS="${CFLAGS} -I${MUSL_STAGING}/usr/include"

# ═══════════════════════════════════════════════════════════
# 1. iproute2 6.12.0 (ip, ss, bridge)
# ═══════════════════════════════════════════════════════════
IPROUTE2_VER="6.12.0"
if ! is_built "iproute2" "${IPROUTE2_VER}"; then
    begin_package "iproute2" "${IPROUTE2_VER}"
    download "https://kernel.org/pub/linux/utils/net/iproute2/iproute2-${IPROUTE2_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/iproute2-${IPROUTE2_VER}"
    extract "iproute2-${IPROUTE2_VER}.tar.xz"
    cd "${MUSL_WORK}/iproute2-${IPROUTE2_VER}"

    CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
    ./configure --prefix=/usr
    # Disable iptables/bpf plugins to avoid dynamic linking
    sed -i 's/SUBDIRS=.*/SUBDIRS=lib ip misc tc bridge/' Makefile
    # iproute2 needs its own include/ dir; use EXTRA_CFLAGS to not clobber config.mk
    make -j$(nproc) CC="${CC}" EXTRA_CFLAGS="${CFLAGS} -I../include -include limits.h" LDFLAGS="${LDFLAGS}" \
        SUBDIRS="lib ip misc" V=1
    install -Dm755 ip/ip "${MUSL_STAGING}/usr/sbin/ip"
    install -Dm755 misc/ss "${MUSL_STAGING}/usr/sbin/ss"
    verify_static "${MUSL_STAGING}/usr/sbin/ip"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 2. iputils 20240905 (ping)
# ═══════════════════════════════════════════════════════════
IPUTILS_VER="20240905"
if ! is_built "iputils" "${IPUTILS_VER}"; then
    begin_package "iputils" "${IPUTILS_VER}"
    download "https://github.com/iputils/iputils/archive/${IPUTILS_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/iputils-${IPUTILS_VER}"
    extract "${IPUTILS_VER}.tar.gz"
    cd "${MUSL_WORK}/iputils-${IPUTILS_VER}"

    if command -v meson &>/dev/null; then
        CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
        meson setup _build --prefix=/usr --default-library=static \
            -DBUILD_PING=true \
            -DBUILD_ARPING=false \
            -DBUILD_CLOCKDIFF=false \
            -DBUILD_TRACEPATH=false \
            -DUSE_CAP=false \
            -DUSE_IDN=false \
            -DUSE_GETTEXT=false \
            -Dc_link_args="${LDFLAGS}" 2>/dev/null || true
        if [ -d _build ]; then
            ninja -C _build
            install -Dm755 _build/ping/ping "${MUSL_STAGING}/usr/bin/ping"
        fi
    else
        # Fallback: compile ping directly
        ${CC} ${CFLAGS} ${LDFLAGS} -o ping ping/ping.c ping/ping_common.c \
            ping/ping4_common.c ping/ping6_common.c -I. 2>/dev/null || \
        log_warn "Could not build ping (needs meson)"
        [ -f ping ] && install -Dm755 ping "${MUSL_STAGING}/usr/bin/ping"
    fi
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 3. dhcpcd 10.2.2 (DHCP client)
# ═══════════════════════════════════════════════════════════
DHCPCD_VER="10.2.2"
if ! is_built "dhcpcd" "${DHCPCD_VER}"; then
    begin_package "dhcpcd" "${DHCPCD_VER}"
    download "https://github.com/NetworkConfiguration/dhcpcd/releases/download/v${DHCPCD_VER}/dhcpcd-${DHCPCD_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/dhcpcd-${DHCPCD_VER}"
    extract "dhcpcd-${DHCPCD_VER}.tar.xz"
    cd "${MUSL_WORK}/dhcpcd-${DHCPCD_VER}"

    CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
    ./configure \
        --prefix=/usr \
        --sysconfdir=/etc \
        --dbdir=/var/lib/dhcpcd \
        --rundir=/run/dhcpcd \
        --enable-static \
        --without-udev
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/sbin/dhcpcd"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 4. iwd 3.5 (WiFi daemon — needs libell + dbus)
# ═══════════════════════════════════════════════════════════
IWD_VER="3.5"
if ! is_built "iwd" "${IWD_VER}"; then
    begin_package "iwd" "${IWD_VER}"
    download "https://mirrors.edge.kernel.org/pub/linux/network/wireless/iwd-${IWD_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/iwd-${IWD_VER}"
    extract "iwd-${IWD_VER}.tar.xz"
    cd "${MUSL_WORK}/iwd-${IWD_VER}"

    CC="${CC}" CFLAGS="${CFLAGS} -I${MUSL_STAGING}/usr/include" \
    LDFLAGS="${LDFLAGS} -L${MUSL_STAGING}/usr/lib" \
    LIBS="-lreadline -lncursesw" \
    DBUS_CFLAGS="-I${MUSL_STAGING}/usr/include/dbus-1.0 -I${MUSL_STAGING}/usr/lib/dbus-1.0/include" \
    DBUS_LIBS="-L${MUSL_STAGING}/usr/lib -ldbus-1 -lexpat" \
    ELL_CFLAGS="-I${MUSL_STAGING}/usr/include" \
    ELL_LIBS="-L${MUSL_STAGING}/usr/lib -lell" \
    ./configure \
        --prefix=/usr \
        --host=x86_64-linux-musl \
        --enable-static \
        --disable-shared \
        --disable-manual-pages \
        --disable-systemd-service \
        --enable-dbus-policy \
        --enable-wired
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/libexec/iwd" 2>/dev/null || true
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 5. curl 8.12.1 (HTTP client — needs openssl)
# ═══════════════════════════════════════════════════════════
CURL_VER="8.12.1"
if ! is_built "curl" "${CURL_VER}"; then
    begin_package "curl" "${CURL_VER}"
    download "https://curl.se/download/curl-${CURL_VER}.tar.xz"
    rm -rf "${MUSL_WORK}/curl-${CURL_VER}"
    extract "curl-${CURL_VER}.tar.xz"
    cd "${MUSL_WORK}/curl-${CURL_VER}"

    CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
    ./configure \
        --prefix=/usr \
        --host=x86_64-linux-musl \
        --enable-static \
        --disable-shared \
        --disable-manual \
        --disable-ldap \
        --disable-ldaps \
        --disable-rtsp \
        --disable-dict \
        --disable-telnet \
        --disable-tftp \
        --disable-pop3 \
        --disable-imap \
        --disable-smb \
        --disable-smtp \
        --disable-gopher \
        --disable-mqtt \
        --disable-sspi \
        --without-libpsl \
        --without-libidn2 \
        --without-brotli \
        --without-zstd \
        --without-nghttp2 \
        --with-openssl="${MUSL_STAGING}/usr" \
        --with-ca-bundle=/etc/ssl/certs/ca-certificates.crt
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/curl"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 6. openssh 9.9p2 (ssh, scp, sshd)
# ═══════════════════════════════════════════════════════════
OPENSSH_VER="9.9p2"
if ! is_built "openssh" "${OPENSSH_VER}"; then
    begin_package "openssh" "${OPENSSH_VER}"
    download "https://ftp.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-${OPENSSH_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/openssh-${OPENSSH_VER}"
    extract "openssh-${OPENSSH_VER}.tar.gz"
    cd "${MUSL_WORK}/openssh-${OPENSSH_VER}"

    # OpenSSL installs to lib64/ on some systems — ensure they're findable
    if [ -d "${MUSL_STAGING}/usr/lib64" ]; then
        cp -n "${MUSL_STAGING}"/usr/lib64/*.a "${MUSL_STAGING}/usr/lib/" 2>/dev/null || true
        cp -rn "${MUSL_STAGING}"/usr/lib64/pkgconfig/* "${MUSL_STAGING}/usr/lib/pkgconfig/" 2>/dev/null || true
    fi

    CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS} -L${MUSL_STAGING}/usr/lib -lz" \
    ./configure \
        --prefix=/usr \
        --host=x86_64-linux-musl \
        --sysconfdir=/etc/ssh \
        --disable-strip \
        --without-pam \
        --without-selinux \
        --without-security-key-builtin \
        --with-ssl-dir="${MUSL_STAGING}/usr" \
        --with-privsep-user=nobody \
        --with-privsep-path=/var/empty
    musl_make
    musl_install
    verify_static "${MUSL_STAGING}/usr/bin/ssh"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# 7. chrony 4.6.1 (NTP time sync)
# ═══════════════════════════════════════════════════════════
CHRONY_VER="4.6.1"
if ! is_built "chrony" "${CHRONY_VER}"; then
    begin_package "chrony" "${CHRONY_VER}"
    download "https://chrony-project.org/releases/chrony-${CHRONY_VER}.tar.gz"
    rm -rf "${MUSL_WORK}/chrony-${CHRONY_VER}"
    extract "chrony-${CHRONY_VER}.tar.gz"
    cd "${MUSL_WORK}/chrony-${CHRONY_VER}"

    CC="${CC}" CFLAGS="${CFLAGS}" LDFLAGS="${LDFLAGS}" \
    ./configure \
        --prefix=/usr \
        --sysconfdir=/etc \
        --without-editline \
        --without-readline \
        --without-nettle \
        --without-gnutls \
        --without-nss \
        --without-libcap \
        --without-seccomp \
        --disable-cmdmon
    musl_make
    install -Dm755 chronyd "${MUSL_STAGING}/usr/sbin/chronyd"
    install -Dm755 chronyc "${MUSL_STAGING}/usr/bin/chronyc"
    verify_static "${MUSL_STAGING}/usr/sbin/chronyd"
    end_package
fi

# ═══════════════════════════════════════════════════════════
# Done
# ═══════════════════════════════════════════════════════════
echo ""
log_phase "Phase 4 Complete — Networking Stack Built"
echo "  Static verification:"
for cmd in ip ss ping dhcpcd iwd curl ssh scp chronyd dbus-daemon; do
    bin=$(find "${MUSL_STAGING}/usr/bin" "${MUSL_STAGING}/usr/sbin" \
               "${MUSL_STAGING}/usr/libexec" -name "$cmd" 2>/dev/null | head -1)
    if [ -n "$bin" ]; then
        verify_static "$bin"
    else
        printf "    ❌ %-15s not found\n" "$cmd"
    fi
done
echo ""
echo "  Run next: ./build/scripts/musl-phase5-rootfs.sh"
echo ""
