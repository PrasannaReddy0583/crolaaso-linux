// SPDX-License-Identifier: GPL-2.0-only
//
// service.rs — Service lifecycle management.
//
// Reads TOML service definitions from /etc/crolaaso/services/,
// starts them in dependency order via fork()+exec(), assigns each
// to a cgroup tier, and supervises them (restart on crash with
// backoff to prevent crash loops).
//
// Service config format (/etc/crolaaso/services/seatd.toml):
//
//   [service]
//   name = "seatd"
//   exec = "/usr/libexec/seatd"
//   args = ["-g", "seat"]
//   restart = true
//   cgroup = "critical"
//
//   [dependencies]
//   needs = []

use std::ffi::CString;
use std::fs;
use std::os::fd::FromRawFd;
use std::os::fd::OwnedFd;
use std::time::Instant;

use nix::fcntl::{OFlag, open};
use nix::sys::stat::Mode;
use nix::unistd::{ForkResult, Pid, execve, fork, setsid};

use serde::Deserialize;

use crate::log;

// ─── Configuration ───────────────────────────────────────

const SERVICE_DIR: &str = "/etc/crolaaso/services";
const MAX_CRASHES: u32 = 5;
const CRASH_WINDOW_SECS: u64 = 60;

// ─── Data Structures ─────────────────────────────────────

/// Runtime state for a supervised service.
pub struct Service {
    pub name: String,
    exec: String,
    args: Vec<String>,
    restart: bool,
    cgroup: String,
    needs: Vec<String>,
    pub pid: Option<Pid>,
    crash_times: Vec<Instant>,
}

/// Deserialized from a .toml file.
#[derive(Deserialize)]
struct ServiceFile {
    service: ServiceDef,
    dependencies: Option<DepsDef>,
}

#[derive(Deserialize)]
struct ServiceDef {
    name: String,
    exec: String,
    #[serde(default)]
    args: Vec<String>,
    #[serde(default)]
    restart: bool,
    #[serde(default = "default_cgroup")]
    cgroup: String,
}

#[derive(Deserialize)]
struct DepsDef {
    #[serde(default)]
    needs: Vec<String>,
}

fn default_cgroup() -> String {
    "interactive".to_string()
}

// ─── Public API ──────────────────────────────────────────

/// Scan /etc/crolaaso/services/*.toml and parse each into a Service.
/// Returns an empty vec if the directory doesn't exist (which is
/// normal during early development before services are installed).
pub fn load_all() -> Vec<Service> {
    let entries = match fs::read_dir(SERVICE_DIR) {
        Ok(e) => e,
        Err(_) => {
            log::warn(&format!("No service directory at {}", SERVICE_DIR));
            return Vec::new();
        }
    };

    let mut services = Vec::new();

    for entry in entries.flatten() {
        let path = entry.path();

        // Only process .toml files.
        if path.extension().is_none_or(|e| e != "toml") {
            continue;
        }

        let content = match fs::read_to_string(&path) {
            Ok(c) => c,
            Err(e) => {
                log::error(&format!("Cannot read {}: {}", path.display(), e));
                continue;
            }
        };

        let config: ServiceFile = match toml::from_str(&content) {
            Ok(c) => c,
            Err(e) => {
                log::error(&format!("Malformed {}: {}", path.display(), e));
                continue;
            }
        };

        let needs = config.dependencies.map(|d| d.needs).unwrap_or_default();

        services.push(Service {
            name: config.service.name,
            exec: config.service.exec,
            args: config.service.args,
            restart: config.service.restart,
            cgroup: config.service.cgroup,
            needs,
            pid: None,
            crash_times: Vec::new(),
        });
    }

    log::ok(&format!("Loaded {} service definitions", services.len()));
    services
}

/// Start all services respecting dependency order.
///
/// Algorithm: repeatedly scan the list, starting any service
/// whose dependencies are all already running. Stop when no
/// progress can be made (either all started or circular dep).
pub fn start_all(services: &mut [Service]) {
    let mut started: Vec<String> = Vec::new();

    loop {
        let mut progress = false;

        // Index loop required: we mutate services[i] inside the loop
        // while reading services[j].name for dependency checks.
        let len = services.len();
        #[allow(clippy::needless_range_loop)]
        for i in 0..len {
            if services[i].pid.is_some() {
                continue;
            }

            let deps_met = services[i].needs.iter().all(|dep| started.contains(dep));

            if !deps_met {
                continue;
            }

            start_one(&mut services[i]);
            if services[i].pid.is_some() {
                started.push(services[i].name.clone());
                progress = true;
            }
        }

        if !progress {
            break;
        }
    }

    // Warn about any services that couldn't start due to
    // unsatisfied or circular dependencies.
    for svc in services.iter() {
        if svc.pid.is_none() {
            log::error(&format!(
                "{} not started (unmet deps: {:?})",
                svc.name, svc.needs
            ));
        }
    }
}

/// Called from the main reap loop when a child process exits.
/// If the PID matches a supervised service, handle restart logic.
///
/// Returns true if the exited service is critical (cgroup = "critical")
/// AND has exceeded MAX_CRASHES — signaling main.rs to drop to
/// an emergency shell for operator intervention.
pub fn handle_exit(services: &mut [Service], pid: Pid) -> bool {
    let svc = match services.iter_mut().find(|s| s.pid == Some(pid)) {
        Some(s) => s,
        None => return false, // Not one of our services (shell or other).
    };

    log::warn(&format!("{} exited (was PID {})", svc.name, pid));
    svc.pid = None;

    if !svc.restart {
        return false;
    }

    // Track crash times within the window.
    let now = Instant::now();
    let window = std::time::Duration::from_secs(CRASH_WINDOW_SECS);
    svc.crash_times.retain(|t| now.duration_since(*t) < window);
    svc.crash_times.push(now);

    if svc.crash_times.len() as u32 > MAX_CRASHES {
        log::error(&format!(
            "{} crashed {} times in {}s — not restarting",
            svc.name, MAX_CRASHES, CRASH_WINDOW_SECS
        ));

        // Signal emergency shell for critical services.
        return svc.cgroup == "critical";
    }

    log::ok(&format!(
        "Restarting {} ({}/{})",
        svc.name,
        svc.crash_times.len(),
        MAX_CRASHES
    ));
    start_one(svc);
    false
}

// ─── Internals ───────────────────────────────────────────

/// Fork and exec a single service binary.
fn start_one(svc: &mut Service) {
    let exec_c = match CString::new(svc.exec.as_str()) {
        Ok(c) => c,
        Err(_) => {
            log::error(&format!("{}: invalid exec path", svc.name));
            return;
        }
    };

    // Build argv: [binary_name, arg1, arg2, ...]
    let mut argv_c: Vec<CString> = Vec::with_capacity(svc.args.len() + 1);
    argv_c.push(exec_c.clone());
    for arg in &svc.args {
        if let Ok(c) = CString::new(arg.as_str()) {
            argv_c.push(c);
        }
    }
    let envp: [CString; 0] = [];

    match unsafe { fork() } {
        Ok(ForkResult::Child) => {
            // New session to isolate from PID 1's terminal.
            let _ = setsid();

            // Redirect stdio to /dev/null for daemons.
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

            // Assign to cgroup tier before exec.
            let cgroup_procs = format!("/sys/fs/cgroup/crolaaso/{}/cgroup.procs", svc.cgroup);
            let _ = fs::write(&cgroup_procs, format!("{}", nix::unistd::getpid()));

            // Replace process image.
            let _ = execve(&exec_c, &argv_c, &envp);
            std::process::exit(127);
        }
        Ok(ForkResult::Parent { child }) => {
            svc.pid = Some(child);
            log::ok(&format!(
                "{} started (PID {}, cgroup={})",
                svc.name, child, svc.cgroup
            ));
        }
        Err(e) => {
            log::error(&format!("{}: fork failed: {}", svc.name, e));
        }
    }
}
