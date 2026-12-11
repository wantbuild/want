# VM Executor

The vm executor runs hardware virtual machines with [QEMU](https://www.qemu.org),
the general-purpose VMM. Each task boots one VM: `vm.amd64`, `vm.arm64`, and
`vm.riscv64` boot the named guest architecture from a kernel, an optional
initrd, any block devices the task names, and any virtio-fs shares it exposes.

The VM executor runs the guest on hardware. `stdlib/linux` builds a
`MachineTask` and boots it, so Linux containers run as VM guests. A guest that matches the host runs on real
virtualized hardware (KVM); every other guest runs under QEMU's TCG emulation.
The guest kernel is the task's kernel, not the host's, and guest code cannot
reach the host except through the emulated devices.

## Task

Every vm op takes the same `MachineTask` (the name is historical: the op name,
not the task, selects the guest architecture):

| field    | meaning |
| -------- | ------- |
| `kernel`  | the kernel image for the guest architecture (a `bzImage` on amd64, an `Image` on arm64 and riscv64), a flat single-file Segment |
| `kargs`   | extra kernel command line arguments, in order |
| `initrd`  | the initial ramdisk, if any |
| `devices` | the device list: one `fs` device (its mount table), plus any `net`, `block`, or `shm` devices |
| `stdio`   | the guest process stream wiring: a stdin source and stdout/stderr sinks (job log or host port) |

Every input is a `wantfs.Segment`, so a task is exactly the bytes the VM boots
with and the op is hermetic: the same task always produces the same result, and
results are cached like any other op. A read-write block device is staged as a
fresh writable copy per run, so guest writes never persist — except the device
the task declares as its output, which is what a run produces (see Output).

The `kernel` and `initrd` must be flat single-file Segments (the shape
`want.pick` produces for a file). A tree Segment is rejected with
`error.NotAFile`.

## Result

A clean stop is a result: `VmResult{ exit_code, output }` with `exit_code` 0 —
the field is kept because the status is free — and `output` the artifact the
task asked for:

| variant             | meaning |
| ------------------- | ------- |
| `none`              | the task declared no output |
| `block: Segment`    | a disk image the guest wrote: a flat single-file Segment |
| `virtiofs: Segment` | a directory the guest wrote: a tree Segment |

A guest that means to succeed powers the VM off (an ACPI shutdown); a guest
that means to fail can reset the VM or panic. The executor does not trust
QEMU's process exit code to tell these apart, because a reset and a clean
poweroff can both end with status 0. It runs QEMU with a QMP monitor and
`-no-shutdown` and classifies the stop from the monitor's events: a guest
shutdown (`SHUTDOWN` with reason `guest-shutdown`) is the only success; a
guest reset, a guest panic (`GUEST_PANICKED`, from the `pvpanic` device the
executor attaches), a watchdog event, or any early QEMU exit is a failure.

A failure is an application failure whose value is a status. The build system
never caches a failure, so a run that failed is not remembered as this task's
result. The status values are the VMM's (or the host's) and are not part of
this contract.

Either stop is observable, so a VM run either produces a result or fails; it
does not hang. A panicking guest fails the task instead of stalling it, and a
guest that stops responding is bounded by the task's ceiling and fails when the
ceiling expires.

The guest's serial console streams to the job's `console` log and QEMU's own
logs to the `vmm` log. The guest process's stdout and stderr are kept apart:
the executor attaches a virtio-serial device with two ports named `stdout` and
`stderr`, and a guest that opens them (see the `vmzig` init) gets the two
streams in the job's `stdout` and `stderr` logs. Use `want logs` to read them.

## Output

At most one output per task, counting `block` and `fs` together; a task that
declares more fails with `error.TooManyOutputs`. An output device is created
empty for the run, and is the one thing that survives it:

- `BlockDev.Source.output{size}` attaches a fresh, sparse disk of `size` bytes
  (the guest sees an unformatted disk at its place in `block` order: `vda`,
  `vdb`, ...). Its contents are captured as a flat Segment.
- `FSSource.output{size}` is a writable upper captured as a tree Segment.
  `size` is the intended capacity in bytes, advisory today.

An output device is writable and nonzero-sized, whatever the task says
(`error.OutputNotWritable`, `error.InvalidOutputSize`). Capture happens only
after a clean stop: a failed run produces no artifact, and the staged disk or
share is removed with the job.

`FSSource.snapshot{Segment}` is the read-only lower counterpart. Every
filesystem mount is a snapshot-backed overlay served by the executor's
vhost-user-fs backend; mounts are routed by guest path within one device,
not tagged by index. Shares are tagged by
position — the first is `fs0`, the next `fs1` — so a guest mounts one with
`mount -t virtiofs fs0 /mnt`.

Every input is backed by the store and every output lands in it: a captured
disk image or directory is a content-addressed Segment like any other, ready to
feed another op.

## Running QEMU

The QEMU binary is resolved in order:

1. the executor's `qemu_path` (tests and programmatic callers),
2. the `WANT_QEMU` environment variable (`want config` reports its value),
3. the guest architecture's emulator on `PATH`: `qemu-system-x86_64`,
   `qemu-system-aarch64`, or `qemu-system-riscv64`.

The executor runs the emulator with KVM (`-accel kvm -cpu host`) when the guest
matches the host architecture, and under TCG emulation (`-accel tcg -cpu max`)
otherwise, on the machine the architecture uses (`q35` for amd64, `virt` for
arm64 and riscv64). The guest's RAM and vCPU count come from the job's resource
ceiling: `budget.memory` becomes `-m` (a 256 MiB default when unset) and
`budget.cpu` becomes `-smp`. The admission queue reserves the ceiling before
the job starts (as it does for `linux.cspawn`).

Block devices are `-drive if=virtio` with the format pinned (`raw` or `qcow2`)
because the staged file has no extension to probe. Kernel and initrd are
`-kernel` and `-initrd`. The kernel command line is `-append`, built from the
machine's console (`console=ttyS0` on amd64 and riscv64, `console=ttyAMA0` on
arm64) and `quiet loglevel=3`, plus the task's `kargs`, so the task can raise
the log level or select a different console.

The kernel serial console is a `-chardev file` on the job's `console` log,
attached with `-serial chardev:console`. The guest process's stdout and stderr
are a `virtio-serial-pci` device with two `virtserialport`s named `stdout` and
`stderr`, each a `-chardev file` on the matching job log. This is QEMU's
equivalent of crosvm's vhost-user-console: the guest sees the same named
`/dev/vportXpY` devices, and the executor needs no in-process backend.

A QMP monitor (`-qmp unix:...,server=on,wait=off`) together with
`-no-shutdown` is how the executor classifies a stop: the guest's own request
is read from the monitor events, and QEMU is left running until the executor
has an answer, then stopped. Without `-no-shutdown` QEMU exits before its
events can be read, and a reset is indistinguishable from a clean poweroff.

Virtio-fs is not built into QEMU, so each share is served by the executor's
own in-process vhost-user-fs backend (`vhost_fs.zig`) on a unix socket, which
QEMU attaches as a `vhost-user-fs-pci` device with the share's tag. There is no
external `virtiofsd` daemon to start, resolve, or wait for. The backend speaks
the vhost-user protocol and serves FUSE requests over an overlay: a read-only
lower snapshot shadowed by a writable local upper, with copy-up and whiteouts.
Only the writable upper of an output mount is captured.

The usermode executor (`vm.<arch>_u`) also serves an HTTP device. It is a
mounted region of shared guest RAM split into a control block and request and
response buffers. The guest writes a serialized request, the host performs it
through the granted `sys.http.HTTPClient` capability, and writes the response
back. It is served in-process like the virtio-fs backend; the protocol lives in
`stdlib/dnu/svc/http.zig` and the host adapter in `src/exec/vm/http.zig`. The
guest reaches it through `dnu/user.sandbox` and `dnu/svc/http.Client`.

Guest network interfaces are `-netdev vhost-user` devices, one `virtio-net-pci`
per task entry, connected to the executor's in-process vhost-user-net backend
(see `vhost_net.zig`), which moves the frames to the userspace stack (usnet).
QEMU requires a shared memory backend for any vhost-user device, so the
executor allocates guest RAM as a shared `memory-backend-memfd` whenever a
share or interface is present.

QEMU is only available on Linux. A guest that matches the host architecture
(amd64 on amd64, arm64 on arm64, riscv64 on riscv64) runs under KVM, which
needs a readable and writable `/dev/kvm` (membership in the `kvm` group is the
usual setup). Every other guest runs under TCG emulation, which needs no KVM
and is much slower. A missing QEMU or (for a KVM guest) an unusable
`/dev/kvm` fails the task with an application error, so the failure is never
cached.

## Security

QEMU runs the VMM and its device emulation on the host without a device jail:
it has no built-in minijail pivot root. The isolation boundary
is the virtual machine itself and the fact that the executor stages exactly the
task's inputs into the job scratch dir: the guest sees only the kernel, initrd,
block images, and share directories, and has no path to the rest of the host
filesystem. What it writes outside an output device is discarded when the job
ends. Running QEMU inside a want container or under an external sandbox is
future work.

The vhost-user backends (`vhost_net`, `vhost_fs`) are the only host processes
the guest can influence, and they expose no host filesystem beyond the share
directories. Unlike `virtiofsd`, the in-process `vhost_fs` backend does not run
under a user-namespace sandbox: it runs with the executor's privileges and
confines guest paths to the share root itself (lookup names are a single
component; `..` and absolute paths are refused; read-only operations refuse
non-regular files), but a hardened jail is still future work.

## Tests

`src/exec/vm/root_test.zig` covers the contract against a real QEMU (the
guest-booting tests take a kernel, and one an initrd, from the environment and
skip without them). The command builder is checked for all three
architectures, and an arm64 boot test runs under TCG when its kernel and initrd
are supplied. `stdlib/zig/vmzig/smoke.want` and `stdlib/vm/net_smoke.want`
cover the whole path end to end: the first builds a Zig binary inside a guest
that mounts snapshot and output shares, and the second boots a guest that
fetches a URL through the vhost-user-net backend. See DEV.md for how to run
them.

## Cache caveat

A task's identity does not include the QEMU build. Two hosts with
different versions can serve each other's cached results. The standard library
the task key names only the op and its inputs, so two hosts with different
QEMU builds can serve each other's cached results; folding the VMM revision
into the Task is future work.`stdlib/vm/crosvm` remains as a package.

## Future work

- Seeded outputs: start an output device from a Segment (copy it in, let the
  guest modify it) instead of empty, and allow more than one output per task.
- Content-addressed staging: cache staged kernel/initrd/images and
  materialized snapshots under the executor state dir, so repeated runs do
  not rewrite multi-GB trees.
- Sparse-aware capture: skip holes when importing an output disk, instead of
  reading the whole image.
- More task fields: disk `root`/`bootindex`, memory size separate from the job
  ceiling, and a QEMU monitor/guest-agent channel for graceful stop and events.
