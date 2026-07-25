// SPDX-License-Identifier: GPL-2.0-only
//
// shutdown.rs — Signal handling and graceful power state transitions.
//
// PID 1 is special: the kernel ignores SIGKILL and SIGSTOP for it.
// All other signals must be explicitly handled or they're silently
// dropped. We install handlers for:
//
//   SIGTERM  → graceful shutdown (sent by 'poweroff' command)
//   SIGINT   → graceful shutdown (Ctrl+C fallback)
//   SIGUSR1  → reboot           (sent by 'reboot' command)
//   SIGCHLD  → ignored here     (handled by waitpid in the reap loop)
//
// Shutdown sequence:
//   1. Set global flag (signal handler)
//   2. Main loop detects flag
//   3. Send SIGTERM to all processes (kill -1)
//   4. Wait up to 5 seconds for graceful exit
//   5. Send SIGKILL to survivors
//   6. Unmount filesystems in reverse order
//   7. sync() — flush all disk buffers
//   8. reboot(POWER_OFF) or reboot(RESTART)

use std::sync::atomic::{AtomicU8, Ordering};
use std::time::{Duration, Instant};

use nix::sys::reboot::{RebootMode, reboot};
use nix::sys::signal::{SaFlags, SigAction, SigHandler, SigSet, Signal, sigaction};
use nix::sys::wait::{WaitPidFlag, waitpid};
use nix::unistd::{Pid, sync};

use crate::log;

// ─── Global Shutdown State ───────────────────────────────
//
// Signal handlers cannot call log::ok() or do anything complex.
// They can only set a flag. The main loop reads the flag.
//
// 0 = running, 1 = shutdown requested, 2 = reboot requested
static POWER_STATE: AtomicU8 = AtomicU8::new(0);

const STATE_RUNNING: u8 = 0;
const STATE_SHUTDOWN: u8 = 1;
const STATE_REBOOT: u8 = 2;

// ─── Signal Handlers ─────────────────────────────────────
//
// These are called by the kernel, not by our code. They must
// be extern "C" and do absolute minimum work (just set a flag).

extern "C" fn on_shutdown(_: i32) {
    POWER_STATE.store(STATE_SHUTDOWN, Ordering::Relaxed);
}

extern "C" fn on_reboot(_: i32) {
    POWER_STATE.store(STATE_REBOOT, Ordering::Relaxed);
}

// ─── Public API ──────────────────────────────────────────

/// Install signal handlers. Call once during boot, after
/// logging is available (for the confirmation message).
pub fn install_signal_handlers() {
    let shutdown_action = SigAction::new(
        SigHandler::Handler(on_shutdown),
        SaFlags::empty(),
        SigSet::empty(),
    );
    let reboot_action = SigAction::new(
        SigHandler::Handler(on_reboot),
        SaFlags::empty(),
        SigSet::empty(),
    );

    // SAFETY: sigaction is async-signal-safe and we're installing
    // handlers that only write to an atomic, which is also safe.
    unsafe {
        let _ = sigaction(Signal::SIGTERM, &shutdown_action);
        let _ = sigaction(Signal::SIGINT, &shutdown_action);
        let _ = sigaction(Signal::SIGUSR1, &reboot_action);
    }

    log::ok("Signal handlers installed (TERM→off, USR1→reboot)");
}

/// Check if a shutdown or reboot has been requested.
/// Called every iteration of the main reap loop.
pub fn requested() -> bool {
    POWER_STATE.load(Ordering::Relaxed) != STATE_RUNNING
}

/// Execute the shutdown sequence. Does not return.
///
/// Sends SIGTERM to all processes, waits for graceful exit,
/// force-kills survivors, unmounts filesystems, and powers off
/// or reboots depending on which signal was received.
pub fn execute() -> ! {
    let mode = POWER_STATE.load(Ordering::Relaxed);
    let action = if mode == STATE_REBOOT {
        "Rebooting"
    } else {
        "Shutting down"
    };

    log::ok(action);

    // ── Phase 1: Ask all processes to exit ───────────────
    //
    // kill(-1, SIGTERM) sends SIGTERM to every process except
    // PID 1 itself. This gives services a chance to save state.
    log::ok("Sending SIGTERM to all processes");
    let _ = nix::sys::signal::kill(Pid::from_raw(-1), Signal::SIGTERM);

    // ── Phase 2: Wait up to 5 seconds ───────────────────
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        // Reap any children that exit during the grace period.
        if let Err(nix::errno::Errno::ECHILD) = waitpid(None, Some(WaitPidFlag::WNOHANG)) {
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }

    // ── Phase 3: Force kill survivors ────────────────────
    log::ok("Sending SIGKILL to remaining processes");
    let _ = nix::sys::signal::kill(Pid::from_raw(-1), Signal::SIGKILL);
    std::thread::sleep(Duration::from_millis(100));

    // Drain the process table.
    loop {
        if let Err(nix::errno::Errno::ECHILD) = waitpid(None, Some(WaitPidFlag::WNOHANG)) {
            break;
        }
    }

    // ── Phase 4: Unmount filesystems ─────────────────────
    //
    // Reverse order of mount_all(). Inner mounts first.
    // Errors are logged but don't prevent shutdown.
    log::ok("Unmounting filesystems");
    let unmounts = [
        "/sys/fs/pstore",
        "/sys/fs/cgroup",
        "/dev/shm",
        "/dev/pts",
        "/run",
        "/tmp",
        "/dev",
        "/sys",
        "/proc",
    ];

    for target in &unmounts {
        if let Err(e) = nix::mount::umount(*target) {
            // EINVAL = not mounted. Not an error during shutdown.
            if e != nix::errno::Errno::EINVAL {
                log::warn(&format!("umount {} failed: {}", target, e));
            }
        }
    }

    // ── Phase 5: Sync and power off ──────────────────────
    log::ok("Syncing disks");
    sync();

    if mode == STATE_REBOOT {
        log::ok("Rebooting now");
        let _ = reboot(RebootMode::RB_AUTOBOOT);
    } else {
        log::ok("Powering off");
        let _ = reboot(RebootMode::RB_POWER_OFF);
    }

    // reboot() should never return, but if it does, halt.
    loop {
        std::thread::sleep(Duration::from_secs(3600));
    }
}
