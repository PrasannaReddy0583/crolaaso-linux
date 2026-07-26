// SPDX-License-Identifier: GPL-2.0-only
//
// oom.rs — Memory pressure detection and OOM management.
//
// Uses Linux Pressure Stall Information (PSI) to detect memory
// pressure before the kernel's OOM killer activates. This gives
// us the opportunity to:
//
//   1. Warn the user via the compositor
//   2. Kill the largest background app (user-space OOM)
//   3. Prevent the kernel from randomly killing the compositor
//
// PSI file: /proc/pressure/memory
// Format:   "some avg10=X.XX avg60=X.XX avg300=X.XX total=XXXXX"
//           "full avg10=X.XX avg60=X.XX avg300=X.XX total=XXXXX"
//
// Thresholds:
//   some avg10 >  5  → WARNING  (processes waiting for memory)
//   some avg10 > 25  → CRITICAL (significant pressure)
//   full avg10 > 10  → EMERGENCY (all processes stalled)

use std::fs::File;
use std::io::Read;
use std::time::Instant;

use crate::protocol::AppSuggestion;

// ─── Pressure Levels ─────────────────────────────────────

/// Memory pressure classification.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PressureLevel {
    /// No pressure. System is healthy.
    Ok,
    /// Processes are occasionally waiting for memory.
    Warning,
    /// Significant memory contention. Should warn user.
    Critical,
    /// All processes stalled on memory. Must kill something.
    Emergency,
}

impl PressureLevel {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::Warning => "warning",
            Self::Critical => "critical",
            Self::Emergency => "emergency",
        }
    }
}

// ─── OOM Manager ─────────────────────────────────────────

/// Tracks memory pressure state and enforces kill policy.
pub struct OomManager {
    /// When we last sent a warning to the compositor.
    /// We wait 10 seconds after a warning before killing.
    last_warning: Option<Instant>,

    /// Grace period between warning and kill (seconds).
    grace_secs: u64,
}

impl OomManager {
    pub fn new() -> Self {
        Self {
            last_warning: None,
            grace_secs: 10,
        }
    }

    /// Read current memory pressure from PSI.
    pub fn check_pressure(&self) -> PressureLevel {
        let (some_avg10, full_avg10) = match read_psi() {
            Some(v) => v,
            None => return PressureLevel::Ok,
        };

        if full_avg10 > 10.0 {
            PressureLevel::Emergency
        } else if some_avg10 > 25.0 {
            PressureLevel::Critical
        } else if some_avg10 > 5.0 {
            PressureLevel::Warning
        } else {
            PressureLevel::Ok
        }
    }

    /// Record that a warning was sent to the compositor.
    pub fn mark_warned(&mut self) {
        self.last_warning = Some(Instant::now());
    }

    /// Check if the grace period has elapsed since the last warning.
    ///
    /// Returns true if we should proceed with killing a process.
    /// Returns false if we should wait longer (or never warned).
    pub fn grace_expired(&self) -> bool {
        match self.last_warning {
            Some(t) => t.elapsed().as_secs() >= self.grace_secs,
            None => false,
        }
    }

    /// Reset state after pressure subsides.
    pub fn clear(&mut self) {
        self.last_warning = None;
    }

    /// Score a tracked application for OOM priority.
    ///
    /// Lower score = safer from being killed.
    /// Critical tier gets score 0 (never killed).
    /// Background apps get 500 + mem_mb (biggest background = first to die).
    pub fn score(tier: &str, mem_mb: u64) -> u64 {
        match tier {
            "critical" => 0,
            "interactive" => 100 + mem_mb,
            "background" => 500 + mem_mb,
            _ => 1000 + mem_mb,
        }
    }

    /// Pick the best kill candidate from a list of apps.
    ///
    /// Returns the PID of the highest-scoring (most expendable)
    /// process. Returns None if all processes are in the critical
    /// tier (we never kill compositor or audio).
    pub fn pick_victim(apps: &[(i32, String, String, u64)]) -> Option<(i32, String)> {
        let mut best_score: u64 = 0;
        let mut victim: Option<(i32, String)> = None;

        for (pid, name, tier, mem_mb) in apps {
            // Never kill critical tier processes.
            if tier == "critical" {
                continue;
            }

            let s = Self::score(tier, *mem_mb);
            if s > best_score {
                best_score = s;
                victim = Some((*pid, name.clone()));
            }
        }

        victim
    }

    /// Build the suggestion list for a MemoryWarning event.
    ///
    /// Returns the top 3 memory consumers from background tier.
    pub fn build_suggestions(apps: &[(i32, String, String, u64)]) -> Vec<AppSuggestion> {
        let mut background: Vec<_> = apps
            .iter()
            .filter(|(_, _, tier, _)| tier == "background")
            .collect();

        // Sort by memory descending.
        background.sort_by_key(|b| std::cmp::Reverse(b.3));

        background
            .iter()
            .take(3)
            .map(|(pid, name, _, mem_mb)| AppSuggestion {
                pid: *pid,
                name: name.clone(),
                mem_mb: *mem_mb,
            })
            .collect()
    }
}

// ─── PSI Reader ──────────────────────────────────────────

/// Read /proc/pressure/memory and extract avg10 values.
///
/// Returns (some_avg10, full_avg10) or None if unreadable.
fn read_psi() -> Option<(f32, f32)> {
    let mut f = File::open("/proc/pressure/memory").ok()?;
    let mut buf = [0u8; 256];
    let n = f.read(&mut buf).ok()?;
    if n == 0 {
        return None;
    }

    let text = std::str::from_utf8(&buf[..n]).ok()?;
    let mut some_avg10: f32 = 0.0;
    let mut full_avg10: f32 = 0.0;

    for line in text.lines() {
        // Format: "some avg10=0.00 avg60=0.00 avg300=0.00 total=0"
        let avg10_val = line
            .split_whitespace()
            .find(|s| s.starts_with("avg10="))
            .and_then(|s| s.strip_prefix("avg10="))
            .and_then(|s| s.parse::<f32>().ok());

        if let Some(val) = avg10_val {
            if line.starts_with("some") {
                some_avg10 = val;
            } else if line.starts_with("full") {
                full_avg10 = val;
            }
        }
    }

    Some((some_avg10, full_avg10))
}
