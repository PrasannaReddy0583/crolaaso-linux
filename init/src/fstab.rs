// SPDX-License-Identifier: GPL-2.0-only
//
// fstab.rs — Mount real filesystems from /etc/fstab.
//
// Runs AFTER virtual filesystems are mounted (mount.rs) and
// after logging is active. Parses /etc/fstab and mounts each
// entry that isn't already mounted.
//
// fstab format (6 fields, whitespace-separated):
//   <device>  <mountpoint>  <fstype>  <options>  <dump>  <pass>
//
// Device identifiers supported:
//   /dev/nvme0n1p2              — raw device path
//   PARTUUID=abc123-def456      — partition UUID (stable across reboots)
//   UUID=abc123-def456          — filesystem UUID
//
// Mount operations are best-effort. A missing device or
// unformatable filesystem is logged but never halts the boot.
// The root filesystem is always skipped (kernel mounted it).

use std::fs;
use std::path::Path;

use nix::errno::Errno;
use nix::mount::{MsFlags, mount};

use crate::log;

// ─── Configuration ───────────────────────────────────────

const FSTAB_PATH: &str = "/etc/fstab";

// ─── Public API ──────────────────────────────────────────

/// Parse /etc/fstab and mount every entry.
///
/// Skips:
///   - Comment lines (starting with #)
///   - Blank lines
///   - Virtual filesystems (proc, sysfs, devtmpfs, tmpfs, cgroup2)
///     which are handled by mount.rs
///   - The root filesystem (/) which the kernel already mounted
///   - Entries where the device doesn't exist yet
pub fn mount_all() {
    let content = match fs::read_to_string(FSTAB_PATH) {
        Ok(c) => c,
        Err(_) => {
            log::warn("No /etc/fstab — skipping real filesystem mounts");
            return;
        }
    };

    let mut mounted: u32 = 0;
    let mut skipped: u32 = 0;

    for line in content.lines() {
        let trimmed = line.trim();

        // Skip comments and blank lines.
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }

        let fields: Vec<&str> = trimmed.split_whitespace().collect();
        if fields.len() < 4 {
            log::warn(&format!("fstab: malformed line: {}", trimmed));
            continue;
        }

        let device = fields[0];
        let mountpoint = fields[1];
        let fstype = fields[2];
        let options = fields[3];

        // Skip virtual filesystems — already handled by mount.rs.
        if is_virtual_filesystem(fstype) {
            continue;
        }

        // Skip root filesystem — kernel already mounted it.
        if mountpoint == "/" {
            continue;
        }

        // Resolve device identifier to a real /dev/ path.
        let resolved_device = match resolve_device(device) {
            Some(d) => d,
            None => {
                log::warn(&format!("fstab: device not found: {}", device));
                skipped += 1;
                continue;
            }
        };

        // Parse mount options into flags.
        let flags = parse_mount_flags(options);

        // Create the mount point directory if it doesn't exist.
        if !Path::new(mountpoint).exists()
            && let Err(e) = fs::create_dir_all(mountpoint)
        {
            log::error(&format!("fstab: mkdir {} failed: {}", mountpoint, e));
            skipped += 1;
            continue;
        }

        // Skip if already mounted (check /proc/mounts).
        if is_already_mounted(mountpoint) {
            continue;
        }

        // Mount the filesystem.
        match mount::<str, str, str, str>(
            Some(resolved_device.as_str()),
            mountpoint,
            Some(fstype),
            flags,
            None,
        ) {
            Ok(()) => {
                log::ok(&format!("Mounted {} → {} ({})", device, mountpoint, fstype));
                mounted += 1;
            }
            Err(Errno::EBUSY) => {
                // Already mounted — not an error.
            }
            Err(e) => {
                log::error(&format!(
                    "fstab: mount {} → {} failed: {}",
                    device, mountpoint, e
                ));
                skipped += 1;
            }
        }
    }

    if mounted > 0 {
        log::ok(&format!("fstab: {} mounted", mounted));
    }
    if skipped > 0 {
        log::warn(&format!("fstab: {} entries skipped", skipped));
    }
}

// ─── Device Resolution ───────────────────────────────────

/// Resolve a fstab device specifier to a real /dev/ path.
///
/// Supports three formats:
///   /dev/nvme0n1p2         → returned as-is
///   PARTUUID=abc123...     → resolves via /dev/disk/by-partuuid/
///   UUID=abc123...         → resolves via /dev/disk/by-uuid/
fn resolve_device(spec: &str) -> Option<String> {
    if spec.starts_with('/') {
        // Raw device path — check if it exists.
        if Path::new(spec).exists() {
            return Some(spec.to_string());
        }
        return None;
    }

    if let Some(partuuid) = spec.strip_prefix("PARTUUID=") {
        let link = format!("/dev/disk/by-partuuid/{}", partuuid.to_lowercase());
        return resolve_symlink(&link);
    }

    if let Some(uuid) = spec.strip_prefix("UUID=") {
        let link = format!("/dev/disk/by-uuid/{}", uuid);
        return resolve_symlink(&link);
    }

    // Unknown format.
    log::warn(&format!("fstab: unknown device format: {}", spec));
    None
}

/// Follow a symlink in /dev/disk/ to get the real device path.
fn resolve_symlink(link: &str) -> Option<String> {
    match fs::canonicalize(link) {
        Ok(real) => Some(real.to_string_lossy().to_string()),
        Err(_) => None,
    }
}

// ─── Mount Flag Parsing ─────────────────────────────────

/// Parse a comma-separated mount options string into MsFlags.
///
/// Only handles the flags that the mount() syscall understands.
/// Filesystem-specific options (like "errors=remount-ro") are
/// passed as data to the filesystem driver, not as flags.
fn parse_mount_flags(options: &str) -> MsFlags {
    let mut flags = MsFlags::empty();

    for opt in options.split(',') {
        match opt.trim() {
            "ro" => flags |= MsFlags::MS_RDONLY,
            "nodev" => flags |= MsFlags::MS_NODEV,
            "nosuid" => flags |= MsFlags::MS_NOSUID,
            "noexec" => flags |= MsFlags::MS_NOEXEC,
            "noatime" => flags |= MsFlags::MS_NOATIME,
            "relatime" => flags |= MsFlags::MS_RELATIME,
            "sync" => flags |= MsFlags::MS_SYNCHRONOUS,
            "dirsync" => flags |= MsFlags::MS_DIRSYNC,
            // "rw", "defaults", and filesystem-specific options
            // are not flag-level — they're handled by the driver
            // or are implied (rw is the absence of MS_RDONLY).
            _ => {}
        }
    }

    flags
}

// ─── Helpers ─────────────────────────────────────────────

/// Check if a filesystem type is a virtual (pseudo) filesystem
/// that mount.rs handles separately.
fn is_virtual_filesystem(fstype: &str) -> bool {
    matches!(
        fstype,
        "proc" | "sysfs" | "devtmpfs" | "tmpfs" | "cgroup2" | "devpts" | "pstore"
    )
}

/// Check if a mountpoint is already mounted by reading /proc/mounts.
/// Returns false if /proc/mounts can't be read (e.g., /proc not mounted).
fn is_already_mounted(mountpoint: &str) -> bool {
    let mounts = match fs::read_to_string("/proc/mounts") {
        Ok(m) => m,
        Err(_) => return false,
    };

    // /proc/mounts format: "device mountpoint fstype options dump pass"
    // We check the second field (mountpoint) of each line.
    mounts
        .lines()
        .any(|line| line.split_whitespace().nth(1) == Some(mountpoint))
}
