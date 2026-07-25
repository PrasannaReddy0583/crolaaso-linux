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
//   4. Install signal handlers       (shutdown.rs)
//   5. Load and start services       (service.rs)
//   6. Spawn emergency/fallback shell(main.rs)
//   7. Reap zombies + supervise      (main.rs)
//   8. Handle shutdown signals       (shutdown.rs)

mod log;
mod mount;
mod service;
mod setup;
mod shutdown;

use std::ffi::CString;
use std::os::fd::FromRawFd;
use std::os::fd::OwnedFd;
use std::time::Duration;

use nix::fcntl::{OFlag, open};
use nix::sys::stat::Mode;
use nix::sys::wait::{WaitPidFlag, WaitStatus, waitpid};
use nix::unistd::{ForkResult, Pid, execve, fork, setsid};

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
    setup::tune_kernel();

    // ── Stage 4: Signal handlers ─────────────────────────
    //
    // Must be installed before starting services so that
    // shutdown requests during service startup are caught.
    shutdown::install_signal_handlers();

    // ── Stage 5: Services ────────────────────────────────
    //
    // Load TOML configs from /etc/crolaaso/services/ and
    // start each service in dependency order.
    let mut services = service::load_all();
    service::start_all(&mut services);

    // ── Stage 6: Fallback shell ──────────────────────────
    //
    // Always spawn a shell on the console for recovery.
    // In production, the compositor replaces this as the
    // primary interactive surface.
    let mut shell_pid = spawn_shell();

    // ── Stage 7: Supervisor loop ─────────────────────────
    //
    // Three responsibilities:
    //   a) Reap zombie processes (waitpid with WNOHANG)
    //   b) Supervise services (restart on crash)
    //   c) Check for shutdown signals
    let boot_uptime = log::uptime();
    log::ok(&format!("Boot complete in {:.2}s", boot_uptime));

    loop {
        // Check for shutdown/reboot signal.
        if shutdown::requested() {
            shutdown::execute(); // does not return
        }

        // Reap one child per iteration (non-blocking).
        match waitpid(None, Some(WaitPidFlag::WNOHANG)) {
            Ok(WaitStatus::Exited(pid, _)) | Ok(WaitStatus::Signaled(pid, _, _)) => {
                // Is it one of our supervised services?
                service::handle_exit(&mut services, pid);

                // Is it the fallback shell?
                if pid == shell_pid {
                    log::warn("Shell exited — respawning");
                    shell_pid = spawn_shell();
                }
            }
            // StillAlive or ECHILD: normal, nothing to do.
            _ => {}
        }

        std::thread::sleep(Duration::from_millis(100));
    }
}

// ─── Shell Spawning ──────────────────────────────────────

/// Fork a child process and execute /bin/sh attached to /dev/console.
///
/// The child calls setsid() to create a new session so Ctrl+C
/// targets the shell, not PID 1.
fn spawn_shell() -> Pid {
    match unsafe { fork() } {
        Ok(ForkResult::Child) => {
            let _ = setsid();

            // Wire stdin/stdout/stderr to the console.
            if let Ok(console) = open(c"/dev/console", OFlag::O_RDWR, Mode::empty()) {
                unsafe {
                    let mut fd0 = OwnedFd::from_raw_fd(0);
                    let mut fd1 = OwnedFd::from_raw_fd(1);
                    let mut fd2 = OwnedFd::from_raw_fd(2);
                    let _ = nix::unistd::dup2(&console, &mut fd0);
                    let _ = nix::unistd::dup2(&console, &mut fd1);
                    let _ = nix::unistd::dup2(&console, &mut fd2);
                }
            }

            let path = CString::new("/bin/sh").unwrap();
            let argv = [path.clone()];
            let envp: [CString; 0] = [];
            let _ = execve(&path, &argv, &envp);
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

// ─── Emergency Halt ──────────────────────────────────────

/// Infinite sleep loop when a critical subsystem fails.
/// Prevents kernel panic (PID 1 must never exit).
fn halt() -> ! {
    eprintln!("[HALT] Init cannot continue. Power off safely.");
    loop {
        std::thread::sleep(Duration::from_secs(3600));
    }
}
