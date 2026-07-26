// SPDX-License-Identifier: GPL-2.0-only
//
// appnap.rs — Focus-based CPU throttling (App Nap).
//
// When the compositor tells us an application lost focus, we
// move it to the background cgroup tier (5% CPU cap). When it
// regains focus, we move it back to interactive.
//
// This ensures the focused application always has full CPU
// access, while background apps can't cause frame drops or
// audio glitches by competing for CPU time.
//
// State tracking:
//   - Exactly one PID can be "focused" at any time.
//   - All other tracked PIDs are in the background tier.
//   - The focused PID is stored in the AppNap struct.

use crate::cgroup;

/// Tracks which application is currently focused.
pub struct AppNap {
    /// PID of the currently focused application, if any.
    focused_pid: Option<i32>,
}

impl AppNap {
    pub fn new() -> Self {
        Self { focused_pid: None }
    }

    /// Handle a focus change event from the compositor.
    ///
    /// If `focused` is true, move the PID to interactive tier.
    /// If `focused` is false, move it to background tier.
    ///
    /// Returns the tier the process was moved to, or None if
    /// the cgroup migration failed (process may have exited).
    pub fn handle_focus(&mut self, pid: i32, focused: bool) -> Option<&'static str> {
        if focused {
            // Move the previously focused app to background first.
            if let Some(prev) = self.focused_pid
                && prev != pid
            {
                cgroup::move_to_tier(prev, "background");
            }

            // Move the new app to interactive.
            if cgroup::move_to_tier(pid, "interactive") {
                self.focused_pid = Some(pid);
                return Some("interactive");
            }
        } else {
            // App lost focus — move to background.
            if cgroup::move_to_tier(pid, "background") {
                // Clear focused if this was the focused app.
                if self.focused_pid == Some(pid) {
                    self.focused_pid = None;
                }
                return Some("background");
            }
        }

        None
    }

    /// Remove a PID from focus tracking (called when an app exits).
    pub fn remove(&mut self, pid: i32) {
        if self.focused_pid == Some(pid) {
            self.focused_pid = None;
        }
    }

    /// Return the currently focused PID, if any.
    pub fn focused(&self) -> Option<i32> {
        self.focused_pid
    }
}
