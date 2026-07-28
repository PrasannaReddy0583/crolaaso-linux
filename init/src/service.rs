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
//   user = "root"
//   group = "root"
//   env = ["SEATD_LOGLEVEL=info"]
//
//   [dependencies]
//   needs = []
//
// Privilege dropping:
//   Services that don't need root should specify a non-root
//   user/group. After fork() and before exec(), init drops
//   privileges by calling setgid() then setuid(). This follows
//   the standard UNIX security practice: set group first
//   (requires root), then set user (drops root permanently).

use std::ffi::CString;
use std::fs;
use std::time::{Duration, Instant};

use nix::fcntl::{OFlag, open};
use nix::sys::stat::Mode;
use nix::unistd::{ForkResult, Pid, execve, fork, setsid};

use serde::Deserialize;

use crate::log;

// ─── Configuration ───────────────────────────────────────

const SERVICE_DIR: &str = "/etc/crolaaso/services";
const MAX_CRASHES: u32 = 5;
const CRASH_WINDOW_SECS: u64 = 60;

/// Per-service log directory. Each service gets its own log file
/// at /var/log/services/<name>.log for debugging without needing
/// to watch the console.
const SERVICE_LOG_DIR: &str = "/var/log/services";

// ─── Data Structures ─────────────────────────────────────

/// Runtime state for a supervised service.
pub struct Service {
    pub name: String,
    exec: String,
    args: Vec<String>,
    restart: bool,
    pub cgroup: String,
    needs: Vec<String>,
    user: Option<String>,
    group: Option<String>,
    environment: Vec<String>,
    /// Filesystem path that must exist before dependents can start.
    /// Used for socket-activated services (e.g., D-Bus creates
    /// /run/dbus/system_bus_socket when ready). If empty, the
    /// service is considered ready immediately after fork.
    ready_path: Option<String>,
    /// Filesystem path that must exist for the service to start.
    /// If the path does not exist, the service is silently skipped.
    /// Used for hardware-dependent services (e.g., iwd only starts
    /// when WiFi hardware is present at /sys/class/ieee80211).
    condition_path: Option<String>,
    pub pid: Option<Pid>,
    crash_times: Vec<Instant>,
    last_start: Option<Instant>,
    /// When set, the service should not be restarted until this
    /// instant has passed. Used for exponential backoff on rapid
    /// crash-loops to avoid log spam from persistent failures.
    restart_after: Option<Instant>,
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
    /// Unix username to run the service as. If omitted, runs as root.
    /// Privilege is dropped after fork(), before exec().
    #[serde(default)]
    user: Option<String>,
    /// Unix group to run the service as. If omitted, uses the
    /// primary group of the specified user, or root.
    #[serde(default)]
    group: Option<String>,
    /// Extra environment variables passed to the service.
    /// Format: ["KEY=value", "OTHER_KEY=other_value"]
    #[serde(default)]
    env: Vec<String>,
    /// Filesystem path that must exist before dependents can start.
    /// Poll for this path after fork, with a timeout.
    #[serde(default)]
    ready_path: Option<String>,
    /// Filesystem path that must exist for the service to start.
    /// If absent, the service is silently skipped.
    #[serde(default)]
    condition_path: Option<String>,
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
    // Create per-service log directory.
    let _ = fs::create_dir_all(SERVICE_LOG_DIR);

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
            user: config.service.user,
            group: config.service.group,
            environment: config.service.env,
            ready_path: config.service.ready_path,
            condition_path: config.service.condition_path,
            pid: None,
            crash_times: Vec::new(),
            last_start: None,
            restart_after: None,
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

    // Track which services were skipped because their binary
    // does not exist or their condition_path is unmet. These
    // should not trigger "unmet deps" errors because they were
    // already reported with a WARN or are expected to be absent.
    let mut skipped_missing: Vec<String> = services
        .iter()
        .filter(|s| !std::path::Path::new(&s.exec).exists())
        .map(|s| s.name.clone())
        .collect();

    // Check condition_path: skip services whose required hardware
    // or filesystem path does not exist. This is expected and
    // normal (e.g., iwd on a system without WiFi hardware).
    for svc in services.iter() {
        if let Some(ref cond) = svc.condition_path {
            if !std::path::Path::new(cond).exists() {
                log::ok(&format!(
                    "{} skipped (condition_path {} not found)",
                    svc.name, cond
                ));
                skipped_missing.push(svc.name.clone());
            }
        }
    }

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

            // Skip services that were already excluded (missing
            // binary or failed condition_path).
            if skipped_missing.contains(&services[i].name) {
                continue;
            }

            let deps_met = services[i].needs.iter().all(|dep| started.contains(dep));

            if !deps_met {
                continue;
            }

            start_one(&mut services[i]);
            if services[i].pid.is_some() {
                // If the service declares a ready_path, wait for it
                // to appear before marking the service as "started".
                // This prevents dependents from racing — e.g., iwd
                // must not start until dbus has created its socket.
                if let Some(ref path) = services[i].ready_path {
                    let deadline = Instant::now() + Duration::from_secs(2);
                    while !std::path::Path::new(path).exists() {
                        if Instant::now() >= deadline {
                            log::warn(&format!(
                                "{}: ready_path {} not found after 2s",
                                services[i].name, path
                            ));
                            break;
                        }
                        std::thread::sleep(Duration::from_millis(10));
                    }
                }
                started.push(services[i].name.clone());
                progress = true;
            }
        }

        if !progress {
            break;
        }
    }

    // Report services that couldn't start due to genuinely
    // unsatisfied or circular dependencies. Exclude services
    // that were already skipped because their binary is missing.
    for svc in services.iter() {
        if svc.pid.is_none() && !skipped_missing.contains(&svc.name) {
            let unmet: Vec<&String> = svc
                .needs
                .iter()
                .filter(|dep| !started.contains(dep))
                .collect();
            if !unmet.is_empty() {
                log::error(&format!(
                    "{} not started (unmet deps: {:?})",
                    svc.name, unmet
                ));
            }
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

    let crash_count = svc.crash_times.len() as u32;

    if crash_count > MAX_CRASHES {
        log::error(&format!(
            "{} crashed {} times in {}s — not restarting",
            svc.name, MAX_CRASHES, CRASH_WINDOW_SECS
        ));

        // Signal emergency shell for critical services.
        return svc.cgroup == "critical";
    }

    // Detect rapid exits: if the service ran for less than 2 seconds,
    // it's a persistent failure (missing kernel feature, missing user,
    // etc.). Apply exponential backoff to avoid log spam.
    let ran_for = svc.last_start.map(|t| now.duration_since(t));
    if let Some(duration) = ran_for {
        if duration < std::time::Duration::from_secs(2) {
            // Backoff: 1s, 2s, 4s, 8s... capped at 8s.
            let backoff_secs = (1u64 << (crash_count - 1).min(3)).min(8);
            log::warn(&format!(
                "{}: rapid exit ({:.1}s uptime) — backoff {}s before retry ({}/{})",
                svc.name,
                duration.as_secs_f64(),
                backoff_secs,
                crash_count,
                MAX_CRASHES
            ));
            // Schedule deferred restart instead of blocking PID 1.
            svc.restart_after = Some(now + std::time::Duration::from_secs(backoff_secs));
            return false;
        }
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

/// Check for services with pending deferred restarts.
/// Called from the main supervisor loop every iteration.
/// Services whose backoff deadline has passed get restarted.
pub fn check_deferred_restarts(services: &mut [Service]) {
    let now = Instant::now();
    for svc in services.iter_mut() {
        if let Some(deadline) = svc.restart_after {
            if now >= deadline {
                svc.restart_after = None;
                start_one(svc);
            }
        }
    }
}

// ─── Internals ───────────────────────────────────────────

/// Fork and exec a single service binary.
///
/// The child process:
///   1. Creates a new session (setsid)
///   2. Redirects stdout/stderr to /var/log/services/<name>.log
///   3. Assigns itself to the appropriate cgroup tier
///   4. Drops privileges if user/group is specified
///   5. Replaces itself with the service binary (execve)
fn start_one(svc: &mut Service) {
    // Don't attempt to start services whose binary doesn't exist.
    // This is common during early development / first boot when
    // service daemons haven't been compiled yet.
    if !std::path::Path::new(&svc.exec).exists() {
        log::warn(&format!(
            "{}: binary not found: {} — skipping",
            svc.name, svc.exec
        ));
        return;
    }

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

    // Build environment: service-specific vars + system defaults.
    let mut envp_c: Vec<CString> = Vec::new();
    // System defaults that every service needs.
    if let Ok(c) = CString::new("PATH=/usr/bin:/bin") {
        envp_c.push(c);
    }
    if let Ok(c) = CString::new("HOME=/") {
        envp_c.push(c);
    }
    // Service-specific environment variables from TOML.
    for env_var in &svc.environment {
        if let Ok(c) = CString::new(env_var.as_str()) {
            envp_c.push(c);
        }
    }

    // Resolve user/group to numeric UID/GID before fork.
    // This avoids doing /etc/passwd parsing in the child.
    let uid_gid = resolve_credentials(&svc.user, &svc.group, &svc.name);

    match unsafe { fork() } {
        Ok(ForkResult::Child) => {
            // ── Step 1: New session ──────────────────────
            let _ = setsid();

            // ── Step 2: Redirect stdio to log file ──────
            //
            // stdin goes to /dev/null (daemons don't read stdin).
            // stdout and stderr go to per-service log files
            // so we can diagnose startup failures.
            let log_path = format!("{}/{}.log", SERVICE_LOG_DIR, svc.name);
            redirect_stdio(&log_path);

            // ── Step 3: Assign to cgroup tier ───────────
            let cgroup_procs = format!("/sys/fs/cgroup/crolaaso/{}/cgroup.procs", svc.cgroup);
            let _ = fs::write(&cgroup_procs, format!("{}", nix::unistd::getpid()));

            // ── Step 4: Drop privileges ─────────────────
            //
            // MUST happen after cgroup assignment (writing to
            // cgroup.procs requires root) and before exec().
            // Order: setgroups → setgid → setuid.
            // Once setuid() drops root, it cannot be regained.
            if let Some((uid, gid)) = uid_gid {
                drop_privileges(uid, gid, &svc.name);
            }

            // ── Step 5: Replace process image ───────────
            let _ = execve(&exec_c, &argv_c, &envp_c);
            std::process::exit(127);
        }
        Ok(ForkResult::Parent { child }) => {
            svc.pid = Some(child);
            svc.last_start = Some(Instant::now());
            let user_label = svc.user.as_deref().unwrap_or("root");
            log::ok(&format!(
                "{} started (PID {}, cgroup={}, user={})",
                svc.name, child, svc.cgroup, user_label
            ));
        }
        Err(e) => {
            log::error(&format!("{}: fork failed: {}", svc.name, e));
        }
    }
}

// ─── Privilege Dropping ──────────────────────────────────

/// Resolve username and groupname to numeric UID and GID.
///
/// Parses /etc/passwd and /etc/group manually instead of using
/// libc getpwnam() because:
///   1. We're a static binary — no NSS module loading.
///   2. /etc/passwd is the only source of user data on Crolaaso.
///   3. Avoids undefined behavior from mixed glibc/musl linking.
///
/// Returns None if user is "root" or not specified (no privilege
/// drop needed).
fn resolve_credentials(
    user: &Option<String>,
    group: &Option<String>,
    service_name: &str,
) -> Option<(u32, u32)> {
    let username = match user {
        Some(u) if u != "root" => u,
        _ => return None, // Running as root — no drop needed.
    };

    // Parse /etc/passwd to find UID and default GID.
    // Format: name:x:uid:gid:gecos:home:shell
    let uid_gid = parse_passwd(username);
    let (uid, default_gid) = match uid_gid {
        Some(pair) => pair,
        None => {
            log::error(&format!(
                "{}: user '{}' not found in /etc/passwd — running as root",
                service_name, username
            ));
            return None;
        }
    };

    // Use explicit group if specified, otherwise the user's primary group.
    let gid = match group {
        Some(g) => parse_group(g).unwrap_or_else(|| {
            log::warn(&format!(
                "{}: group '{}' not found, using user's primary group",
                service_name, g
            ));
            default_gid
        }),
        None => default_gid,
    };

    Some((uid, gid))
}

/// Parse /etc/passwd for a username, returning (uid, gid).
fn parse_passwd(username: &str) -> Option<(u32, u32)> {
    let content = fs::read_to_string("/etc/passwd").ok()?;
    for line in content.lines() {
        let fields: Vec<&str> = line.split(':').collect();
        if fields.len() >= 4 && fields[0] == username {
            let uid: u32 = fields[2].parse().ok()?;
            let gid: u32 = fields[3].parse().ok()?;
            return Some((uid, gid));
        }
    }
    None
}

/// Parse /etc/group for a groupname, returning GID.
fn parse_group(groupname: &str) -> Option<u32> {
    let content = fs::read_to_string("/etc/group").ok()?;
    for line in content.lines() {
        let fields: Vec<&str> = line.split(':').collect();
        if fields.len() >= 3 && fields[0] == groupname {
            return fields[2].parse().ok();
        }
    }
    None
}

/// Drop privileges to the specified UID and GID.
///
/// Order matters critically:
///   1. setgroups([gid]) — clear supplementary groups
///   2. setgid(gid)      — set primary group (requires root)
///   3. setuid(uid)       — drop root (irreversible)
///
/// After step 3, the process cannot regain root privileges.
/// This is the standard UNIX privilege drop sequence used by
/// Apache, nginx, sshd, and every secure daemon.
fn drop_privileges(uid: u32, gid: u32, service_name: &str) {
    use nix::unistd::{Gid, Uid, setgid, setgroups, setuid};

    let gid_nix = Gid::from_raw(gid);
    let uid_nix = Uid::from_raw(uid);

    // Step 1: Clear supplementary groups.
    if let Err(e) = setgroups(&[gid_nix]) {
        log::warn(&format!("{}: setgroups failed: {}", service_name, e));
    }

    // Step 2: Set primary group (must happen while still root).
    if let Err(e) = setgid(gid_nix) {
        log::error(&format!("{}: setgid({}) failed: {}", service_name, gid, e));
        return; // Don't continue — running with wrong group is unsafe.
    }

    // Step 3: Drop root permanently (irreversible).
    if let Err(e) = setuid(uid_nix) {
        log::error(&format!("{}: setuid({}) failed: {}", service_name, uid, e));
        // If setuid fails after setgid succeeded, we're in an
        // inconsistent state. Exit the child process immediately.
        std::process::exit(126);
    }
}

// ─── I/O Redirection ─────────────────────────────────────

/// Redirect stdin to /dev/null and stdout/stderr to a log file.
///
/// This captures daemon output for debugging. Log files are
/// opened in append mode so restarts don't lose previous output.
///
/// Uses raw libc::dup2() instead of nix's OwnedFd-based dup2()
/// because OwnedFd takes ownership and closes the fd when dropped,
/// which would destroy the redirected fds before execve.
fn redirect_stdio(log_path: &str) {
    // stdin → /dev/null
    if let Ok(devnull) = open(c"/dev/null", OFlag::O_RDWR, Mode::empty()) {
        let raw = std::os::fd::IntoRawFd::into_raw_fd(devnull);
        unsafe {
            libc::dup2(raw, 0);
            if raw > 2 {
                libc::close(raw);
            }
        }
    }

    // stdout + stderr → per-service log file.
    // Falls back to /dev/null if log file can't be opened.
    let log_flags = OFlag::O_WRONLY | OFlag::O_CREAT | OFlag::O_APPEND;
    let log_mode = Mode::from_bits_truncate(0o644);

    let log_cpath = match CString::new(log_path) {
        Ok(c) => c,
        Err(_) => return,
    };

    let log_raw = match open(log_cpath.as_c_str(), log_flags, log_mode) {
        Ok(fd) => std::os::fd::IntoRawFd::into_raw_fd(fd),
        Err(_) => {
            // Fall back to /dev/null for stdout/stderr.
            match open(c"/dev/null", OFlag::O_RDWR, Mode::empty()) {
                Ok(fd) => std::os::fd::IntoRawFd::into_raw_fd(fd),
                Err(_) => return,
            }
        }
    };

    unsafe {
        libc::dup2(log_raw, 1);
        libc::dup2(log_raw, 2);
        if log_raw > 2 {
            libc::close(log_raw);
        }
    }
}
