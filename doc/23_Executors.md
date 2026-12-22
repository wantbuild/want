# Executors

WBS dispatches [Tasks](./22_Tasks_Jobs.md) to Executors.
An Executor knows how to do particular types of Tasks, and can provide any additional context.

Executors are the small set of built-in operations that can touch the outside world or run programs.
They are the only place where a computation can do something non-deterministic (like use the network), and each is designed so that its successful outputs are fully determined by its inputs.

The persistent task cache and single-flight coordination live in
`src/sys/exec.zig`: its `Executor` wraps the concrete executor behind a
`Backend` interface and owns the cache. The executors under `src/exec` are
backend implementations and never touch LMDB or the task cache.

## Want Executor
Tasks directly related to planning, building, or manipulating files are executed by the Want Executor.

Here are a few examples:
- `want.pick` extracts a subpath from a WantFS instance and returns a new instance containing just the subpath shifted to the root.
- `want.place` is the inverse of pick: it mounts a segment under a path, prefixing every entry's path.
- `want.assemblefs` assembles named single-file segments into one tree.
- `want.build` builds a want module provided as a WantFS instance.
- `want.plan` is the planning portion of the build, separated so that it can be cached separately.

## I/O Executor
This executor performs all input and output tasks.
If something is incoming or outgoing to/from the build system, then it goes through this executor.

## VM Executor
This executor runs hardware virtual machines with QEMU. `vm.amd64`, `vm.arm64`,
and `vm.riscv64` boot the named guest architecture from a kernel, an optional
initrd, and a device list. Think of this as "Linux as a Service", with the
guest kernel coming from the task instead of the host.

A `MachineTask` names its hardware as `devices`, a list of `DeviceMount`s.
`DeviceBackend` is the tagged union of device kinds:

- `fs` is the machine's filesystem: one virtio-fs device serving a mount
  table (`FSBackend.mounts`). Each entry pins a guest path to an `FSSource`:
  a read-only `snapshot`, an `output` (a fresh local upper captured when the
  guest stops), a `drive` (fresh host-disk scratch), a `cache` (a persistent
  upper under the executor state dir), or a `port` (a host directory behind a
  capability port). Every source is a snapshot-backed overlay implemented in
  the executor's own vhost-user-fs backend; only a writable upper is captured,
  and a read-only host directory is served read-only. A task may declare at
  most one output, counting filesystem sources and block devices together.
- `net` is one virtio-net interface, connected to a vhost-user-net backend the
  executor runs. The backend moves the frames to the userspace IPv4 stack
  (`usnet`), so a guest reaches the host network with no TAP and no host
  networking privileges. The `internet` and `log` capability ports resolve the
  same way as elsewhere, and a task with a network interface is never cached.
- `block` attaches a raw or qcow2 disk, or a fresh sparse output disk.
- `shm` reserves a shared-memory region (not yet attached by the QEMU backend).

Every run attaches a virtio-serial device. The kernel serial console goes to
the job's `console` log and QEMU's own diagnostics to `vmm`. A task's `stdio`
field wires the guest process's standard streams: an output can go to the job
log (`log`, the guest writes to a virtio-serial port named `stdout`/`stderr`),
to nowhere, or to a host capability port. The executor forwards a port over an
inherited socket pair that QEMU attaches as the named port, and the guest init
wires those ports to fd 0/1/2. `stdlib/os/linux` uses named character devices to carry container process streams.

The QEMU binary is the architecture's `qemu-system-*` resolved under the
`WANT_QEMU` directory, then on PATH. A guest matching the host runs under KVM;
others run under TCG emulation.

The usermode ops (`vm.amd64_u`, `vm.riscv64_u`) use the same task shapes, but a
native amd64 usermode task with a single vCPU boots directly under KVM through
`src/3p/kvm` instead of spawning QEMU. It shares guest RAM and the device
service regions with the host process, forks a child that creates the KVM VM
and runs its vCPU (so the job's process-group cancellation still works), and
falls back to QEMU when KVM is unavailable, QEMU is forced with `qemu_path`,
or the task asks for more than one vCPU. Machine-mode ops and non-native
architectures always use QEMU.

## Linux Executor
The Linux executor is removed; Linux workloads run on the VM executor.
`stdlib/os/linux` builds a `MachineTask` with a single filesystem device and
boots it, so `linux.amd64` is a facade over `vm.amd64`. Each VM task device can also be a generic character device (`chardev`) backed by a job log, a discarded port, or a host byte-stream capability; the VM layer attaches it as a virtio-serial port and assigns no process meaning to the name.

## Wasm
There is no host WebAssembly executor. WebAssembly runs inside a dnu
usermode guest through the `vm.amd64_u` executor: `stdlib/lang/wasm` is a
Zig package carrying the vendored `zwasm` dependency and a minimal
`dnu/user` shim ELF, and `wasm.sp` exposes `wasm.WASI`, `wasm.Output`, and
`wasm.run` to build and boot that guest.

## MVM Executor
This executor performs computations defined in the Mycelium format.
Mycelium Procs can be applied to data with `mvm.apply`.
Mycelium Lazys can be evaluated with `mvm.eval`.

All of the want files are evaluated using this executor.

## Spore Executor
This executor calls into the Spore compiler.
It is used to compile want files, module configuration files, and Spore libraries into Mycelium programs, which can be executed by the MVM executor.
