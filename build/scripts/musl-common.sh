#!/bin/bash
# musl-common.sh — Shared variables and functions for all musl build phases.
# Source this file, don't execute it directly.
#
# SPDX-License-Identifier: GPL-2.0-only

set -euo pipefail

# ═══════════════════════════════════════════════════════════
# Directory layout
# ═══════════════════════════════════════════════════════════
export PROJECT_ROOT="/home/prasanna/Crolaaso/crolaaso-linux"
export MUSL_BUILD="${PROJECT_ROOT}/build/musl"
export MUSL_SOURCES="${MUSL_BUILD}/sources"
export MUSL_WORK="${MUSL_BUILD}/work"
export MUSL_STAGING="${MUSL_BUILD}/staging"
export MUSL_ROOTFS="${MUSL_BUILD}/rootfs"
export MUSL_TOOLCHAIN="${MUSL_BUILD}/toolchain"
export MUSL_LOGS="${MUSL_BUILD}/logs"

# ═══════════════════════════════════════════════════════════
# Compiler flags — ALL builds use these
# ═══════════════════════════════════════════════════════════
export CC="musl-gcc"
export CXX="g++"  # musl doesn't have a C++ wrapper; rarely needed
export CFLAGS="-std=gnu11 -Os -fPIC -D_GNU_SOURCE -Wno-int-conversion -Wno-incompatible-pointer-types -Wno-old-style-definition -Wno-implicit-function-declaration -Wno-implicit-int -Wno-return-mismatch"
export CXXFLAGS="-Os -fPIC -D_GNU_SOURCE -Wno-int-conversion -Wno-incompatible-pointer-types"
export LDFLAGS="-static"

# pkg-config must find OUR static libs, not the host's
export PKG_CONFIG_PATH="${MUSL_STAGING}/usr/lib/pkgconfig:${MUSL_STAGING}/usr/share/pkgconfig"
export PKG_CONFIG_LIBDIR="${MUSL_STAGING}/usr/lib/pkgconfig"
export PKG_CONFIG_SYSROOT_DIR="${MUSL_STAGING}"

# Compiler/linker search paths for our staged libraries
export CPPFLAGS="-I${MUSL_STAGING}/usr/include"
export LIBRARY_PATH="${MUSL_STAGING}/usr/lib"

# ═══════════════════════════════════════════════════════════
# Logging
# ═══════════════════════════════════════════════════════════
_CLR_OK='\033[32m'
_CLR_INFO='\033[34m'
_CLR_WARN='\033[33m'
_CLR_ERR='\033[31m'
_CLR_BOLD='\033[1m'
_CLR_RESET='\033[0m'

log_ok()   { printf "${_CLR_OK}[OK]${_CLR_RESET}    %s\n"   "$1"; }
log_info() { printf "${_CLR_INFO}[INFO]${_CLR_RESET}  %s\n" "$1"; }
log_warn() { printf "${_CLR_WARN}[WARN]${_CLR_RESET}  %s\n" "$1"; }
log_err()  { printf "${_CLR_ERR}[ERR]${_CLR_RESET}   %s\n"  "$1"; }
log_phase(){ printf "\n${_CLR_BOLD}═══════════════════════════════════════════${_CLR_RESET}\n"; \
             printf "${_CLR_BOLD}  %s${_CLR_RESET}\n" "$1"; \
             printf "${_CLR_BOLD}═══════════════════════════════════════════${_CLR_RESET}\n\n"; }

# ═══════════════════════════════════════════════════════════
# Helper functions
# ═══════════════════════════════════════════════════════════

ensure_dirs() {
    mkdir -p "${MUSL_SOURCES}" "${MUSL_WORK}" "${MUSL_STAGING}/usr/lib" \
             "${MUSL_STAGING}/usr/include" "${MUSL_STAGING}/usr/bin" \
             "${MUSL_STAGING}/usr/sbin" "${MUSL_LOGS}" "${MUSL_ROOTFS}"
    # Fix permissions so all phases can write
    chmod -R u+w "${MUSL_STAGING}" 2>/dev/null || true
}

download() {
    local url="$1"
    local filename
    filename=$(basename "$url")
    if [ -f "${MUSL_SOURCES}/${filename}" ]; then
        log_info "Already downloaded: ${filename}"
    else
        log_info "Downloading: ${filename}"
        curl -fSL --retry 3 -o "${MUSL_SOURCES}/${filename}" "$url"
        log_ok "Downloaded: ${filename}"
    fi
}

extract() {
    local archive="$1"
    local full="${MUSL_SOURCES}/${archive}"
    log_info "Extracting: ${archive}"
    case "$archive" in
        *.tar.gz|*.tgz)   tar -xzf "$full" -C "${MUSL_WORK}" ;;
        *.tar.xz)         tar -xJf "$full" -C "${MUSL_WORK}" ;;
        *.tar.bz2)        tar -xjf "$full" -C "${MUSL_WORK}" ;;
        *.tar.zst)        tar --zstd -xf "$full" -C "${MUSL_WORK}" ;;
        *) log_err "Unknown archive format: ${archive}"; exit 1 ;;
    esac
}

# Track which package we're building (for logging & error handling)
_CURRENT_PKG=""
_CURRENT_VER=""
_PKG_START=0

begin_package() {
    _CURRENT_PKG="$1"
    _CURRENT_VER="$2"
    _PKG_START=$(date +%s)
    printf "\n${_CLR_BOLD}──── Building: %s %s ────${_CLR_RESET}\n" "$1" "$2"
}

end_package() {
    local elapsed=$(( $(date +%s) - _PKG_START ))
    log_ok "${_CURRENT_PKG} ${_CURRENT_VER} built in ${elapsed}s"
    echo "${_CURRENT_PKG} ${_CURRENT_VER}" >> "${MUSL_LOGS}/built-packages.txt"
}

# Check if a package was already built (for resumability)
is_built() {
    grep -qx "$1 $2" "${MUSL_LOGS}/built-packages.txt" 2>/dev/null
}

# Standard configure for autotools packages
musl_configure() {
    ./configure \
        --prefix=/usr \
        --host=x86_64-linux-musl \
        --enable-static \
        --disable-shared \
        --disable-nls \
        CC="${CC}" \
        CFLAGS="${CFLAGS} ${CPPFLAGS}" \
        LDFLAGS="${LDFLAGS} -L${MUSL_STAGING}/usr/lib" \
        "$@"
    # Aggressively fix libtool to prevent dynamic linking
    if [ -f libtool ]; then
        sed -i 's|^sys_lib_search_path_spec=.*|sys_lib_search_path_spec="'"${MUSL_STAGING}/usr/lib"'"|' libtool
        sed -i 's|^sys_lib_dlsearch_path_spec=.*|sys_lib_dlsearch_path_spec=""|' libtool
        sed -i 's|^hardcode_libdir_flag_spec=.*|hardcode_libdir_flag_spec=""|' libtool
        # Force static linking — never use shared
        sed -i 's|^build_libtool_need_lc=yes|build_libtool_need_lc=no|' libtool
        sed -i 's|^allow_undefined_flag=.*|allow_undefined_flag=""|' libtool
        # Remove -rpath and all dynamic-related flags
        sed -i 's|-rpath [^ ]*||g' libtool
        # Ensure link mode uses static
        sed -i 's|^predep_objects=.*|predep_objects=""|' libtool
        sed -i 's|^postdep_objects=.*|postdep_objects=""|' libtool
        sed -i 's|^compiler_lib_search_path=.*|compiler_lib_search_path="-L'"${MUSL_STAGING}/usr/lib"'"|' libtool
        # Force -all-static in link mode
        sed -i 's|^link_static_flag=.*|link_static_flag="-static"|' libtool
    fi
}

# Install to staging area
musl_install() {
    make DESTDIR="${MUSL_STAGING}" install "$@"
    # Remove libtool .la files — they hardcode paths and break static linking
    find "${MUSL_STAGING}" -name "*.la" -delete 2>/dev/null || true
    # Fix .pc files to use staging prefix (prevents host /usr/lib leaking)
    find "${MUSL_STAGING}" -name "*.pc" -exec \
        sed -i "s|^prefix=/usr$|prefix=${MUSL_STAGING}/usr|" {} \; 2>/dev/null || true
}

# Build with make using reasonable parallelism (avoid OOM)
musl_make() {
    make -j$(( $(nproc) > 4 ? 4 : $(nproc) )) "$@"
}

# Verify a binary is statically linked
verify_static() {
    local bin="$1"
    if file "$bin" | grep -q "statically linked\|static-pie"; then
        log_ok "Static: $(basename "$bin")"
    else
        log_warn "NOT STATIC: $(basename "$bin") — $(file "$bin")"
    fi
}
