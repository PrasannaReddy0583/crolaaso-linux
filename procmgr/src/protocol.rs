// SPDX-License-Identifier: GPL-2.0-only
//
// protocol.rs — IPC message types between compositor and procmgr.
//
// All communication flows through a Unix domain socket using
// newline-delimited JSON. Each message is a single JSON object
// terminated by '\n'. This file defines the Rust types that
// serialize/deserialize those messages.
//
// Design constraint: all types must be simple (String, i32, bool,
// Vec) so the compositor can implement them without pulling in
// this crate as a dependency.

use serde::{Deserialize, Serialize};

// ─── Compositor → Procmgr ────────────────────────────────

/// Commands sent by the compositor to the process manager.
/// Dispatched by the IPC handler in ipc.rs.
#[derive(Debug, Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
pub enum Command {
    /// Launch a new application in the specified cgroup tier.
    Launch {
        exec: String,
        #[serde(default)]
        args: Vec<String>,
        #[serde(default = "default_tier")]
        tier: String,
    },

    /// Notify procmgr that an application gained or lost focus.
    /// Triggers cgroup migration (App Nap).
    FocusChanged { pid: i32, focused: bool },

    /// Request that procmgr terminate an application.
    KillApp { pid: i32 },

    /// Request the current application list with resource usage.
    ListApps,

    /// Request system-wide resource statistics.
    GetStats,
}

fn default_tier() -> String {
    "interactive".to_string()
}

// ─── Procmgr → Compositor ────────────────────────────────

/// Events sent from the process manager to the compositor.
#[derive(Debug, Serialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum Event {
    /// An application was successfully launched.
    AppStarted { pid: i32, name: String },

    /// A tracked application exited (naturally or killed).
    AppExited { pid: i32, name: String, status: i32 },

    /// System memory is under pressure. The compositor should
    /// warn the user or offer to close tabs/apps.
    MemoryWarning {
        level: String,
        used_pct: u32,
        suggestions: Vec<AppSuggestion>,
    },

    /// Response to a ListApps command.
    AppList { apps: Vec<AppInfo> },

    /// Response to a GetStats command.
    Stats {
        cpu_total: f32,
        mem_used_mb: u64,
        mem_total_mb: u64,
        swap_used_mb: u64,
    },

    /// An error occurred processing a command.
    Error { message: String },
}

/// Summary of a tracked application for the app list.
#[derive(Debug, Serialize)]
pub struct AppInfo {
    pub pid: i32,
    pub name: String,
    pub tier: String,
    pub cpu_pct: f32,
    pub mem_mb: u64,
}

/// A suggestion for which app to close during memory pressure.
#[derive(Debug, Serialize)]
pub struct AppSuggestion {
    pub pid: i32,
    pub name: String,
    pub mem_mb: u64,
}
