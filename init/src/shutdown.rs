// SPDX-License-Identifier: GPL-2.0-only
//
// shutdown.rs — Signal handling and graceful shutdown.
//
// Milestone 4 placeholder. Will implement:
//   - SIGTERM handler  → graceful shutdown
//   - SIGUSR1 handler  → reboot
//   - SIGCHLD handler  → wake reap loop
//   - Ordered service teardown
//   - Filesystem unmount and sync
//   - reboot(POWER_OFF) / reboot(RESTART)
