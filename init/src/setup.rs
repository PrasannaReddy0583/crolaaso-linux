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

// ─── Kernel Tuning ───────────────────────────────────────

/// Apply sysctl-equivalent tunables by writing to /proc/sys/.
///
/// These are best-effort: if a tunable doesn't exist on this
/// kernel version, we log a warning and continue.
pub fn tune_kernel() {
    let tunables: &[(&str, &str, &str)] = &[
        // Use BBR congestion control for better throughput.
        (
            "/proc/sys/net/ipv4/tcp_congestion_control",
            "bbr",
            "TCP congestion: bbr",
        ),
        // Minimize swapping — keep working set in RAM.
        ("/proc/sys/vm/swappiness", "1", "Swappiness: 1"),
        // Raise inotify limit for file managers and IDEs.
        (
            "/proc/sys/fs/inotify/max_user_watches",
            "524288",
            "inotify watches: 524288",
        ),
    ];

    for (path, value, label) in tunables {
        if write_file(path, value) {
            log::ok(label);
        } else {
            log::warn(&format!("Cannot set {}", path));
        }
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
fn write_file(path: &str, value: &str) -> bool {
    fs::write(path, value).is_ok()
}
