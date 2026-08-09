# Crolaaso Linux

A minimal, from-scratch Linux distribution built entirely from source — custom Rust init system, musl-linked userspace, EFISTUB direct boot, and zero dependencies on any existing distro.

## Philosophy

```
Every byte is deliberate. Every process is justified.
If it doesn't serve the user, it doesn't exist.
```

Crolaaso is not a fork. No packages are borrowed from Ubuntu, Arch, or Alpine. Every binary is compiled from upstream source tarballs against [musl libc](https://musl.libc.org/), producing a self-contained system with no external runtime dependencies.

## Architecture

```
┌─────────────────────────────────────────────────┐
│  Login Shell (bash)                             │
├─────────────────────────────────────────────────┤
│  iwd │ dhcpcd │ chronyd │ dbus │ udevd │ sshd  │  Supervised services
├─────────────────────────────────────────────────┤
│  crolaaso-procmgr          (Rust, static-pie)   │  Process manager + OOM guard
├─────────────────────────────────────────────────┤
│  crolaaso-init  (PID 1)    (Rust, static-pie)   │  Service supervisor + shutdown
├─────────────────────────────────────────────────┤
│  Linux 6.15.4              (PREEMPT, x86_64)    │  Custom kernel config
├─────────────────────────────────────────────────┤
│  UEFI EFISTUB                                   │  No bootloader
└─────────────────────────────────────────────────┘
```

## What's Inside

**49 packages compiled from source** across 5 build phases:

### Toolchain & Libraries (17)
musl 1.2.5 · linux-headers 6.15 · zlib · xz · bzip2 · zstd · openssl 3.5 · ncurses · readline · expat · pcre2 · libcap · libmnl · libnl · libell · libffi · libusb

### Core Userspace (20)
bash 5.2 · coreutils 9.6 (multicall, 103 commands) · util-linux 2.40 (63 commands) · grep · sed · gawk · findutils · diffutils · file · less · which · shadow (passwd, useradd, login, su) · procps-ng (ps, top, free, kill) · psmisc · tar · gzip · nano · htop · doas · patch

### System (7)
kmod · eudev · e2fsprogs · dosfstools · pciutils · usbutils · dbus

### Networking (7)
iproute2 · iputils · dhcpcd · iwd · curl · openssh · chrony

### Rootfs Assembly
Custom init (Rust) · process manager (Rust) · kernel + modules · Intel WiFi firmware · EFISTUB boot

## Init System

The init is written in **3,600 lines of Rust** — no C, no shell scripts at PID 1.

| Component | Lines | Purpose |
|-----------|-------|---------|
| `main.rs` | 365 | Boot sequence, supervisor loop, emergency shell |
| `service.rs` | 662 | TOML-based service definitions, dependency resolution, backoff restart |
| `mount.rs` | 122 | Virtual filesystem assembly (proc, sys, dev, cgroups) |
| `modules.rs` | 237 | Kernel module loading from `/etc/modules-load.d/` |
| `shutdown.rs` | 179 | Signal-driven graceful shutdown (SIGTERM→off, SIGUSR1→reboot) |
| `sysctl.rs` | 213 | Kernel tunable application (BBR, swappiness, security) |
| `setup.rs` | 210 | Hostname, cgroup tiers, runtime directories |
| `fstab.rs` | 239 | `/etc/fstab` parsing and mounting |

## Build System

Everything is built by 6 shell scripts that download, configure, and compile each package:

```bash
# Build everything from scratch (takes ~45 minutes)
su -c './build/scripts/musl-build-all.sh'

# Assemble the rootfs
su -c './build/scripts/musl-phase5-rootfs.sh'

# Create bootable disk image
su -c './boot/disk-image.sh --rootfs build/musl/rootfs'

# Write to disk
su -c 'dd if=boot/_crolaaso-disk.img of=/dev/sdX bs=4M status=progress && sync'
```

### Build Phases

| Phase | Script | What it does |
|-------|--------|-------------|
| 0 | `musl-phase0-toolchain.sh` | Install musl-gcc cross compiler + kernel headers |
| 1 | `musl-phase1-libraries.sh` | Build 15 static libraries (zlib, openssl, ncurses, ...) |
| 2 | `musl-phase2-userspace.sh` | Build core commands (bash, coreutils, util-linux, ...) |
| 3 | `musl-phase3-system.sh` | Build system tools (kmod, eudev, e2fsprogs, ...) |
| 4 | `musl-phase4-networking.sh` | Build network stack (iproute2, iwd, curl, openssh, ...) |
| 5 | `musl-phase5-rootfs.sh` | Assemble rootfs, install kernel, firmware, services |

## Binary Statistics

| | Count |
|---|---|
| Static binaries (no runtime deps) | 102 |
| Dynamic binaries (musl `libc.so` only) | 141 |
| Total ELF binaries | 275 |
| Coreutils symlinks | 103 |
| Rootfs size | ~2.2 GB (2 GB is kernel modules) |

## Boot Sequence

1. UEFI loads `vmlinuz-crolaaso` directly (EFISTUB — no GRUB)
2. Kernel mounts root filesystem
3. `crolaaso-init` (PID 1) starts:
   - Mounts `/proc`, `/sys`, `/dev`, cgroups
   - Sets hostname, applies sysctl tunables
   - Loads kernel modules from `/etc/modules-load.d/`
   - Starts services in dependency order
   - Spawns login shell on console
4. `udevd` + `udevadm trigger` coldplug hardware (WiFi, GPU, etc.)
5. `dhcpcd` gets network, `iwd` connects WiFi, `chronyd` syncs time

## Requirements

- x86_64 UEFI system
- Build host: any Linux with GCC, make, musl-gcc, and Rust toolchain
- ~5 GB disk space for build, ~2.5 GB for final image

## Project Structure

```
crolaaso-linux/
├── init/                    # PID 1 init system (Rust)
│   └── src/                 # 8 modules, 2320 lines
├── procmgr/                 # Process manager (Rust)
│   └── src/                 # 6 modules, 1299 lines
├── build/
│   ├── scripts/             # 6 musl build scripts
│   ├── sources/             # 49 source tarballs
│   └── musl/                # staging → rootfs pipeline
├── kernel/
│   └── linux-6.15.4/        # Kernel source + .config
├── boot/
│   ├── disk-image.sh        # GPT/EFI disk image creator
│   └── qemu-boot.sh         # QEMU testing
├── services/                # Service configs + first-boot
└── docs/                    # 18 design documents
```

## License

GPL-2.0-only
