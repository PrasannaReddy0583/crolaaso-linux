#!/bin/bash
# musl-phase0-toolchain.sh — Install musl libc and verify the toolchain.
#
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/musl-common.sh"

log_phase "Phase 0: musl Toolchain Setup"
ensure_dirs

# ═══════════════════════════════════════════════════════════
# Step 1: Install musl via pacman (provides musl-gcc wrapper)
# ═══════════════════════════════════════════════════════════
if command -v musl-gcc &>/dev/null; then
    log_ok "musl-gcc already installed"
else
    log_info "Installing musl from Arch repos..."
    pacman -S --noconfirm musl
    log_ok "musl installed"
fi

# Fix GCC 16 + musl: GCC hardcodes -latomic_asneeded but musl-gcc can't find it
GCC_ATOMIC=$(find /usr/lib/gcc -name "libatomic_asneeded.a" 2>/dev/null | head -1)
if [ -n "$GCC_ATOMIC" ] && [ ! -f /usr/lib/musl/lib/libatomic_asneeded.a ]; then
    cp "$GCC_ATOMIC" /usr/lib/musl/lib/
    log_ok "Fixed: copied libatomic_asneeded.a to musl lib dir"
elif [ -f /usr/lib/musl/lib/libatomic_asneeded.a ]; then
    log_ok "libatomic_asneeded.a already in musl lib dir"
else
    # Create empty stub as fallback
    ar rcs /usr/lib/musl/lib/libatomic_asneeded.a
    log_ok "Created stub libatomic_asneeded.a"
fi

# Also ensure kernel headers are available
if [ ! -d /usr/include/linux ]; then
    log_info "Installing linux-api-headers..."
    pacman -S --noconfirm linux-api-headers
fi

# ═══════════════════════════════════════════════════════════
# Step 2: Verify musl-gcc works
# ═══════════════════════════════════════════════════════════
log_info "Testing musl-gcc..."

TEST_DIR=$(mktemp -d)
cat > "${TEST_DIR}/hello.c" << 'EOF'
#include <stdio.h>
int main(void) {
    printf("Crolaaso Linux — musl static build works!\n");
    return 0;
}
EOF

musl-gcc -static -o "${TEST_DIR}/hello" "${TEST_DIR}/hello.c"

if file "${TEST_DIR}/hello" | grep -q "statically linked"; then
    log_ok "musl-gcc produces static binaries"
    "${TEST_DIR}/hello"
else
    log_err "musl-gcc did NOT produce a static binary!"
    file "${TEST_DIR}/hello"
    exit 1
fi
rm -rf "${TEST_DIR}"

# ═══════════════════════════════════════════════════════════
# Step 3: Install kernel headers into musl staging
# ═══════════════════════════════════════════════════════════
log_info "Installing kernel headers to staging..."
KERNEL_SRC="${PROJECT_ROOT}/kernel/linux-6.15.4"
if [ -d "${KERNEL_SRC}" ]; then
    make -C "${KERNEL_SRC}" headers_install \
        INSTALL_HDR_PATH="${MUSL_STAGING}/usr" 2>/dev/null
    log_ok "Kernel headers installed to staging"
else
    # Fallback: copy from host
    cp -a /usr/include/linux "${MUSL_STAGING}/usr/include/"
    cp -a /usr/include/asm "${MUSL_STAGING}/usr/include/" 2>/dev/null || true
    cp -a /usr/include/asm-generic "${MUSL_STAGING}/usr/include/"
    log_ok "Kernel headers copied from host"
fi

# ═══════════════════════════════════════════════════════════
# Step 4: Summary
# ═══════════════════════════════════════════════════════════
echo ""
log_phase "Phase 0 Complete"
echo "  musl-gcc:        $(which musl-gcc)"
echo "  musl version:    $(musl-gcc -v 2>&1 | grep version | head -1 || echo 'unknown')"
echo "  GCC backend:     $(gcc --version | head -1)"
echo "  Staging:         ${MUSL_STAGING}"
echo "  Kernel headers:  ${MUSL_STAGING}/usr/include/linux/"
echo ""
echo "  Run next: ./build/scripts/musl-phase1-libraries.sh"
echo ""
