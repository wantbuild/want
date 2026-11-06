# VM Executor

The vm executor runs hardware virtual machines with [crosvm](https://crosvm.dev),
Chrome OS's VMM. Each task boots one VM: `vm.amd64` boots an amd64 guest from a
kernel, an optional initrd, any block devices the task names, and any virtio-fs
shares it exposes.

Unlike the linux executor, which virtualizes a host process tree, the VM
executor runs the guest on real virtualized hardware (KVM). The guest kernel is
the task's kernel, not the host's, and guest code cannot reach the host except
through the emulated devices.

## Task

`vm.amd64` takes an `AMD64Task`:

| field    | meaning |
| -------- | ------- |
| `kernel` | the kernel image to boot (a `bzImage` on x86_64), a flat single-file Segment |
| `kargs`  | extra kernel command line arguments, in order |
| `initrd` | the initial ramdisk, if any |
| `block`  | block devices to attach, in order (the guest sees `vda`, `vdb`, ...) |
| `fs`     | virtio-fs shares, in order (the guest mounts them as `fs0`, `fs1`, ...) |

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

Any other crosvm status is an application failure whose value is the status
itself. The build system never caches a failure, so a run that failed is not
remembered as this task's result:

| code | meaning |
| ---- | ------- |
| 1    | crosvm itself failed: the VMM could not build or run the VM (a jail that cannot start, unusable KVM, an unloadable kernel, ...) |
| 32   | the guest requested a reset |
| 33   | the VM crashed |
| 34   | the guest kernel panicked (pvpanic) |
| 35   | crosvm rejected its arguments (e.g. an installed crosvm older than this executor's) |
| 36   | watchdog reset |
| 255  | the VMM process was killed by a signal |

Exit 0 means crosvm stopped the VM without a classified failure event, not that
the guest did its job: a kernel that panics without pvpanic can still end as 0.
A guest that means to signal failure should rely on a status crosvm classifies
(a clean guest shuts the VM down; a panicking one enables pvpanic).

The guest's serial console streams to the job's `console` log and crosvm's own
logs to the `vmm` log. The guest process's stdout and stderr are kept apart:
the executor attaches a vhost-user-console device whose two ports are named
`stdout` and `stderr`, and a guest that opens them (see the `vmzig` init) gets
the two streams in the job's `stdout` and `stderr` logs. Use `want logs` to
read them.

## Output

At most one output per task, counting `block` and `fs` together; a task that
declares more fails with `error.TooManyOutputs`. An output device is created
empty for the run, and is the one thing that survives it:

- `BlockDev.Source.output{size}` attaches a fresh, sparse disk of `size` bytes
  (the guest sees an unformatted disk at its place in `block` order: `vda`,
  `vdb`, ...). Its contents are captured as a flat Segment.
- `FSDev.output{size}` shares a fresh, empty directory, captured as a tree
  Segment. `size` is the intended capacity in bytes, advisory today (the
  directory itself is not size-limited, as for `linux.cspawn` drives).

An output device is writable and nonzero-sized, whatever the task says
(`error.OutputNotWritable`, `error.InvalidOutputSize`). Capture happens only
after a clean stop: a failed run produces no artifact, and the staged disk or
share is removed with the job.

`FSDev.snapshot{Segment}` is the input counterpart: a read-only copy of a
stored tree, materialized into the job's scratch dir with its write bits
cleared, so the guest cannot change its own inputs (writes would be discarded
either way, since only an output share is captured). Shares are tagged by
position — the first is `fs0`, the next `fs1` — so a guest mounts one with
`mount -t virtiofs fs0 /mnt`.

Every input is backed by the store and every output lands in it: a captured
disk image or directory is a content-addressed Segment like any other, ready to
feed another op.

## Running crosvm

The crosvm binary is resolved in order:

1. the executor's `crosvm_path` (tests and programmatic callers),
2. the `WANT_CROSVM` environment variable (`want config` reports its value),
3. `crosvm` on `PATH`.

A pinned crosvm can be built from source with the `vm/crosvm` standard-library
package: `want build build/crosvm.want` produces the binary, and
`WANT_CROSVM` can point at it.

The executor runs `crosvm run` in crosvm's default multiprocess mode: one VM
per process, device emulation in minijail-jailed child processes, with the
serial console on stdout. Shares are attached as
`--shared-dir <job>/fs-<n>:fs<n>:type=fs` (crosvm's `--shared-dir` defaults to a
9p device, so the type is pinned), and the output disk as a `--block` path
without `ro=true`. crosvm is only available for Linux hosts with KVM
(`/dev/kvm` must be readable and writable; membership in the `kvm` group is the
usual setup), and KVM only virtualizes a host's own architecture, which is why
the op name carries the guest architecture: `vm.amd64` requires an amd64 host.
A missing crosvm or an unusable `/dev/kvm` fails the task with an application
error, so the failure is never cached.

The console is a `vhost_console` backend the executor runs in process (`--vhost-user
type=console,socket=...`), modelled on `vhost_net`: crosvm connects, the backend
negotiates a multiport virtio-console, and the guest driver's `/dev/vportXpY`
devices carry the port names `stdout` and `stderr` from the backend's control
messages. Bytes the guest writes to a port land in the matching job log. The
queue size is capped at 256: crosvm's frontend otherwise offers 32768-entry
queues, and a guest that fills its receive queues with pages runs itself out of
memory. Attaching a vhost-user console suppresses crosvm's default serial
console, so the executor also passes an explicit 8250 console on stdout; the
kernel's output is the `console` log, not the process's stdout.

The guest's RAM and vCPU count come from the job's resource ceiling:
`limits.memory` becomes `--mem size=<MiB>` and `limits.cpu` becomes
`--cpus num-cores=<n>`. The admission queue reserves the ceiling before the
job starts (as it does for `linux.cspawn`). A zero ceiling leaves crosvm's
defaults (256 MiB, 1 vCPU).

## Security

crosvm's device sandbox is on. Device emulation runs in child processes jailed
with minijail: they see an empty pivot root, a private mount namespace, and
crosvm's seccomp policy, so a guest that subverts a device process does not
reach the host filesystem. The pivot root is the job's `pivot` directory,
created per job because crosvm's default (`/var/empty`) is absent on many
hosts; crosvm refuses to start if it is missing. The jail needs unprivileged
user namespaces on the host.

The VMM process itself runs directly on the host: want does not sandbox it
further, so the guest's isolation from the host is crosvm's. Running the VMM
inside a want container is future work.

The guest only ever sees what the task stages into the job's scratch dir: the
kernel, initrd, and block images as files, and each share as a directory (a
snapshot copy with its write bits cleared, or an empty output directory). It
has no path to the rest of the host filesystem, and what it writes outside an
output device is discarded when the job ends.

## Tests

`src/exec/vm/root_test.zig` covers the contract against a real crosvm (the
guest-booting tests take a kernel, and one an initrd, from the environment and
skip without them). `stdlib/vm/smoke.want` covers the whole path end to end
with a pinned kernel and initramfs: it boots a guest that reads a snapshot
share, writes an artifact into an output share, and stops, then materializes
the captured artifact. See DEV.md for how to run both.

## Cache caveat

A task's identity does not include the crosvm build.  Two hosts with
different crosvm versions can serve each other's cached results. The standard
library can build a pinned crosvm (`stdlib/vm/crosvm`, materialized by
`build/crosvm.want`), but the task key still names only the op and its inputs;
folding the crosvm revision into the Task is future work.

## Future work

- Seeded outputs: start an output device from a Segment (copy it in, let the
  guest modify it) instead of empty, and allow more than one output per task.
- Content-addressed staging: cache staged kernel/initrd/images and
  materialized snapshots under the executor state dir (the linux executor's
  snapshot cache is the model), so repeated runs do not rewrite multi-GB trees.
- Sparse-aware capture: skip holes when importing an output disk, instead of
  reading the whole image.
- A `vm.arm64` op and task on aarch64 hosts.
- More task fields: disk `root`/`bootindex`, memory size separate from the job
  ceiling, and `crosvm_control` for graceful stop, ballooning, and guest
  events.
