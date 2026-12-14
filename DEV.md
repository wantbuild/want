# Development Process

- `./want.sh` is the bootstrap script.  It builds WBS in debug mode, and then runs it, passing on all arguments.
- `zig build test` is the test suite.  Run this while making changes.
- `./want.sh build-git` is CI.  This must pass before merging, it builds all project artifacts.
- The environment variable `WANT_STATE_DIR` can be used to change where want stores its state (defaults to `$HOME/.want`; `want config` prints it).
- The environment variable `WANT_QEMU` names the directory holding the QEMU binaries the `vm.amd64`, `vm.arm64`, and `vm.riscv64` executors run (each arch's `qemu-system-x86_64`, `qemu-system-aarch64`, or `qemu-system-riscv64` under it; unset, those are looked up on PATH; `want config` prints it). The standard library still builds a pinned crosvm (`want build build/crosvm`), which the executor no longer runs.
- Environment variables that exist only for tests are named `WANT_TEST_*` (for example `WANT_TEST_VM_KERNEL`); variables that are part of the user-facing surface keep the `WANT_` prefix (for example `WANT_STATE_DIR`, `WANT_QEMU`, `WANT_LOG_LEVEL`).
- The `vm.amd64` tests run against that real QEMU (they skip without one). They also need a usable `/dev/kvm` (they skip without it): a host with QEMU but no hypervisor cannot boot a guest, so the tests report the host as unsupported rather than failing. The ones that boot a guest also need a kernel in `WANT_TEST_VM_KERNEL` (e.g. `/boot/vmlinuz-linux`), and the one that boots to a login needs `WANT_TEST_VM_INITRD`; without them those tests skip. The per-stream console test needs `WANT_TEST_VM_CONSOLE_INITRD`, pointing at an initramfs whose `/init` discovers the virtio-serial ports by name and writes `stdout-line` to the port named `stdout` and `stderr-line` to the one named `stderr` before powering off; without it that test skips. The vhost-user-net test needs `WANT_TEST_VM_NET_INITRD`, pointing at an initramfs whose `/init` loads the virtio-net driver and brings the interface up (QEMU sets up the vrings when the guest driver starts the device); without it that test skips. An arm64 guest runs under TCG emulation, so the `vm.arm64` boot test needs `WANT_TEST_VM_ARM64_KERNEL` and `WANT_TEST_VM_ARM64_INITRD` (an arm64 kernel Image and initramfs) and skips without them; it needs no KVM.
- The environment variable `WANT_LOG_LEVEL` sets CLI log verbosity: `error` (default), `warn`, `info`, or `debug`. Use `info` to see the per-job log lines again while developing.
- `std.Io` before `std.mem.Allocator` in argument lists.
- New public APIs (`pub const`, `pub fn`) should be avoided unless a human who knows what's going on has asked for them.

## Test output

`zig build test` runs each test artifact under Zig's build-runner protocol over stdin/stdout (`--listen=-`). A passing test that writes to stderr is printed by the build runner as a `run test w` step followed by a phantom `failed command: .../test ... --listen=-` line; a write to stdout corrupts the protocol outright.

## Do

- Gate test-reachable diagnostics with `if (comptime !builtin.is_test) return;` (see `src/sys/job.zig`'s `logStart`/`logEnd`, `src/exec/linux/linux.zig`'s `warn`, `src/exec/io/download.zig`'s `warn`) or route them to a job log (`openLog` writes into the job scratch).
- Spawn children with captured stdio: `std.process.run` (pipes by default), or `std.process.spawn` with `.pipe`, `.ignore`, or a log file.
- Back stdio ports in tests with a tmp file or `/dev/null`, and assert on what was captured.
- Take allocators `std.mem.Allocator` as a parameter 

## Don't
- Don't use `std.debug.print` or `std.log.warn/err` from code a test can reach. `std.log.err` fails the step (error logs count against the suite); `std.log.info` is hidden only at the default test log level.
- Don't spawn with `.inherit` from test-reachable code: an inherited stdin can steal the runner's test commands, an inherited stdout interleaves with the protocol, and an inherited stderr becomes the step's stderr.
- Don't bind `std.Io.File.stdout()`/`stderr()` as ports in tests.
- Don't reach for `--error-style minimal`: it hides the `failed command:` line but not the `w` warning or the stderr behind it.
- Don't avoid taking an allocator parameter by using `std.heap.page_allocator` outside of the main.
- Don't add environment variables. Configuration belongs in task fields, CLI flags, or build inputs, not process-global state: an environment variable is invisible in the task graph, easy to leave stale, and already overused here (`WANT_STATE_DIR`, `WANT_QEMU`, `WANT_LOG_LEVEL`, the `WANT_TEST_*` knobs). If a test needs a knob, pass it through the test or skip; if a user needs a knob, make it a flag.
