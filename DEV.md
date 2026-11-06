# Development Process

- `./want.sh` is the bootstrap script.  It builds WBS in debug mode, and then runs it, passing on all arguments.
- `zig build test` is the test suite.  Run this while making changes.
- `./want.sh build-git` is CI.  This must pass before merging, it builds all project artifacts.
- The environment variable `WANT_STATE_DIR` can be used to change where want stores its state (defaults to `$HOME/.want`; `want config` prints it).
- The environment variable `WANT_CROSVM` names the crosvm binary the `vm.amd64` executor runs (defaults to `crosvm` on PATH; `want config` prints it). `want build build/crosvm` builds the pinned crosvm for the host.
- The `vm.amd64` tests run against that real crosvm (they skip without one). They also need a usable `/dev/kvm` (they skip without it): a host with a crosvm but no hypervisor cannot boot a guest, so the tests report the host as unsupported rather than failing. The ones that boot a guest also need a kernel in `WANT_VM_TEST_KERNEL` (e.g. `/boot/vmlinuz-linux`), and the one that boots to a login needs `WANT_VM_TEST_INITRD`; without them those tests skip. The per-stream console test needs `WANT_VM_TEST_CONSOLE_INITRD`, pointing at an initramfs whose `/init` discovers the vhost-user-console ports by name and writes `stdout-line` to the port named `stdout` and `stderr-line` to the one named `stderr` before powering off; without it that test skips.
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
