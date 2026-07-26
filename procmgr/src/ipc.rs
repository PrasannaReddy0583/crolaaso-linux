// SPDX-License-Identifier: GPL-2.0-only
//
// ipc.rs — Unix domain socket server for compositor communication.
//
// Protocol: newline-delimited JSON over a Unix stream socket.
// One connection at a time (only the compositor connects).
//
// Socket path: /run/crolaaso/procmgr.sock
//
// Read path:  socket → line buffer → serde_json → Command enum
// Write path: Event enum → serde_json → line buffer → socket
//
// The socket is non-blocking. We use poll() in main.rs to
// multiplex between the listening socket and the connected
// client. If no data is available, poll() returns immediately
// and we proceed to the monitoring tick.

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::{fs, io};

use crate::protocol::{Command, Event};

/// Socket path for the procmgr IPC endpoint.
pub const SOCKET_PATH: &str = "/run/crolaaso/procmgr.sock";

// ─── Server ──────────────────────────────────────────────

/// IPC server managing the Unix domain socket.
pub struct Server {
    listener: UnixListener,
    client: Option<Client>,
}

/// A connected compositor client with a buffered reader.
struct Client {
    reader: BufReader<UnixStream>,
    writer: UnixStream,
}

impl Server {
    /// Create the socket directory and bind the listener.
    ///
    /// Removes any stale socket file from a previous crash.
    pub fn bind() -> io::Result<Self> {
        // Ensure /run/crolaaso/ exists.
        fs::create_dir_all("/run/crolaaso")?;

        // Remove stale socket from a previous run.
        if Path::new(SOCKET_PATH).exists() {
            let _ = fs::remove_file(SOCKET_PATH);
        }

        let listener = UnixListener::bind(SOCKET_PATH)?;

        // Non-blocking so poll() can check for new connections
        // without stalling the monitoring loop.
        listener.set_nonblocking(true)?;

        Ok(Self {
            listener,
            client: None,
        })
    }

    /// Accept a new connection if one is pending.
    ///
    /// Only one client is supported. If a new connection arrives
    /// while one is active, the old one is dropped (compositor
    /// reconnected after a crash).
    pub fn accept(&mut self) {
        match self.listener.accept() {
            Ok((stream, _)) => {
                // Clone the stream: one for reading, one for writing.
                let writer = match stream.try_clone() {
                    Ok(w) => w,
                    Err(_) => return,
                };

                // Set read timeout so we don't block forever on
                // a slow or dead compositor.
                let _ = stream.set_read_timeout(Some(std::time::Duration::from_millis(10)));

                self.client = Some(Client {
                    reader: BufReader::new(stream),
                    writer,
                });
            }
            Err(ref e) if e.kind() == io::ErrorKind::WouldBlock => {
                // No pending connection — normal.
            }
            Err(_) => {
                // Accept failed — will retry next tick.
            }
        }
    }

    /// Read all available commands from the connected client.
    ///
    /// Returns a Vec of successfully parsed commands. Malformed
    /// lines are silently skipped (compositor bug, not our problem).
    pub fn read_commands(&mut self) -> Vec<Command> {
        let mut commands = Vec::new();

        let client = match self.client.as_mut() {
            Some(c) => c,
            None => return commands,
        };

        let mut line = String::new();
        loop {
            line.clear();
            match client.reader.read_line(&mut line) {
                Ok(0) => {
                    // EOF — compositor disconnected.
                    self.client = None;
                    break;
                }
                Ok(_) => {
                    let trimmed = line.trim();
                    if trimmed.is_empty() {
                        continue;
                    }
                    if let Ok(cmd) = serde_json::from_str::<Command>(trimmed) {
                        commands.push(cmd);
                    }
                }
                Err(ref e)
                    if e.kind() == io::ErrorKind::WouldBlock
                        || e.kind() == io::ErrorKind::TimedOut =>
                {
                    // No more data available right now.
                    break;
                }
                Err(_) => {
                    // Read error — drop the connection.
                    self.client = None;
                    break;
                }
            }
        }

        commands
    }

    /// Send an event to the connected compositor.
    ///
    /// Silently fails if no client is connected or the write
    /// fails (compositor may have crashed).
    pub fn send_event(&mut self, event: &Event) {
        let client = match self.client.as_mut() {
            Some(c) => c,
            None => return,
        };

        let mut json = match serde_json::to_string(event) {
            Ok(j) => j,
            Err(_) => return,
        };
        json.push('\n');

        if client.writer.write_all(json.as_bytes()).is_err() {
            // Write failed — compositor disconnected.
            self.client = None;
        }
    }

    /// Check if a compositor client is currently connected.
    pub fn has_client(&self) -> bool {
        self.client.is_some()
    }

    /// Clean up the socket file on shutdown.
    pub fn cleanup(&self) {
        let _ = fs::remove_file(SOCKET_PATH);
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.cleanup();
    }
}
