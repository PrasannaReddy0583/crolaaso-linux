# Crolaaso Linux

A minimal, from-scratch Linux distribution designed for one laptop, one user,
and one purpose: real-time desktop computing with zero bloat.

## Philosophy

```
Every byte is deliberate. Every process is justified.
If it doesn't serve the user, it doesn't exist.
```

Crolaaso is not a general-purpose distribution. It is a hand-built operating
system that boots from a custom kernel directly to a Wayland compositor, with
no package manager, no systemd, no legacy compatibility layers.

## Architecture

```
┌─────────────────────────────────────────────┐
│              crolaaso-compositor             │  Wayland compositor (GPU-direct)
├─────────────────────────────────────────────┤
│  seatd │ pipewire │ iwd │ dbus │ chronyd   │  Supervised services
├─────────────────────────────────────────────┤
│              crolaaso-init (PID 1)          │  This repository
├─────────────────────────────────────────────┤
│           Linux 6.15.4-rt (PREEMPT_RT)     │  Custom kernel config
├─────────────────────────────────────────────┤
│              UEFI  (EFISTUB boot)          │  No bootloader
└─────────────────────────────────────────────┘
```

## Components

| Component | Language | Status | Description |
|-----------|----------|--------|-------------|
| **Kernel** | C (config only) | ✅ Built | Linux 6.15.4, universal x86_64 config |
| **crolaaso-init** | Rust | ✅ Built | PID 1: mount, services, shutdown, signal handling |
| **crolaaso-procmgr** | Rust | ✅ Built | cgroup v2 process manager, OOM protection, app-nap |
| **Base System** | C | ✅ Built | 45+ packages from source (bash, coreutils, curl, iwd, etc.) |
| **crolaaso-compositor** | Rust | 🔶 In Progress | Wayland compositor with GPU-direct rendering |
| **crolaaso-installer** | Rust | ⬜ Planned | UEFI-aware disk partitioner and OS installer |

## Building

### Prerequisites

- Rust toolchain (`rustup` with stable channel)
- `x86_64-unknown-linux-musl` target for static binaries
- QEMU for testing (`qemu-system-x86_64`)

### Build the init system

```bash
cd init
cargo build --release --target x86_64-unknown-linux-musl
```

The static binary is at `init/target/x86_64-unknown-linux-musl/release/crolaaso-init`.

### Test in QEMU

```bash
# Copy init binary to rootfs
cp init/target/x86_64-unknown-linux-musl/release/crolaaso-init \
   kernel/rootfs/usr/bin/

# Repack initramfs
cd kernel/rootfs
find . | cpio -H newc -o 2>/dev/null | gzip > ../initramfs.cpio.gz

# Boot
qemu-system-x86_64 \
    -kernel linux-6.15.4/arch/x86/boot/bzImage \
    -initrd initramfs.cpio.gz \
    -append "console=ttyS0 loglevel=3" \
    -nographic -m 512M -smp 2 -enable-kvm
```

## Repository Structure

```
crolaaso-linux/
├── init/                    ← PID 1 init system (Rust)
│   ├── Cargo.toml
│   └── src/
│       ├── main.rs          ← Boot orchestration and reap loop
│       ├── mount.rs         ← Virtual filesystem assembly
│       ├── log.rs           ← Timestamped boot logging
│       ├── setup.rs         ← Hostname, cgroups, kernel tuning
│       ├── service.rs       ← Service supervision (planned)
│       └── shutdown.rs      ← Signal handling (planned)
├── kernel/                  ← Kernel config and build artifacts (not tracked)
├── .gitignore
├── README.md
├── CONTRIBUTING.md
└── LICENSE
```

## Target Hardware

Lenovo IdeaPad — Tiger Lake platform:
- Intel Core i5-1135G7 (4C/8T)
- Intel Iris Xe Graphics (Gen12)
- Intel AX201 WiFi 6 (iwlwifi)
- NVMe SSD

## License

GPL-2.0-only — matching the Linux kernel license.
