// SPDX-License-Identifier: GPL-2.0-only
//
// crolaaso-procmgr — Process manager daemon for Crolaaso Linux.
//
// Sits between init and the compositor. Init starts this daemon
// as a supervised service. The compositor connects via Unix socket
// to request app launches, focus changes, and resource stats.
//
// Responsibilities:
//   - Launch applications in correct cgroup tiers
//   - Track child processes and report exits
//   - Move processes between tiers on focus change (App Nap)
//   - Monitor system CPU and memory usage
//   - Detect memory pressure via PSI and manage OOM
//
// Event loop (single-threaded, no async runtime):
//   1. Accept compositor connections
//   2. Read and dispatch commands
//   3. Reap exited children
//   4. Poll system resources (every 1 second)
//   5. Check memory pressure (every 5 seconds)
//   6. Sleep 50ms between iterations

// Public API functions in submodules are designed for the
// compositor crate but not all called internally yet.
#![allow(dead_code)]

mod appnap;
mod cgroup;
mod ipc;
mod monitor;
mod oom;
mod protocol;

use std::collections::HashMap;
use std::ffi::CString;
use std::os::fd::FromRawFd;
use std::os::fd::OwnedFd;
use std::time::{Duration, Instant};

use nix::fcntl::{OFlag, open};
use nix::sys::signal::Signal;
use nix::sys::stat::Mode;
use nix::sys::wait::{WaitPidFlag, WaitStatus, waitpid};
use nix::unistd::{ForkResult, Pid, execve, fork, setsid};

use protocol::{AppInfo, Command, Event};

// ─── Application Tracking ────────────────────────────────

/// Runtime state for a tracked application process.
struct TrackedApp {
    pid: i32,
    name: String,
    tier: String,
    /// Previous CPU snapshot for delta calculation.
    prev_snap: Option<monitor::ProcessSnapshot>,
    /// Latest CPU percentage (computed on last monitor tick).
    cpu_pct: f32,
}

// ─── Daemon State ────────────────────────────────────────

/// All mutable state for the process manager daemon.
struct ProcMgr {
    server: ipc::Server,
    apps: HashMap<i32, TrackedApp>,
    nap: appnap::AppNap,
    oom: oom::OomManager,

    /// Previous system-wide snapshot for CPU delta.
    prev_system: monitor::SystemSnapshot,

    /// Timers for periodic polling.
    last_monitor_tick: Instant,
    last_oom_tick: Instant,
}

// ─── Entry Point ─────────────────────────────────────────

fn main() {
    eprintln!("[procmgr] Starting process manager daemon");

    let server = match ipc::Server::bind() {
        Ok(s) => s,
        Err(e) => {
            eprintln!("[procmgr] FATAL: cannot bind socket: {}", e);
            std::process::exit(1);
        }
    };

    let mut mgr = ProcMgr {
        server,
        apps: HashMap::new(),
        nap: appnap::AppNap::new(),
        oom: oom::OomManager::new(),
        prev_system: monitor::read_system(),
        last_monitor_tick: Instant::now(),
        last_oom_tick: Instant::now(),
    };

    eprintln!("[procmgr] Socket bound at {}", ipc::SOCKET_PATH);
    eprintln!("[procmgr] Entering event loop");

    // ── Main event loop ──────────────────────────────────
    loop {
        // 1. Accept new compositor connections.
        mgr.server.accept();

        // 2. Read and dispatch all pending commands.
        let commands = mgr.server.read_commands();
        for cmd in commands {
            dispatch(&mut mgr, cmd);
        }

        // 3. Reap exited child processes.
        reap_children(&mut mgr);

        // 4. Monitor tick (every 1 second).
        if mgr.last_monitor_tick.elapsed() >= Duration::from_secs(1) {
            monitor_tick(&mut mgr);
            mgr.last_monitor_tick = Instant::now();
        }

        // 5. OOM check (every 5 seconds).
        if mgr.last_oom_tick.elapsed() >= Duration::from_secs(5) {
            oom_tick(&mut mgr);
            mgr.last_oom_tick = Instant::now();
        }

        // 6. Sleep to avoid busy-spinning.
        std::thread::sleep(Duration::from_millis(50));
    }
}

// ─── Command Dispatch ────────────────────────────────────

/// Route an incoming command to the appropriate handler.
fn dispatch(mgr: &mut ProcMgr, cmd: Command) {
    match cmd {
        Command::Launch { exec, args, tier } => {
            cmd_launch(mgr, &exec, &args, &tier);
        }
        Command::FocusChanged { pid, focused } => {
            cmd_focus_changed(mgr, pid, focused);
        }
        Command::KillApp { pid } => {
            cmd_kill_app(mgr, pid);
        }
        Command::ListApps => {
            cmd_list_apps(mgr);
        }
        Command::GetStats => {
            cmd_get_stats(mgr);
        }
    }
}

// ─── Command Handlers ────────────────────────────────────

/// Launch a new application process in the specified cgroup tier.
fn cmd_launch(mgr: &mut ProcMgr, exec: &str, args: &[String], tier: &str) {
    let exec_c = match CString::new(exec) {
        Ok(c) => c,
        Err(_) => {
            mgr.server.send_event(&Event::Error {
                message: format!("Invalid exec path: {}", exec),
            });
            return;
        }
    };

    // Build argv: [binary, arg1, arg2, ...]
    let mut argv_c: Vec<CString> = Vec::with_capacity(args.len() + 1);
    argv_c.push(exec_c.clone());
    for arg in args {
        if let Ok(c) = CString::new(arg.as_str()) {
            argv_c.push(c);
        }
    }
    let envp: [CString; 0] = [];

    match unsafe { fork() } {
        Ok(ForkResult::Child) => {
            let _ = setsid();

            // Redirect stdio to /dev/null.
            if let Ok(devnull) = open(c"/dev/null", OFlag::O_RDWR, Mode::empty()) {
                unsafe {
                    let mut fd0 = OwnedFd::from_raw_fd(0);
                    let mut fd1 = OwnedFd::from_raw_fd(1);
                    let mut fd2 = OwnedFd::from_raw_fd(2);
                    let _ = nix::unistd::dup2(&devnull, &mut fd0);
                    let _ = nix::unistd::dup2(&devnull, &mut fd1);
                    let _ = nix::unistd::dup2(&devnull, &mut fd2);
                }
            }

            // Place in cgroup tier before exec.
            cgroup::move_to_tier(std::process::id() as i32, tier);

            let _ = execve(&exec_c, &argv_c, &envp);
            std::process::exit(127);
        }
        Ok(ForkResult::Parent { child }) => {
            let pid = child.as_raw();
            let name = extract_binary_name(exec);

            // Create a per-app sub-cgroup for resource tracking.
            cgroup::create_app_cgroup(pid, &name, tier);

            mgr.apps.insert(
                pid,
                TrackedApp {
                    pid,
                    name: name.clone(),
                    tier: tier.to_string(),
                    prev_snap: monitor::read_process(pid),
                    cpu_pct: 0.0,
                },
            );

            eprintln!("[procmgr] Launched {} (PID {}, tier={})", name, pid, tier);

            mgr.server.send_event(&Event::AppStarted { pid, name });
        }
        Err(e) => {
            mgr.server.send_event(&Event::Error {
                message: format!("fork failed: {}", e),
            });
        }
    }
}

/// Handle a focus change event from the compositor.
fn cmd_focus_changed(mgr: &mut ProcMgr, pid: i32, focused: bool) {
    if let Some(new_tier) = mgr.nap.handle_focus(pid, focused) {
        // Update the tracked tier.
        if let Some(app) = mgr.apps.get_mut(&pid) {
            app.tier = new_tier.to_string();
        }
        eprintln!("[procmgr] PID {} → {} (focused={})", pid, new_tier, focused);
    }
}

/// Kill a tracked application.
fn cmd_kill_app(mgr: &mut ProcMgr, pid: i32) {
    let _ = nix::sys::signal::kill(Pid::from_raw(pid), Signal::SIGTERM);
    eprintln!("[procmgr] Sent SIGTERM to PID {}", pid);

    // The actual cleanup happens in reap_children() when
    // waitpid() reports the exit.
    let _ = mgr; // suppress unused warning
}

/// Respond with the current application list.
fn cmd_list_apps(mgr: &mut ProcMgr) {
    let apps: Vec<AppInfo> = mgr
        .apps
        .values()
        .map(|app| {
            let mem_mb = monitor::read_process(app.pid)
                .map(|s| monitor::pages_to_mb(s.rss_pages))
                .unwrap_or(0);

            AppInfo {
                pid: app.pid,
                name: app.name.clone(),
                tier: app.tier.clone(),
                cpu_pct: app.cpu_pct,
                mem_mb,
            }
        })
        .collect();

    mgr.server.send_event(&Event::AppList { apps });
}

/// Respond with system-wide resource statistics.
fn cmd_get_stats(mgr: &mut ProcMgr) {
    let sys = monitor::read_system();
    let cpu = monitor::cpu_percentage(&mgr.prev_system, &sys);

    mgr.server.send_event(&Event::Stats {
        cpu_total: cpu,
        mem_used_mb: (sys.mem_total_kb - sys.mem_available_kb) / 1024,
        mem_total_mb: sys.mem_total_kb / 1024,
        swap_used_mb: sys.swap_used_kb / 1024,
    });
}

// ─── Child Reaping ───────────────────────────────────────

/// Reap any exited child processes and notify the compositor.
fn reap_children(mgr: &mut ProcMgr) {
    loop {
        match waitpid(None, Some(WaitPidFlag::WNOHANG)) {
            Ok(WaitStatus::Exited(pid, status)) => {
                handle_child_exit(mgr, pid.as_raw(), status);
            }
            Ok(WaitStatus::Signaled(pid, _, _)) => {
                handle_child_exit(mgr, pid.as_raw(), -1);
            }
            _ => break,
        }
    }
}

/// Clean up state for an exited child and notify compositor.
fn handle_child_exit(mgr: &mut ProcMgr, pid: i32, status: i32) {
    if let Some(app) = mgr.apps.remove(&pid) {
        // Remove from App Nap tracking.
        mgr.nap.remove(pid);

        // Remove the per-app sub-cgroup.
        cgroup::remove_app_cgroup(pid, &app.name, &app.tier);

        eprintln!(
            "[procmgr] {} exited (PID {}, status={})",
            app.name, pid, status
        );

        mgr.server.send_event(&Event::AppExited {
            pid,
            name: app.name,
            status,
        });
    }
}

// ─── Periodic Monitoring ─────────────────────────────────

/// Update CPU percentages for all tracked apps.
fn monitor_tick(mgr: &mut ProcMgr) {
    let sys = monitor::read_system();
    let total_delta = sys
        .total_jiffies
        .saturating_sub(mgr.prev_system.total_jiffies);

    for app in mgr.apps.values_mut() {
        if let Some(curr) = monitor::read_process(app.pid) {
            if let Some(ref prev) = app.prev_snap {
                app.cpu_pct = monitor::process_cpu_pct(prev, &curr, total_delta);
            }
            app.prev_snap = Some(curr);
        }
    }

    mgr.prev_system = sys;
}

/// Check memory pressure and act if needed.
fn oom_tick(mgr: &mut ProcMgr) {
    let level = mgr.oom.check_pressure();

    match level {
        oom::PressureLevel::Ok => {
            mgr.oom.clear();
        }
        oom::PressureLevel::Warning | oom::PressureLevel::Critical => {
            send_memory_warning(mgr, level.as_str());
            mgr.oom.mark_warned();
        }
        oom::PressureLevel::Emergency => {
            if mgr.oom.grace_expired() {
                // Grace period elapsed — kill the biggest offender.
                let app_list = build_oom_list(mgr);
                if let Some((pid, name)) = oom::OomManager::pick_victim(&app_list) {
                    eprintln!(
                        "[procmgr] OOM: killing {} (PID {}) to relieve pressure",
                        name, pid
                    );
                    let _ = nix::sys::signal::kill(Pid::from_raw(pid), Signal::SIGKILL);
                }
            } else {
                // Not yet warned, or grace period still running.
                send_memory_warning(mgr, "emergency");
                mgr.oom.mark_warned();
            }
        }
    }
}

/// Send a MemoryWarning event to the compositor with current stats.
fn send_memory_warning(mgr: &mut ProcMgr, level: &str) {
    let app_list = build_oom_list(mgr);
    let suggestions = oom::OomManager::build_suggestions(&app_list);
    let sys = monitor::read_system();
    let used_pct = mem_used_pct(&sys);

    mgr.server.send_event(&Event::MemoryWarning {
        level: level.to_string(),
        used_pct,
        suggestions,
    });
}

/// Compute memory usage percentage, safe against division by zero.
fn mem_used_pct(sys: &monitor::SystemSnapshot) -> u32 {
    let used = sys.mem_total_kb.saturating_sub(sys.mem_available_kb);
    (used * 100).checked_div(sys.mem_total_kb).unwrap_or(0) as u32
}

/// Build the (pid, name, tier, mem_mb) tuples for OOM scoring.
fn build_oom_list(mgr: &ProcMgr) -> Vec<(i32, String, String, u64)> {
    mgr.apps
        .values()
        .map(|app| {
            let mem_mb = monitor::read_process(app.pid)
                .map(|s| monitor::pages_to_mb(s.rss_pages))
                .unwrap_or(0);
            (app.pid, app.name.clone(), app.tier.clone(), mem_mb)
        })
        .collect()
}

// ─── Utilities ───────────────────────────────────────────

/// Extract the binary name from a full path.
/// "/usr/bin/firefox" → "firefox"
fn extract_binary_name(exec: &str) -> String {
    exec.rsplit('/').next().unwrap_or(exec).to_string()
}
