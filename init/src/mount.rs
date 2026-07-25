// SPDX-License-Identifier: GPL-2.0-only
//
// mount.rs — Virtual filesystem assembly for early boot.
//
// This module runs before /proc exists, before logging is available,
// and before any other subsystem. Errors are propagated to main()
// which prints them directly to stderr (the only output channel
// available at this stage).
//
// Mount order matters:
//   1. /proc, /sys, /dev        — primary virtual filesystems
//   2. /tmp, /run               — writable scratch areas
//   3. /dev/pts, /dev/shm       — must come AFTER /dev is mounted
//   4. /sys/fs/cgroup            — must come AFTER /sys is mounted
//   5. /sys/fs/pstore            — kernel panic log preservation

use core::fmt;
use std::fs;
use std::path::Path;

use nix::errno::Errno;
use nix::mount::{MsFlags, mount};

// ─── Error Type ──────────────────────────────────────────

/// Every failure that can occur during early filesystem assembly.
/// Carries the path that failed and the underlying OS error.
pub enum MountError {
    MkdirFailed(&'static str, std::io::Error),
    MountFailed(&'static str, nix::Error),
}

impl fmt::Display for MountError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            MountError::MkdirFailed(path, e) => {
                write!(f, "mkdir {} failed: {}", path, e)
            }
            MountError::MountFailed(path, e) => {
                write!(f, "mount {} failed: {}", path, e)
            }
        }
    }
}

// ─── Public API ──────────────────────────────────────────

/// Create all mount points and mount every virtual filesystem
/// required for early boot. Idempotent: silently skips
/// filesystems that the kernel already mounted.
pub fn mount_all() -> Result<(), MountError> {
    // ── Phase 1: Primary mount points ────────────────────
    //
    // These directories may already exist in the initramfs.
    // create_dir_all is harmless if they do.
    mkdir("/proc")?;
    mkdir("/sys")?;
    mkdir("/dev")?;
    mkdir("/tmp")?;
    mkdir("/run")?;
    mkdir("/var")?;

    // ── Phase 2: Primary mounts ──────────────────────────
    //
    // /proc and /sys: no special flags needed.
    // /dev: MS_NOSUID prevents setuid binaries in /dev.
    mount_fs("/proc", "proc", MsFlags::empty())?;
    mount_fs("/sys", "sysfs", MsFlags::empty())?;
    mount_fs("/dev", "devtmpfs", MsFlags::MS_NOSUID)?;

    // /tmp and /run: fully locked down scratch areas.
    //   MS_NODEV  — no device nodes allowed
    //   MS_NOSUID — no setuid escalation
    //   MS_NOEXEC — no binary execution from tmpfs
    let scratch = MsFlags::MS_NODEV | MsFlags::MS_NOSUID | MsFlags::MS_NOEXEC;
    mount_fs("/tmp", "tmpfs", scratch)?;
    mount_fs("/run", "tmpfs", scratch)?;

    // ── Phase 3: Nested mounts ───────────────────────────
    //
    // CRITICAL: /dev/pts and /dev/shm directories must be
    // created AFTER /dev is mounted. Creating them before
    // mount would place them on the initramfs, then the
    // devtmpfs mount would hide them.
    mkdir("/dev/pts")?;
    mkdir("/dev/shm")?;
    mkdir("/sys/fs/cgroup")?;
    mkdir("/sys/fs/pstore")?;

    // /dev/pts: pseudo-terminal multiplexer (shell sessions).
    let noexec = MsFlags::MS_NOSUID | MsFlags::MS_NOEXEC;
    mount_fs("/dev/pts", "devpts", noexec)?;

    // /dev/shm: POSIX shared memory. Locked down like /tmp.
    mount_fs("/dev/shm", "tmpfs", scratch)?;

    // cgroup2 unified hierarchy — required for process
    // supervision, resource limits, and App Nap.
    mount_fs("/sys/fs/cgroup", "cgroup2", MsFlags::empty())?;

    // pstore: kernel panic log preservation across reboots.
    mount_fs("/sys/fs/pstore", "pstore", MsFlags::empty())?;

    Ok(())
}

// ─── Helpers ─────────────────────────────────────────────

/// Create a directory and all parents. Maps io::Error to MountError.
fn mkdir(path: &'static str) -> Result<(), MountError> {
    fs::create_dir_all(path).map_err(|e| MountError::MkdirFailed(path, e))
}

/// Mount a virtual filesystem. Silently succeeds if already mounted
/// (EBUSY). All other errors are propagated.
fn mount_fs(target: &'static str, fstype: &'static str, flags: MsFlags) -> Result<(), MountError> {
    match mount::<Path, Path, str, str>(None, Path::new(target), Some(fstype), flags, None) {
        Ok(()) => Ok(()),
        Err(Errno::EBUSY) => Ok(()), // already mounted — not an error
        Err(e) => Err(MountError::MountFailed(target, e)),
    }
}
