// SPDX-License-Identifier: GPL-2.0-only
//
// setup.rs — Post-mount system configuration.
//
// Everything in this module runs AFTER /proc, /sys, and /dev
// are mounted and logging is active. Operations here are
// best-effort: failures are logged but never halt the boot.
//
// Responsibilities:
//   - Print hardware summary (kernel, RAM, CPUs)
//   - Set hostname from /etc/hostname
//   - Create cgroup v2 tiers for process management
//   - Apply kernel tunables (sysctl equivalent)

use std::fs::{self, File};
use std::io::Read;

use crate::log;

// ─── System Information ──────────────────────────────────

/// Print kernel version, RAM, CPU count, and PREEMPT_RT status.
pub fn print_system_info() {
    print_kernel();
    print_memory();
    print_cpus();
}

/// Read /proc/version and extract the kernel version string.
///
/// Format: "Linux version 6.15.4-rt... (gcc ...) #1 SMP PREEMPT_RT ..."
///                        ^^^^^^^ word at index 2
fn print_kernel() {
    let text = match read_file("/proc/version", 256) {
        Some(t) => t,
        None => {
            log::error("Cannot read /proc/version");
            return;
        }
    };

    let version = text.split_whitespace().nth(2).unwrap_or("unknown");
    log::ok(&format!("Kernel: {}", version));

    if text.contains("PREEMPT_RT") {
        log::ok("PREEMPT_RT active");
    } else {
        log::warn("PREEMPT_RT not detected");
    }
}

/// Read the first line of /proc/meminfo (MemTotal).
fn print_memory() {
    if let Some(text) = read_file("/proc/meminfo", 256)
        && let Some(line) = text.lines().next()
    {
        log::ok(line.trim());
    }
}

/// Count "processor" entries in /proc/cpuinfo.
fn print_cpus() {
    if let Some(text) = read_file("/proc/cpuinfo", 8192) {
        let n = text.matches("processor").count();
        log::ok(&format!("CPUs: {}", n));
    }
}

// ─── Hostname ────────────────────────────────────────────

const DEFAULT_HOSTNAME: &str = "crolaaso";

/// Set the system hostname from /etc/hostname.
/// Falls back to "crolaaso" if the file is missing, empty,
/// contains invalid UTF-8, or the sethostname() call fails.
pub fn set_hostname() {
    let name = read_file("/etc/hostname", 256)
        .and_then(|s| {
            let trimmed = s.trim().to_string();
            if trimmed.is_empty() {
                None
            } else {
                Some(trimmed)
            }
        })
        .unwrap_or_else(|| DEFAULT_HOSTNAME.to_string());

    match nix::unistd::sethostname(&name) {
        Ok(()) => log::ok(&format!("Hostname: {}", name)),
        Err(e) => log::error(&format!("sethostname failed: {}", e)),
    }
}

// ─── cgroup v2 Tiers ─────────────────────────────────────

/// Create the Crolaaso process hierarchy under cgroup v2.
///
/// ```text
/// /sys/fs/cgroup/
/// └── crolaaso/
///     ├── critical/       ← PID 1, compositor, audio (no limits)
///     ├── interactive/    ← Focused application (high priority)
///     └── background/     ← Unfocused apps (CPU-capped at 5%)
/// ```
pub fn create_cgroup_tiers() {
    let base = "/sys/fs/cgroup/crolaaso";

    // Create tier directories.
    for dir in &[
        base,
        &format!("{}/critical", base),
        &format!("{}/interactive", base),
        &format!("{}/background", base),
    ] {
        if let Err(e) = fs::create_dir_all(dir) {
            log::error(&format!("cgroup mkdir {} failed: {}", dir, e));
            return;
        }
    }

    // Enable cpu, memory, and pids controllers on the subtree.
    let control = format!("{}/cgroup.subtree_control", base);
    if write_file(&control, "+cpu +memory +pids") {
        log::ok("cgroup v2 tiers: critical / interactive / background");
    }

    // Cap background tier to 5% CPU (5000 / 100000 microseconds).
    let cpu_max = format!("{}/background/cpu.max", base);
    write_file(&cpu_max, "5000 100000");
}

// ─── Runtime Directories ─────────────────────────────────

/// Create directories on tmpfs that services expect at startup.
///
/// /run is a tmpfs that's empty after each boot. Services need
/// specific directories to exist before they can create their
/// socket files and PID files.
pub fn create_runtime_dirs() {
    // XDG_RUNTIME_DIR for the session user (UID 1000).
    // PipeWire and WirePlumber refuse to start without this.
    // Mode 700 + owned by user:user per the XDG Base Directory spec.
    create_owned_dir("/run/user/1000", 1000, 1000, 0o700);

    // procmgr Unix socket directory.
    create_owned_dir("/run/crolaaso", 0, 0, 0o755);

    // D-Bus system bus socket directory.
    create_owned_dir("/run/dbus", 0, 0, 0o755);

    // Service log directory (on persistent storage, not tmpfs,
    // but create it here in case /var/log doesn't exist yet).
    let _ = fs::create_dir_all("/var/log/services");

    // FHS 3.0 compatibility: /var/run must be a symlink to /run,
    // and /var/lock must be a symlink to /run/lock. Many userspace
    // programs (iwd's ell library, udev) hardcode /var/run paths.
    let _ = fs::create_dir_all("/run/lock");
    // Remove /var/run if it's a real directory (from the rootfs)
    // so we can replace it with a symlink.
    let _ = fs::remove_dir("/var/run");
    let _ = std::os::unix::fs::symlink("/run", "/var/run");
    let _ = fs::remove_dir("/var/lock");
    let _ = std::os::unix::fs::symlink("/run/lock", "/var/lock");

    log::ok("Runtime directories created");
}

/// Create a directory with specific ownership and permissions.
/// Uses chown() syscall to set owner. Errors are logged but
/// never halt the boot.
fn create_owned_dir(path: &str, uid: u32, gid: u32, mode: u32) {
    if let Err(e) = fs::create_dir_all(path) {
        log::warn(&format!("mkdir {} failed: {}", path, e));
        return;
    }

    // Set ownership.
    let uid_nix = nix::unistd::Uid::from_raw(uid);
    let gid_nix = nix::unistd::Gid::from_raw(gid);
    if let Err(e) = nix::unistd::chown(path, Some(uid_nix), Some(gid_nix)) {
        log::warn(&format!("chown {} to {}:{} failed: {}", path, uid, gid, e));
    }

    // Set permissions.
    use std::os::unix::fs::PermissionsExt;
    let perms = std::fs::Permissions::from_mode(mode);
    if let Err(e) = fs::set_permissions(path, perms) {
        log::warn(&format!("chmod {} to {:o} failed: {}", path, mode, e));
    }
}

// ─── File I/O Helpers ────────────────────────────────────

/// Read up to `max` bytes from a file into a heap-allocated String.
/// Returns None if the file doesn't exist, is empty, or isn't valid UTF-8.
fn read_file(path: &str, max: usize) -> Option<String> {
    let mut f = File::open(path).ok()?;
    let mut buf = vec![0u8; max];
    let n = f.read(&mut buf).ok()?;
    if n == 0 {
        return None;
    }
    std::str::from_utf8(&buf[..n]).ok().map(|s| s.to_string())
}

/// Write a string to a file. Returns true on success.
pub fn write_file(path: &str, value: &str) -> bool {
    fs::write(path, value).is_ok()
}
