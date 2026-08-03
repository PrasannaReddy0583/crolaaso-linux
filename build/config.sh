#!/bin/bash
# build/config.sh — Shared build configuration for Crolaaso Linux
#
# Sourced by every package build script. Defines compiler flags,
# install paths, and helper functions.
#
# Architecture: x86_64 generic (works on all x86_64 CPUs)
# C library: glibc (host system)
# Compiler: host GCC

set -euo pipefail

# ─── Paths ────────────────────────────────────────────────
export BUILD_ROOT="/home/prasanna/Crolaaso/crolaaso-linux/build"
export SOURCES="${BUILD_ROOT}/sources"
export STAGING="${BUILD_ROOT}/_staging"
export SYSROOT="${BUILD_ROOT}/_staging"
export WORK="${BUILD_ROOT}/_work"

# ─── Compiler Flags ──────────────────────────────────────
# -O2: production optimisation (not -O3 which can increase size)
# -march=x86-64: baseline x86_64 (works on every 64-bit CPU)
# -mtune=generic: schedule instructions for "average" CPU
# -pipe: use pipes instead of temp files (faster compilation)
# -fstack-protector-strong: security hardening
# -std=gnu17: Required for GCC 14+. Many GNU packages (bash, patch,
#   which) use K&R C declarations where foo() means "unspecified args".
#   In C23 (GCC 16 default), foo() means "zero args" → build failure.
#   gnu17 is what Arch, Fedora, and Debian use for system builds.
# -Wno-error: Don't let warnings (const-qual, pointer-type) abort builds.
export CFLAGS="-O2 -march=x86-64 -mtune=generic -pipe -fstack-protector-strong -std=gnu17 -Wno-error"
export CXXFLAGS="-O2 -march=x86-64 -mtune=generic -pipe -fstack-protector-strong -Wno-error"
export LDFLAGS="-Wl,-O1 -Wl,--as-needed"

# Use all available cores for parallel builds
export MAKEFLAGS="-j$(nproc)"
export JOBS="$(nproc)"

# Ensure staged libraries and headers are found by later packages
# during COMPILATION only. NEVER set LD_LIBRARY_PATH — it poisons
# the running shell (bash itself links to readline/ncurses and will
# crash if it loads our staged version instead of the system's).
export PKG_CONFIG_PATH="${STAGING}/usr/lib/pkgconfig:${STAGING}/usr/share/pkgconfig"
export CFLAGS="${CFLAGS} -I${STAGING}/usr/include"
export CXXFLAGS="${CFLAGS}"
export LDFLAGS="${LDFLAGS} -L${STAGING}/usr/lib -Wl,-rpath-link,${STAGING}/usr/lib"
export PATH="${STAGING}/usr/bin:${PATH}"

# ─── Helper Functions ────────────────────────────────────

log_info() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
log_ok()   { echo -e "\033[1;32m[ OK ]\033[0m $*"; }
log_err()  { echo -e "\033[1;31m[FAIL]\033[0m $*"; }

# Download a source tarball if not already present
download() {
    local url="$1"
    local filename
    filename=$(basename "${url}")
    if [ -f "${SOURCES}/${filename}" ]; then
        log_info "Already downloaded: ${filename}"
    else
        log_info "Downloading: ${filename}"
        curl -fSL -o "${SOURCES}/${filename}" "${url}"
        log_ok "Downloaded: ${filename}"
    fi
}

# Extract source tarball into work directory, return extracted dir name
extract() {
    local archive="$1"
    local filename
    filename=$(basename "${archive}")
    log_info "Extracting: ${filename}"
    tar xf "${SOURCES}/${filename}" -C "${WORK}"
}

# Log the start of a package build
begin_package() {
    local name="$1"
    local version="$2"
    echo ""
    echo "═══════════════════════════════════════════════"
    echo "  Building: ${name} ${version}"
    echo "═══════════════════════════════════════════════"
    echo ""
}

# Log completion of a package build
end_package() {
    local name="$1"
    log_ok "${name} installed to staging"
    echo ""
}
