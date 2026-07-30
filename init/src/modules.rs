// SPDX-License-Identifier: GPL-2.0-only
//
// modules.rs — Kernel module loading at boot.
//
// Hardware drivers compiled as modules (=m in .config) are not
// available until explicitly loaded. This module handles two
// strategies:
//
//   1. Static: Read /etc/modules-load.d/*.conf and load each
//      listed module name via /sbin/modprobe (or busybox modprobe).
//
//   2. Coldplug: Walk /sys/devices/ and trigger uevent replays
//      so the kernel's built-in module autoloading fires for
//      every detected device. This catches hardware that was
//      present at boot before any userspace was running.
//
// Both strategies are best-effort. A missing module is logged
// but never halts the boot — the device simply won't work.

use std::ffi::CString;
use std::fs;
use std::path::Path;

use nix::sys::wait::waitpid;
use nix::unistd::{ForkResult, execve, fork};

use crate::log;

// ─── Configuration ───────────────────────────────────────

/// Directory containing module lists. Each .conf file has one
/// module name per line. Comments (#) and blank lines are ignored.
/// This matches the systemd-modules-load.d(5) format.
const MODULES_DIR: &str = "/etc/modules-load.d";

/// Path to modprobe. BusyBox provides this as a symlink.
const MODPROBE_PATH: &str = "/usr/bin/modprobe";

// ─── Public API ──────────────────────────────────────────

/// Load all kernel modules specified in configuration files.
///
/// Note: we no longer trigger coldplug uevents here. The old
/// approach walked /sys/devices/ and wrote "add" to every uevent
/// file, but with kmod (production modprobe), each uevent triggers
/// real module loading work — causing the boot to hang for tens of
/// seconds. All needed modules are listed in /etc/modules-load.d/
/// and kmod resolves their dependencies automatically.
///
/// If we need auto-detection of unlisted hardware in the future,
/// the proper solution is udevd (or a minimal equivalent), not a
/// brute-force sysfs walk.
pub fn load_all() {
    // When there is no /lib/modules directory, the kernel was compiled
    // with all drivers built-in (=y) or we are in an initramfs without
    // modules. Skip loading — calling modprobe would only produce
    // misleading errors on stderr.
    if !Path::new("/lib/modules").exists() {
        return;
    }

    load_from_config();
}

// ─── Static Module Loading ───────────────────────────────

/// Read every .conf file in /etc/modules-load.d/ and load each
/// module name found. Files that don't exist or can't be read
/// are silently skipped.
fn load_from_config() {
    let entries = match fs::read_dir(MODULES_DIR) {
        Ok(e) => e,
        Err(_) => {
            // No modules-load.d directory is normal on minimal systems.
            return;
        }
    };

    let mut count: u32 = 0;

    for entry in entries.flatten() {
        let path = entry.path();

        // Only process .conf files.
        if path.extension().is_none_or(|e| e != "conf") {
            continue;
        }

        let content = match fs::read_to_string(&path) {
            Ok(c) => c,
            Err(e) => {
                log::warn(&format!("Cannot read {}: {}", path.display(), e));
                continue;
            }
        };

        for line in content.lines() {
            let name = line.trim();

            // Skip comments and blank lines.
            if name.is_empty() || name.starts_with('#') {
                continue;
            }

            if load_module(name) {
                count += 1;
            }
        }
    }

    if count > 0 {
        log::ok(&format!("Loaded {} kernel modules", count));
    }
}

/// Fork and exec modprobe to load a single module by name.
/// Returns true if modprobe exits successfully.
///
/// Why fork+exec instead of init_module() syscall?
/// modprobe resolves module dependencies (e.g., loading
/// snd_hda_intel also loads snd_hda_codec). The syscall
/// only loads a single .ko file with no dependency resolution.
fn load_module(name: &str) -> bool {
    // Validate module name: only alphanumeric, underscore, hyphen.
    // This prevents command injection via crafted .conf files.
    if !name
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
    {
        log::error(&format!("Invalid module name: {}", name));
        return false;
    }

    let modprobe = match CString::new(MODPROBE_PATH) {
        Ok(c) => c,
        Err(_) => return false,
    };
    let module_name = match CString::new(name) {
        Ok(c) => c,
        Err(_) => return false,
    };

    // -q: quiet — don't print errors for modules that don't exist.
    // This is common when a .conf lists modules for hardware that
    // isn't present on this particular machine.
    let quiet_flag = CString::new("-q").unwrap();
    let argv = [modprobe.clone(), quiet_flag, module_name];
    let envp: [CString; 0] = [];

    match unsafe { fork() } {
        Ok(ForkResult::Child) => {
            let _ = execve(&modprobe, &argv, &envp);
            // execve failed — modprobe binary is missing.
            std::process::exit(127);
        }
        Ok(ForkResult::Parent { child }) => {
            // Wait for modprobe to finish before loading the next
            // module. Module loading order can matter (dependencies).
            match waitpid(Some(child), None) {
                Ok(nix::sys::wait::WaitStatus::Exited(_, 0)) => true,
                _ => {
                    // Exit code != 0 means the module wasn't found or
                    // failed to load. Not fatal — log and continue.
                    log::warn(&format!("modprobe {} failed", name));
                    false
                }
            }
        }
        Err(e) => {
            log::error(&format!("fork for modprobe failed: {}", e));
            false
        }
    }
}

// ─── Coldplug Uevent Replay ─────────────────────────────

/// Walk /sys/devices/ and write "add" to every uevent file.
///
/// This triggers the kernel to re-emit device discovery events
/// for all hardware that was detected before userspace was ready.
/// The kernel's built-in module autoloader responds to these
/// events by loading the appropriate driver module.
///
/// This is the same mechanism that udev uses during early boot.
/// Since Crolaaso doesn't run udevd (yet), we trigger it manually.
///
/// Skipped entirely if /lib/modules doesn't exist — there are no
/// loadable modules, so triggering uevents would be wasted I/O.
fn trigger_coldplug() {
    // Guard is redundant (load_all checks), but kept for safety.
    if !Path::new("/lib/modules").exists() {
        return;
    }

    let mut count: u32 = 0;
    walk_uevents(Path::new("/sys/devices"), &mut count, 0);

    if count > 0 {
        log::ok(&format!("Coldplug: triggered {} device uevents", count));
    }
}

/// Maximum depth for sysfs walk. Prevents runaway recursion
/// into deeply nested virtual device hierarchies.
const MAX_UEVENT_DEPTH: u32 = 12;

/// Recursively walk a sysfs subtree, writing "add" to every
/// uevent file found. Errors are silently ignored — sysfs
/// contains many files that are read-only or otherwise
/// not writable, and that's expected.
fn walk_uevents(dir: &Path, count: &mut u32, depth: u32) {
    if depth > MAX_UEVENT_DEPTH {
        return;
    }

    let entries = match fs::read_dir(dir) {
        Ok(e) => e,
        Err(_) => return,
    };

    for entry in entries.flatten() {
        let path = entry.path();

        if path.is_dir() {
            walk_uevents(&path, count, depth + 1);
        } else if path.file_name().is_some_and(|n| n == "uevent") {
            // Writing "add" to a uevent file tells the kernel to
            // re-emit the ADD event for this device, which triggers
            // automatic module loading if a matching driver exists.
            if fs::write(&path, "add").is_ok() {
                *count += 1;
            }
        }
    }
}
