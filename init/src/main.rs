// SPDX-License-Identifier: GPL-2.0-only
//
// crolaaso-init — PID 1 for Crolaaso Linux
//
// This binary is the first userspace process the kernel executes.
// It must never exit, never panic, and never leave a zombie unreaped.
//
// Boot sequence:
//   1. Mount virtual filesystems     (mount.rs)
//   2. Initialize logging            (log.rs)
//   3. System setup                  (setup.rs)
//   4. Mount real filesystems        (fstab.rs)
//   5. Load kernel modules           (modules.rs)
//   6. Apply kernel tunables         (sysctl.rs)
//   7. Install signal handlers       (shutdown.rs)
//   8. Load and start services       (service.rs)
//   9. Spawn emergency/fallback shell(main.rs)
//  10. Reap zombies + supervise      (main.rs)
//  11. Handle shutdown signals       (shutdown.rs)

mod fstab;
mod log;
mod modules;
mod mount;
mod service;
mod setup;
mod shutdown;
mod sysctl;

use std::ffi::CString;
use std::time::Duration;

use nix::fcntl::{OFlag, open};
use nix::sys::stat::Mode;
use nix::sys::wait::{WaitPidFlag, WaitStatus, waitpid};
use nix::unistd::{ForkResult, Pid, execve, fork, setsid};

// ─── Configuration ───────────────────────────────────────

/// Services whose failure triggers an emergency shell.
/// If any of these crash repeatedly without recovering, init
/// drops to a root shell on /dev/console so the operator can
/// diagnose and repair. The crash threshold is defined by
/// MAX_CRASHES in service.rs.
const CRITICAL_SERVICES: &[&str] = &["dbus", "seatd"];

// ─── Entry Point ─────────────────────────────────────────

fn main() {
    // ── Stage 1: Virtual filesystems ─────────────────────
    //
    // Without /proc, /sys, /dev — nothing works. This must
    // succeed or we halt with diagnostics on stderr.
    if let Err(e) = mount::mount_all() {
        eprintln!("[HALT] Virtual filesystem assembly failed: {}", e);
        halt();
    }

    // ── Stage 2: Logging ─────────────────────────────────
    log::init();
    log::ok("Virtual filesystems mounted");

    // ── Stage 3: System configuration ────────────────────
    setup::print_system_info();
    setup::set_hostname();
    setup::create_cgroup_tiers();

    // ── Stage 4: Real filesystems ────────────────────────
    //
    // Mount entries from /etc/fstab (root is already mounted
    // by the kernel, so this handles /boot, swap, etc.).
    fstab::mount_all();

    // ── Stage 5: Kernel modules ──────────────────────────
    //
    // Load modules from /etc/modules-load.d/ and trigger
    // coldplug uevents for auto-detection of hardware.
    modules::load_all();

    // ── Stage 6: Kernel tunables ─────────────────────────
    //
    // Apply sysctl values from config files, then fill in
    // Crolaaso defaults (BBR, swappiness, inotify, security).
    sysctl::apply_all();

    // ── Stage 7: Signal handlers ─────────────────────────
    //
    // Must be installed before starting services so that
    // shutdown requests during service startup are caught.
    shutdown::install_signal_handlers();

    // ── Stage 8: Runtime directories ─────────────────────
    //
    // Create directories that services expect at startup.
    // These live on tmpfs (/run) and must be recreated each boot.
    setup::create_runtime_dirs();

    // ── Stage 9: Services ────────────────────────────────
    //
    // Load TOML configs from /etc/crolaaso/services/ and
    // start each service in dependency order.
    let mut services = service::load_all();
    service::start_all(&mut services);

    // ── Stage 10: Suppress kernel console messages ──────
    //
    // After boot is complete, reduce kernel printk level so
    // hardware driver messages (i915, iwlwifi, etc.) don't
    // overwrite the login prompt on /dev/console.
    //
    // Level 1 = KERN_ALERT — only show critical kernel messages.
    // Normal boot messages are still in dmesg, just not on console.
    let _ = std::fs::write("/proc/sys/kernel/printk", "1 4 1 4");

    // Give kernel modules (loaded in stage 5) time to finish
    // printing their init messages before showing the login prompt.
    // Without this, i915's 50+ lines overwrite the prompt.
    std::thread::sleep(Duration::from_millis(500));

    // ── Stage 11: Fallback shell ─────────────────────────
    //
    // Always spawn a shell on the console for recovery.
    // In production, the compositor replaces this as the
    // primary interactive surface.
    let boot_uptime = log::uptime();
    log::ok(&format!("Boot complete in {:.2}s", boot_uptime));
    log::ok("");
    log::ok("═══════════════════════════════════════════════");
    log::ok("  Crolaaso Linux");
    log::ok("═══════════════════════════════════════════════");
    log::ok("");

    let mut shell_pid = spawn_shell();

    // PID 1 must NOT hold the console's stdin open — if it does,
    // the supervisor loop's waitpid/sleep cycle will compete with
    // the shell for input characters. Redirect PID 1's stdin to
    // /dev/null so only the shell child reads from the console.
    unsafe {
        if let Ok(devnull) = open(c"/dev/null", OFlag::O_RDONLY, Mode::empty()) {
            let raw = std::os::fd::IntoRawFd::into_raw_fd(devnull);
            libc::dup2(raw, 0);
            if raw > 2 {
                libc::close(raw);
            }
        }
    }

    // ── Stage 10: Supervisor loop ────────────────────────
    //
    // Four responsibilities:
    //   a) Reap zombie processes (waitpid with WNOHANG)
    //   b) Supervise services (restart on crash)
    //   c) Detect critical service failure → emergency shell
    //   d) Check for shutdown signals

    loop {
        // Check for shutdown/reboot signal.
        if shutdown::requested() {
            shutdown::execute(); // does not return
        }

        // Reap one child per iteration (non-blocking).
        match waitpid(None, Some(WaitPidFlag::WNOHANG)) {
            Ok(WaitStatus::Exited(pid, _)) | Ok(WaitStatus::Signaled(pid, _, _)) => {
                // Is it one of our supervised services?
                let failed_critical = service::handle_exit(&mut services, pid);

                // If a critical service has failed too many times,
                // drop to emergency shell so the operator can fix it.
                if failed_critical {
                    emergency_shell(&services);
                }

                // Is it the fallback shell?
                if pid == shell_pid {
                    log::warn("Shell exited — respawning");
                    shell_pid = spawn_shell();
                }
            }
            // StillAlive or ECHILD: normal, nothing to do.
            _ => {}
        }
        // Check for deferred restarts (services in backoff).
        service::check_deferred_restarts(&mut services);

        std::thread::sleep(Duration::from_millis(100));
    }
}

// ─── Shell Spawning ──────────────────────────────────────

/// Fork a child process and execute /bin/bash on /dev/console.
///
/// Currently spawns a root shell directly, bypassing login/PAM.
/// Proper authentication will be handled by the GUI login screen
/// (crolaaso-setup) once the compositor is built.
///
/// The child calls setsid() to create a new session, then opens
/// /dev/console and makes it the controlling terminal via TIOCSCTTY.
/// This gives the shell proper job control (Ctrl+C, Ctrl+Z).
///
/// Uses raw libc::dup2() instead of nix's OwnedFd-based dup2()
/// because OwnedFd takes ownership of the fd and closes it when
/// dropped — which would close stdin/stdout/stderr before execve.
fn spawn_shell() -> Pid {
    match unsafe { fork() } {
        Ok(ForkResult::Child) => {
            // Create a new session. The child becomes session leader
            // with no controlling terminal (we'll set one below).
            let _ = setsid();

            // Open /dev/console for interactive I/O.
            // Falls back to /dev/ttyS0 for QEMU -nographic mode.
            let console_fd = open_console();
            if console_fd >= 0 {
                unsafe {
                    // Replace stdin (0), stdout (1), stderr (2) with
                    // the console fd. Raw dup2 doesn't take ownership.
                    libc::dup2(console_fd, 0);
                    libc::dup2(console_fd, 1);
                    libc::dup2(console_fd, 2);

                    // Close the original fd if it's not 0, 1, or 2.
                    if console_fd > 2 {
                        libc::close(console_fd);
                    }

                    // Set this terminal as the controlling terminal
                    // for the new session. TIOCSCTTY = 0x540E.
                    // Arg 0 = steal the terminal even if already owned.
                    libc::ioctl(0, 0x540E, 0);
                }
            }

            // Spawn bash directly as a login shell.
            // The "-bash" argv[0] convention tells bash to act as
            // a login shell (read /etc/profile, ~/.bash_profile).
            let path = CString::new("/bin/bash").unwrap();
            let login_name = CString::new("-bash").unwrap();
            let argv = [login_name];
            let envp = [
                CString::new("HOME=/root").unwrap(),
                CString::new("PATH=/usr/bin:/bin:/usr/sbin:/sbin").unwrap(),
                CString::new("TERM=linux").unwrap(),
                CString::new("USER=root").unwrap(),
                CString::new("LOGNAME=root").unwrap(),
                CString::new("SHELL=/bin/bash").unwrap(),
                CString::new("PS1=\\u@\\h:\\w\\$ ").unwrap(),
            ];
            let _ = execve(&path, &argv, &envp);

            // Fallback: if bash doesn't exist, try /bin/sh.
            let shell = CString::new("/bin/sh").unwrap();
            let shell_argv = [shell.clone()];
            let _ = execve(&shell, &shell_argv, &envp);
            std::process::exit(127);
        }
        Ok(ForkResult::Parent { child }) => {
            log::ok(&format!("Shell spawned (PID {})", child));
            child
        }
        Err(_) => {
            log::error("fork() failed — cannot spawn shell");
            halt();
        }
    }
}

/// Open the console device. Tries /dev/console first (works on
/// real hardware), then /dev/ttyS0 (QEMU -nographic mode).
/// Returns the raw fd, or -1 on failure.
fn open_console() -> i32 {
    for path in &[c"/dev/console", c"/dev/ttyS0", c"/dev/tty0"] {
        if let Ok(fd) = open(*path, OFlag::O_RDWR, Mode::empty()) {
            return std::os::fd::IntoRawFd::into_raw_fd(fd);
        }
    }
    -1
}

// ─── Emergency Shell ─────────────────────────────────────

/// Drop to an emergency root shell when a critical service
/// has failed repeatedly. Prints diagnostic information about
/// which services are running and which have failed, then
/// spawns a shell. When the shell exits, init retries all
/// failed services.
fn emergency_shell(services: &[service::Service]) {
    log::error("═══════════════════════════════════════════════");
    log::error("  EMERGENCY SHELL — Critical service failure");
    log::error("═══════════════════════════════════════════════");
    log::error("");

    // Print service status for diagnosis.
    for svc in services {
        let status = if svc.pid.is_some() {
            "RUNNING"
        } else {
            "STOPPED"
        };
        let critical_marker = if CRITICAL_SERVICES.contains(&svc.name.as_str()) {
            " [CRITICAL]"
        } else {
            ""
        };
        log::error(&format!("  {} — {}{}", svc.name, status, critical_marker));
    }

    log::error("");
    log::error("  Fix the issue, then type 'exit' to retry.");
    log::error("═══════════════════════════════════════════════");

    // Spawn a shell and WAIT for it to exit (blocking).
    // This is different from spawn_shell() which returns
    // immediately. Here we block so the operator can fix things.
    match unsafe { fork() } {
        Ok(ForkResult::Child) => {
            let _ = setsid();
            let console_fd = open_console();
            if console_fd >= 0 {
                unsafe {
                    libc::dup2(console_fd, 0);
                    libc::dup2(console_fd, 1);
                    libc::dup2(console_fd, 2);
                    if console_fd > 2 {
                        libc::close(console_fd);
                    }
                    libc::ioctl(0, 0x540E, 0);
                }
            }

            let path = CString::new("/bin/sh").unwrap();
            let argv = [path.clone()];
            let envp = [
                CString::new("HOME=/root").unwrap(),
                CString::new("PATH=/usr/bin:/bin").unwrap(),
                CString::new("TERM=linux").unwrap(),
                CString::new("PS1=emergency# ").unwrap(),
            ];
            let _ = execve(&path, &argv, &envp);
            std::process::exit(127);
        }
        Ok(ForkResult::Parent { child }) => {
            // Block until the emergency shell exits.
            let _ = waitpid(Some(child), None);
            log::ok("Emergency shell exited — retrying failed services");
        }
        Err(e) => {
            log::error(&format!("Emergency shell fork failed: {}", e));
        }
    }
}

// ─── Emergency Halt ──────────────────────────────────────

/// Infinite sleep loop when a critical subsystem fails.
/// Prevents kernel panic (PID 1 must never exit).
fn halt() -> ! {
    eprintln!("[HALT] Init cannot continue. Power off safely.");
    loop {
        std::thread::sleep(Duration::from_secs(3600));
    }
}
