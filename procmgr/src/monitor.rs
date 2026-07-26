// SPDX-License-Identifier: GPL-2.0-only
//
// monitor.rs — System and per-process resource monitoring.
//
// Reads /proc pseudo-files to gather CPU and memory statistics.
// All reads use fixed-size stack buffers. The monitor keeps the
// previous sample so it can compute CPU percentages as deltas.
//
// /proc files used:
//   /proc/stat          → system-wide CPU jiffies
//   /proc/meminfo       → total and available memory
//   /proc/[pid]/stat    → per-process CPU jiffies (fields 14, 15)
//   /proc/[pid]/statm   → per-process resident pages (field 2)
//   /proc/[pid]/comm    → process name (single line)

use std::fs::File;
use std::io::Read;

// ─── System Stats ────────────────────────────────────────

/// Snapshot of system-wide resource usage.
#[derive(Clone, Default)]
pub struct SystemSnapshot {
    /// Total CPU jiffies across all cores (user+nice+system+idle+...).
    pub total_jiffies: u64,
    /// Busy jiffies (total minus idle and iowait).
    pub busy_jiffies: u64,
    /// Total physical memory in kB.
    pub mem_total_kb: u64,
    /// Available memory in kB (MemAvailable from kernel).
    pub mem_available_kb: u64,
    /// Swap used in kB.
    pub swap_used_kb: u64,
}

/// Read a system-wide snapshot from /proc.
pub fn read_system() -> SystemSnapshot {
    let mut snap = SystemSnapshot::default();

    // ── CPU from /proc/stat ──────────────────────────────
    //
    // First line: "cpu  user nice system idle iowait irq softirq steal guest guest_nice"
    // We sum all fields for total, and subtract idle+iowait for busy.
    if let Some(text) = read_proc_file("/proc/stat", 512)
        && let Some(cpu_line) = text.lines().next()
    {
        let fields: Vec<u64> = cpu_line
            .split_whitespace()
            .skip(1) // skip "cpu"
            .filter_map(|f| f.parse().ok())
            .collect();

        if fields.len() >= 5 {
            snap.total_jiffies = fields.iter().sum();
            // idle = fields[3], iowait = fields[4]
            snap.busy_jiffies = snap.total_jiffies - fields[3] - fields[4];
        }
    }

    // ── Memory from /proc/meminfo ────────────────────────
    //
    // Lines:  "MemTotal:       8192000 kB"
    //         "MemAvailable:   4096000 kB"
    //         "SwapTotal:      2048000 kB"
    //         "SwapFree:       2048000 kB"
    if let Some(text) = read_proc_file("/proc/meminfo", 2048) {
        let mut swap_total: u64 = 0;
        let mut swap_free: u64 = 0;

        for line in text.lines() {
            if let Some(val) = parse_meminfo_kb(line) {
                if line.starts_with("MemTotal:") {
                    snap.mem_total_kb = val;
                } else if line.starts_with("MemAvailable:") {
                    snap.mem_available_kb = val;
                } else if line.starts_with("SwapTotal:") {
                    swap_total = val;
                } else if line.starts_with("SwapFree:") {
                    swap_free = val;
                }
            }
        }

        snap.swap_used_kb = swap_total.saturating_sub(swap_free);
    }

    snap
}

/// Compute the CPU usage percentage between two snapshots.
///
/// Returns 0.0 if either snapshot is invalid or no time has passed.
pub fn cpu_percentage(prev: &SystemSnapshot, curr: &SystemSnapshot) -> f32 {
    let total_delta = curr.total_jiffies.saturating_sub(prev.total_jiffies);
    if total_delta == 0 {
        return 0.0;
    }
    let busy_delta = curr.busy_jiffies.saturating_sub(prev.busy_jiffies);
    (busy_delta as f32 / total_delta as f32) * 100.0
}

// ─── Per-Process Stats ───────────────────────────────────

/// Snapshot of a single process's resource usage.
#[derive(Clone, Default)]
pub struct ProcessSnapshot {
    pub pid: i32,
    /// CPU jiffies consumed (utime + stime from /proc/[pid]/stat).
    pub cpu_jiffies: u64,
    /// Resident set size in pages (from /proc/[pid]/statm).
    pub rss_pages: u64,
}

/// Read the CPU and memory snapshot for a single process.
/// Returns None if the process no longer exists.
pub fn read_process(pid: i32) -> Option<ProcessSnapshot> {
    let mut snap = ProcessSnapshot {
        pid,
        ..Default::default()
    };

    // ── CPU jiffies from /proc/[pid]/stat ────────────────
    //
    // Format: "pid (comm) state ppid ... utime stime ..."
    // Fields are space-separated AFTER the comm field (which
    // can contain spaces and parentheses).
    //
    // utime = field index 13 (0-based after splitting past comm)
    // stime = field index 14
    let stat_path = format!("/proc/{}/stat", pid);
    let stat_text = read_proc_file(&stat_path, 512)?;

    // Skip past the comm field by finding the closing ')'.
    let after_comm = stat_text.rfind(')')?;
    let remainder = &stat_text[after_comm + 2..]; // skip ") "
    let fields: Vec<&str> = remainder.split_whitespace().collect();

    // After comm: field 0 = state, 1 = ppid, ..., 11 = utime, 12 = stime
    if fields.len() > 12 {
        let utime: u64 = fields[11].parse().unwrap_or(0);
        let stime: u64 = fields[12].parse().unwrap_or(0);
        snap.cpu_jiffies = utime + stime;
    }

    // ── RSS from /proc/[pid]/statm ───────────────────────
    //
    // Format: "total_pages resident shared text lib data dirty"
    // We want field 1 (resident).
    let statm_path = format!("/proc/{}/statm", pid);
    if let Some(statm_text) = read_proc_file(&statm_path, 128)
        && let Some(rss_str) = statm_text.split_whitespace().nth(1)
    {
        snap.rss_pages = rss_str.parse().unwrap_or(0);
    }

    Some(snap)
}

/// Compute per-process CPU percentage given system jiffies delta.
pub fn process_cpu_pct(
    prev: &ProcessSnapshot,
    curr: &ProcessSnapshot,
    total_jiffies_delta: u64,
) -> f32 {
    if total_jiffies_delta == 0 {
        return 0.0;
    }
    let proc_delta = curr.cpu_jiffies.saturating_sub(prev.cpu_jiffies);
    (proc_delta as f32 / total_jiffies_delta as f32) * 100.0
}

/// Read the process name from /proc/[pid]/comm.
pub fn read_process_name(pid: i32) -> String {
    let path = format!("/proc/{}/comm", pid);
    read_proc_file(&path, 64)
        .map(|s| s.trim().to_string())
        .unwrap_or_else(|| "unknown".to_string())
}

/// Convert resident pages to megabytes.
/// Page size on x86_64 is always 4096 bytes.
pub fn pages_to_mb(pages: u64) -> u64 {
    (pages * 4096) / (1024 * 1024)
}

// ─── Helpers ─────────────────────────────────────────────

/// Read a /proc file into a String using a stack buffer.
/// Returns None if the file doesn't exist or can't be read.
fn read_proc_file(path: &str, max: usize) -> Option<String> {
    let mut f = File::open(path).ok()?;
    let mut buf = vec![0u8; max];
    let n = f.read(&mut buf).ok()?;
    if n == 0 {
        return None;
    }
    std::str::from_utf8(&buf[..n]).ok().map(|s| s.to_string())
}

/// Parse a line like "MemTotal:    8192000 kB" into 8192000.
fn parse_meminfo_kb(line: &str) -> Option<u64> {
    line.split_whitespace().nth(1)?.parse().ok()
}
