// SPDX-License-Identifier: GPL-2.0-only
//
// sysctl.rs — Apply kernel tunables from configuration files.
//
// Reads sysctl values from /etc/sysctl.conf and /etc/sysctl.d/*.conf,
// then writes each to the corresponding /proc/sys/ path.
//
// Format (matches sysctl.conf(5)):
//   key = value
//   # comment
//   ; comment (alternative)
//
// Key format: dotted notation is converted to path:
//   net.ipv4.tcp_congestion_control → /proc/sys/net/ipv4/tcp_congestion_control
//
// All operations are best-effort. Missing /proc/sys/ entries
// are logged as warnings (common when a kernel lacks a feature)
// but never halt the boot.

use std::fs;

use crate::log;

// ─── Configuration ───────────────────────────────────────

const SYSCTL_CONF: &str = "/etc/sysctl.conf";
const SYSCTL_DIR: &str = "/etc/sysctl.d";

// ─── Public API ──────────────────────────────────────────

/// Apply all sysctl values from config files, then apply
/// Crolaaso's hardcoded defaults for any keys not already set.
pub fn apply_all() {
    let mut applied = Vec::new();

    // Read user-defined sysctls from config files.
    apply_from_file(SYSCTL_CONF, &mut applied);
    apply_from_dir(SYSCTL_DIR, &mut applied);

    // Apply Crolaaso defaults for any keys not overridden
    // by user config files. This ensures sane defaults even
    // if the user provides no sysctl configuration at all.
    apply_defaults(&applied);
}

// ─── File Parsing ────────────────────────────────────────

/// Parse a single sysctl.conf file and apply each key=value pair.
fn apply_from_file(path: &str, applied: &mut Vec<String>) {
    let content = match fs::read_to_string(path) {
        Ok(c) => c,
        Err(_) => return, // File doesn't exist — normal on minimal systems.
    };

    for line in content.lines() {
        let trimmed = line.trim();

        // Skip comments and blank lines.
        if trimmed.is_empty() || trimmed.starts_with('#') || trimmed.starts_with(';') {
            continue;
        }

        // Split on first '=' to get key and value.
        let Some((key, value)) = trimmed.split_once('=') else {
            log::warn(&format!("sysctl: malformed line: {}", trimmed));
            continue;
        };

        let key = key.trim();
        let value = value.trim();

        if apply_one(key, value) {
            applied.push(key.to_string());
        }
    }
}

/// Read all .conf files from a sysctl.d directory.
fn apply_from_dir(dir: &str, applied: &mut Vec<String>) {
    let entries = match fs::read_dir(dir) {
        Ok(e) => e,
        Err(_) => return,
    };

    // Sort entries to ensure deterministic application order.
    // Files are typically named with numeric prefixes (e.g., 99-crolaaso.conf)
    // so lexicographic order matches intended priority.
    let mut paths: Vec<_> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|e| e == "conf"))
        .collect();
    paths.sort();

    for path in paths {
        if let Some(s) = path.to_str() {
            apply_from_file(s, applied);
        }
    }
}

// ─── Defaults ────────────────────────────────────────────

/// Apply Crolaaso's recommended kernel tunables for keys
/// that weren't already set by user config files.
///
/// Each tunable includes a comment explaining why it's set.
fn apply_defaults(already_applied: &[String]) {
    let defaults: &[(&str, &str, &str)] = &[
        // ── Network ──────────────────────────────────────
        //
        // BBR congestion control: Google's algorithm that
        // achieves higher throughput and lower latency than
        // the default CUBIC, especially on lossy links (WiFi).
        (
            "net.ipv4.tcp_congestion_control",
            "bbr",
            "TCP congestion: bbr",
        ),
        // ── Memory ───────────────────────────────────────
        //
        // Swappiness=10: strongly prefer killing background
        // apps (via procmgr OOM) over swapping to SSD.
        // Default is 60, which swaps too aggressively for
        // a desktop system with active memory management.
        ("vm.swappiness", "10", "Swappiness: 10"),
        //
        // VFS cache pressure=50: keep filesystem metadata
        // (dentries, inodes) in cache longer. Default is 100.
        // Lower values improve file browsing and build times
        // because directory listings stay cached.
        ("vm.vfs_cache_pressure", "50", "VFS cache pressure: 50"),
        // ── Filesystem ───────────────────────────────────
        //
        // Raise inotify limit for file managers, IDEs, and
        // build systems that watch thousands of files.
        // Default is 8192, which is too low for modern
        // development workflows (Rust's cargo watch alone
        // can exhaust the default).
        (
            "fs.inotify.max_user_watches",
            "524288",
            "inotify watches: 524288",
        ),
        // ── Security ─────────────────────────────────────
        //
        // Restrict dmesg to root. Kernel log messages can
        // leak memory addresses useful for exploit development.
        ("kernel.dmesg_restrict", "1", "dmesg restricted to root"),
        //
        // Restrict kernel pointer exposure in /proc.
        // Without this, /proc/kallsyms leaks kernel addresses
        // that help attackers bypass KASLR.
        ("kernel.kptr_restrict", "1", "Kernel pointers restricted"),
        //
        // Enable process grouping by session. The scheduler
        // gives each terminal session equal CPU share, so a
        // parallel make -j64 doesn't starve the compositor.
        (
            "kernel.sched_autogroup_enabled",
            "1",
            "Scheduler autogroup: on",
        ),
    ];

    let mut count: u32 = 0;
    for (key, value, label) in defaults {
        // Don't override user-specified values.
        if already_applied.iter().any(|k| k == key) {
            continue;
        }

        if apply_one(key, value) {
            log::ok(label);
            count += 1;
        }
    }

    if count > 0 {
        log::ok(&format!("Applied {} kernel tunables", count));
    }
}

// ─── Internals ───────────────────────────────────────────

/// Write a single sysctl value to /proc/sys/.
///
/// Converts dotted key notation to a filesystem path:
///   net.ipv4.tcp_congestion_control → /proc/sys/net/ipv4/tcp_congestion_control
///
/// Returns true if the write succeeded.
fn apply_one(key: &str, value: &str) -> bool {
    // Validate key: only alphanumeric, dots, and underscores.
    // This prevents path traversal attacks via crafted config files
    // (e.g., "../../etc/shadow" would be rejected).
    if !key
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '_')
    {
        log::error(&format!("sysctl: invalid key: {}", key));
        return false;
    }

    let path = format!("/proc/sys/{}", key.replace('.', "/"));

    match fs::write(&path, value) {
        Ok(()) => true,
        Err(e) => {
            log::warn(&format!("sysctl: {} = {} failed: {}", key, value, e));
            false
        }
    }
}
