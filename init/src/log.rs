// SPDX-License-Identifier: GPL-2.0-only
//
// log.rs — Boot logging with uptime timestamps.
//
// Every message is written to both stderr (console) and a
// persistent log file at /var/log/boot.log. All formatting
// uses a stack-allocated buffer to avoid heap allocations
// in the critical boot path.
//
// Output format:
//   [   0.02s] [ OK    ] Virtual filesystems mounted
//   [   0.03s] [ WARN  ] /etc/hostname not found, using default
//   [   0.04s] [ ERROR ] seatd binary missing

use std::fs::{File, OpenOptions};
use std::io::{Read, Write};

/// Path to the persistent boot log on disk.
const LOG_PATH: &str = "/var/log/boot.log";

// ─── Initialization ─────────────────────────────────────

/// Create /var/log/ and open boot.log for this session.
/// Called once from main(), immediately after mount_all().
pub fn init() {
    let _ = std::fs::create_dir_all("/var/log");
    if let Ok(mut f) = File::create(LOG_PATH) {
        let _ = f.write_all(b"=== crolaaso-init boot log ===\n");
    }
}

// ─── Public Logging Functions ────────────────────────────

pub fn ok(msg: &str) {
    emit("OK", msg);
}
pub fn warn(msg: &str) {
    emit("WARN", msg);
}
pub fn error(msg: &str) {
    emit("ERROR", msg);
}

// ─── Internals ───────────────────────────────────────────

/// Format a timestamped log line into a stack buffer and write
/// it to both stderr and the on-disk log file.
fn emit(level: &str, msg: &str) {
    let uptime = read_uptime();

    // 512 bytes is generous for any single log line.
    let mut buf = [0u8; 512];
    let mut cur = std::io::Cursor::new(&mut buf[..]);

    if writeln!(cur, "[{:>7.2}s] [ {:<5} ] {}", uptime, level, msg).is_ok() {
        let n = cur.position() as usize;
        let line = &buf[..n];

        // Console output (visible on screen during boot).
        let _ = std::io::stderr().write_all(line);

        // Persistent log (survives until next boot).
        if let Ok(mut f) = OpenOptions::new().append(true).open(LOG_PATH) {
            let _ = f.write_all(line);
        }
    }
}

/// Public accessor for current uptime. Used by main.rs to
/// print total boot time.
pub fn uptime() -> f64 {
    read_uptime()
}

/// Read system uptime from /proc/uptime.
/// Returns 0.0 if /proc is not yet mounted (pre-mount logging).
fn read_uptime() -> f64 {
    let mut f = match File::open("/proc/uptime") {
        Ok(f) => f,
        Err(_) => return 0.0,
    };

    let mut buf = [0u8; 64];
    let n = match f.read(&mut buf) {
        Ok(n) if n > 0 => n,
        _ => return 0.0,
    };

    // /proc/uptime format: "12345.67 98765.43\n"
    // We only need the first number (system uptime in seconds).
    std::str::from_utf8(&buf[..n])
        .ok()
        .and_then(|s| s.split_whitespace().next())
        .and_then(|s| s.parse().ok())
        .unwrap_or(0.0)
}
