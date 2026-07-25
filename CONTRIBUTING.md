# Contributing to Crolaaso Linux

## Code Standards

This is a PID 1 init system. The bar is higher than normal software.
If this binary crashes, the entire machine is dead.

### The Cardinal Rules

1. **No `unwrap()` in production code.**
   Every fallible operation must be handled with `match`, `if let`,
   `unwrap_or()`, or `?`. The only exception is `CString::new()` on
   a hardcoded literal (which cannot fail).

2. **No `panic!()` in production code.**
   PID 1 panicking is a kernel panic. Use `log::error()` and
   graceful fallback instead.

3. **No unbounded allocations.**
   Don't read arbitrary-length data into memory. Use fixed-size
   buffers or cap reads with explicit limits.

4. **Every error is logged.**
   Even if you handle a failure gracefully, log it. When debugging
   a boot failure at 2 AM, logs are all you have.

5. **No silent failures.**
   `let _ = some_operation();` is only acceptable for truly
   inconsequential operations (like flushing a log file).

### Code Style

- **SPDX header** on every source file: `// SPDX-License-Identifier: GPL-2.0-only`
- **Module doc comment** at the top of each file explaining purpose
- **Comments explain WHY, not WHAT** — the code shows what, comments show reasoning
- **Function doc comments** (`///`) on all public functions
- **No abbreviations in names** — `mount_filesystem`, not `mnt_fs`
- Run `cargo clippy` with zero warnings before committing
- Run `cargo fmt` for consistent formatting

### Commit Messages

Follow this format:

```
component: short summary (imperative mood)

Detailed explanation of WHY this change was made.
What problem does it solve? What was the alternative?
Link to any relevant docs or issues.

Signed-off-by: Your Name <email@example.com>
```

Examples:
```
mount: add pstore mount for kernel panic log preservation

The pstore filesystem preserves kernel panic logs across reboots.
Without this, a kernel panic during development leaves no trace
of what went wrong. Mounted at /sys/fs/pstore with default flags.

setup: cap background cgroup tier to 5% CPU

Unfocused applications should not compete with the compositor
or audio pipeline. The 5000/100000 microsecond quota ensures
background apps get enough CPU for housekeeping but cannot
cause frame drops or audio glitches.
```

### Module Responsibilities

```
main.rs       Orchestration ONLY. Calls other modules in sequence.
              Contains the reap loop and shell spawning.
              Should not contain business logic.

mount.rs      Virtual filesystem assembly. Runs before /proc exists.
              Errors here are fatal — propagated to main() for halt.

log.rs        Timestamped logging to console and /var/log/boot.log.
              Zero-heap implementation using stack buffers.
              Must work even if /proc is partially available.

setup.rs      Post-mount configuration. All operations are best-effort.
              Failures are logged but never halt the boot.

service.rs    Service lifecycle: parse config → start → supervise.
              Handles fork/exec, crash detection, restart backoff.

shutdown.rs   Signal handlers and ordered teardown sequence.
              SIGTERM → stop services → unmount → sync → poweroff.
```

### Testing

#### On your Arch system (unit tests)

```bash
cd init
cargo test
cargo clippy
```

#### In QEMU (integration tests)

```bash
# Build static binary
cargo build --release --target x86_64-unknown-linux-musl

# Copy to rootfs and repack initramfs
cp target/x86_64-unknown-linux-musl/release/crolaaso-init \
   ../kernel/rootfs/usr/bin/
cd ../kernel/rootfs
find . | cpio -H newc -o 2>/dev/null | gzip > ../initramfs.cpio.gz

# Boot and verify
qemu-system-x86_64 \
    -kernel ../linux-6.15.4/arch/x86/boot/bzImage \
    -initrd ../initramfs.cpio.gz \
    -append "console=ttyS0 loglevel=3" \
    -nographic -m 512M -smp 2 -enable-kvm
```

#### Checklist before committing

```
[ ] cargo check passes
[ ] cargo clippy has zero warnings
[ ] cargo fmt produces no changes
[ ] No unwrap() in production code (grep -rn "unwrap()" src/)
[ ] No panic!() in production code (grep -rn "panic!" src/)
[ ] All public functions have /// doc comments
[ ] Every file has SPDX license header
[ ] Tested in QEMU (if changing boot-critical code)
```

## Architecture Decisions

### Why Rust?

- Memory safety without garbage collection — critical for PID 1
- Zero-cost abstractions — no runtime overhead
- Excellent error handling — `Result<T,E>` forces you to handle failures
- Static binary with musl — no shared library dependencies

### Why not systemd/OpenRC/runit?

Crolaaso is a single-user, single-laptop OS. We need ~6 services
started in a known order. A full service manager adds thousands of
lines of code, configuration complexity, and attack surface for
zero benefit in this use case.

### Why stack-allocated logging?

The log module runs before and during critical boot stages. Heap
allocation failures during early boot could cascade into init
crashes. Stack buffers are bounded, predictable, and never fail
to allocate.
