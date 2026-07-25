// SPDX-License-Identifier: GPL-2.0-only
//
// crolaaso-init — PID 1 for Crolaaso Linux
//
// This binary is the first userspace process the kernel executes.
// It must never exit, never panic, and never leave a zombie unreaped.
//
// Boot sequence:
//   1. Mount virtual filesystems  (mount.rs)
//   2. Initialize logging         (log.rs)
//   3. System setup               (setup.rs)
//   4. Spawn interactive shell    (main.rs)
//   5. Reap zombies forever       (main.rs)
//   6. Handle shutdown signals    (shutdown.rs)
//
// Future milestones:
//   - Service management          (service.rs)
//   - Signal-driven shutdown      (shutdown.rs)

mod log;
mod mount;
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
    // Without /proc, /sys, /dev — nothing works: no logging,
    // no device access, no process information. This must
    // succeed or we halt with diagnostics on the console.
    if let Err(e) = mount::mount_all() {
        eprintln!("[HALT] Virtual filesystem assembly failed: {}", e);
        halt();
    }

    // ── Stage 2: Logging ─────────────────────────────────
    //
    // /proc is now available for uptime timestamps.
    // /var can hold the persistent boot log file.
    log::init();
    log::ok("Virtual filesystems mounted");

    // ── Stage 3: System configuration ────────────────────
    setup::print_system_info();
    setup::set_hostname();
    setup::create_cgroup_tiers();
    setup::tune_kernel();

    // ── Stage 4: Spawn interactive shell ─────────────────
    //
    // In future milestones this becomes service::start_all().
    // For now, a direct shell is the only interactive process.
    let mut shell_pid = spawn_shell();

    // ── Stage 5: Reap loop ───────────────────────────────
    //
    // PID 1 inherits every orphaned process. If we don't
    // call waitpid(), zombies accumulate until the process
    // table is full and no new processes can be created.
    //
    // WNOHANG: return immediately if no child has exited.
    // This lets us sleep between polls to avoid burning CPU.
    log::ok("Entering supervisor loop");

    loop {
        match waitpid(None, Some(WaitPidFlag::WNOHANG)) {
            Ok(WaitStatus::Exited(pid, status)) => {
                log::warn(&fmt_stack(
                    "Child exited (PID ",
                    pid.as_raw(),
                    ", status ",
                    status,
                    ")",
                ));
                if pid == shell_pid {
                    log::warn("Shell exited — respawning");
                    shell_pid = spawn_shell();
                }
            }
            Ok(WaitStatus::Signaled(pid, sig, _)) => {
                log::warn(&fmt_stack_sig(
                    "Child killed by signal (PID ",
                    pid.as_raw(),
                    ", ",
                    sig,
                    ")",
                ));
                if pid == shell_pid {
                    log::warn("Shell killed — respawning");
                    shell_pid = spawn_shell();
                }
            }
            // StillAlive: no child has exited yet — normal.
            // Err(ECHILD): no children exist at all — also normal.
            _ => {}
        }

        std::thread::sleep(Duration::from_millis(100));
    }
}

// ─── Shell Spawning ──────────────────────────────────────

/// Fork a child process and execute /bin/sh with a controlling
/// terminal attached to /dev/console.
///
/// The child calls setsid() to create a new session, preventing
/// Ctrl+C from propagating to PID 1 (which would be fatal).
fn spawn_shell() -> Pid {
    match unsafe { fork() } {
        Ok(ForkResult::Child) => {
            // Create a new session so Ctrl+C targets the shell, not init.
            let _ = setsid();

            // Open /dev/console and wire it to stdin/stdout/stderr.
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

            // Replace this process image with /bin/sh.
            let path = CString::new("/bin/sh").unwrap();
            let argv = [path.clone()];
            let envp: [CString; 0] = [];
            let _ = execve(&path, &argv, &envp);

            // execve only returns on failure.
            std::process::exit(127);
        }
        Ok(ForkResult::Parent { child }) => {
            log::ok(&fmt_stack(
                "Shell spawned (PID ",
                child.as_raw(),
                ")",
                0,
                "",
            ));
            child
        }
        Err(_) => {
            log::error("fork() failed — cannot spawn shell");
            halt();
        }
    }
}

// ─── Emergency Halt ──────────────────────────────────────

/// Enter an infinite sleep loop. Used when a critical subsystem
/// fails and no recovery is possible. This prevents a kernel
/// panic (PID 1 must never exit) while allowing the operator
/// to power-cycle safely.
fn halt() -> ! {
    eprintln!("[HALT] Init cannot continue. Power off safely.");
    loop {
        std::thread::sleep(Duration::from_secs(3600));
    }
}

// ─── Stack-based Formatting ──────────────────────────────
//
// PID 1 should avoid heap allocations where practical.
// These helpers format log messages into a stack buffer.

fn fmt_stack(a: &str, n1: i32, b: &str, n2: i32, c: &str) -> String {
    use std::io::Write;
    let mut buf = [0u8; 128];
    let mut cur = std::io::Cursor::new(&mut buf[..]);
    if n2 != 0 {
        let _ = write!(cur, "{}{}{}{}{}", a, n1, b, n2, c);
    } else {
        let _ = write!(cur, "{}{}{}", a, n1, b);
    }
    let pos = cur.position() as usize;
    String::from_utf8_lossy(&buf[..pos]).into_owned()
}

fn fmt_stack_sig(a: &str, n: i32, b: &str, sig: nix::sys::signal::Signal, c: &str) -> String {
    use std::io::Write;
    let mut buf = [0u8; 128];
    let mut cur = std::io::Cursor::new(&mut buf[..]);
    let _ = write!(cur, "{}{}{}{:?}{}", a, n, b, sig, c);
    let pos = cur.position() as usize;
    String::from_utf8_lossy(&buf[..pos]).into_owned()
}
