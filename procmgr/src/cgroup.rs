// SPDX-License-Identifier: GPL-2.0-only
//
// cgroup.rs — cgroup v2 process placement.
//
// Init creates the tier hierarchy at boot:
//
//   /sys/fs/cgroup/crolaaso/
//   ├── critical/       ← PID 1, compositor, audio
//   ├── interactive/    ← Focused application
//   └── background/     ← Unfocused apps (CPU-capped 5%)
//
// This module moves processes between tiers by writing their
// PID to the appropriate cgroup.procs file. It also creates
// per-application sub-cgroups for fine-grained resource tracking.

use std::fs;

/// Base path for the Crolaaso cgroup hierarchy.
const CGROUP_BASE: &str = "/sys/fs/cgroup/crolaaso";

/// Valid tier names. Used for input validation.
const VALID_TIERS: &[&str] = &["critical", "interactive", "background"];

// ─── Public API ──────────────────────────────────────────

/// Move a process to a cgroup tier.
///
/// Writes the PID to `/sys/fs/cgroup/crolaaso/<tier>/cgroup.procs`.
/// Returns false if the write fails (process may have already exited,
/// or the tier doesn't exist).
pub fn move_to_tier(pid: i32, tier: &str) -> bool {
    if !VALID_TIERS.contains(&tier) {
        return false;
    }

    let procs_path = format!("{}/{}/cgroup.procs", CGROUP_BASE, tier);
    fs::write(&procs_path, format!("{}", pid)).is_ok()
}

/// Read which tier a PID currently belongs to.
///
/// Checks each tier's cgroup.procs file for the PID.
/// Returns None if the PID isn't in any Crolaaso tier
/// (system process managed by init directly).
pub fn current_tier(pid: i32) -> Option<&'static str> {
    let pid_str = format!("{}", pid);

    for tier in VALID_TIERS {
        let procs_path = format!("{}/{}/cgroup.procs", CGROUP_BASE, tier);
        if let Ok(content) = fs::read_to_string(&procs_path) {
            // Each line in cgroup.procs is a single PID.
            if content.lines().any(|line| line.trim() == pid_str) {
                return Some(tier);
            }
        }
    }

    None
}

/// Create a per-application sub-cgroup under a tier.
///
/// Example: `/sys/fs/cgroup/crolaaso/interactive/firefox-1234/`
///
/// This enables per-app resource tracking via cgroup stat files.
/// Optional — if creation fails, the app runs in the tier root.
pub fn create_app_cgroup(pid: i32, name: &str, tier: &str) -> bool {
    if !VALID_TIERS.contains(&tier) {
        return false;
    }

    let app_dir = format!("{}/{}/{}-{}", CGROUP_BASE, tier, name, pid);
    if fs::create_dir_all(&app_dir).is_err() {
        return false;
    }

    // Move the process into its dedicated sub-cgroup.
    let procs_path = format!("{}/cgroup.procs", app_dir);
    fs::write(&procs_path, format!("{}", pid)).is_ok()
}

/// Remove a per-application sub-cgroup after the process exits.
///
/// The cgroup directory can only be removed after all processes
/// inside it have exited. We attempt removal silently — if it
/// fails, the cgroup is empty and harmless.
pub fn remove_app_cgroup(pid: i32, name: &str, tier: &str) {
    let app_dir = format!("{}/{}/{}-{}", CGROUP_BASE, tier, name, pid);
    let _ = fs::remove_dir(&app_dir);
}

/// Read memory usage (in bytes) from a cgroup's memory.current file.
/// Returns 0 if the file can't be read.
pub fn read_memory_usage(pid: i32, name: &str, tier: &str) -> u64 {
    let path = format!("{}/{}/{}-{}/memory.current", CGROUP_BASE, tier, name, pid);
    fs::read_to_string(&path)
        .ok()
        .and_then(|s| s.trim().parse().ok())
        .unwrap_or(0)
}
