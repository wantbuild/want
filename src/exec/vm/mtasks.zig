//! mtasks.zig is the machine-mode task API: the shape a full-machine
//! `vm.<arch>` task carries (its devices and stdio), the results a run
//! produces, and the op names and environment the executor routes. The task
//! itself is `MachineTask`; the executor that consumes it lives in
//! `Executor.zig`.
const sys = @import("sys");
const wantfs = @import("wantfs");
const qemu = @import("qemu");
const utasks = @import("utasks.zig");

/// NetBackend is what a guest network interface is connected to, mirroring
/// linux.cspawn's NetBackend. `loopback` and `private` need no capability;
/// `internet` requires an internet port and forwards to the host network;
/// `log` requires a stdio port and only observes.
pub const NetBackend = union(enum) {
    loopback,
    private,
    internet: sys.System.MycPort,
    log: sys.System.MycPort,
};

/// NetworkConfig brings up one guest interface backed by a vhost-user-net
/// device. The guest names and configures the interface itself; `name` is
/// carried for diagnostics.
pub const NetworkConfig = struct {
    name: []const u8,
    backend: NetBackend,
};

/// FSSource is the backing for one filesystem mount. It is always overlaid
/// with a local upper: `snapshot` is read-only, `output` captures its upper,
/// `drive` keeps a fresh scratch upper, `cache` keeps a persistent upper, and
/// `port` serves a host directory directly.
pub const FSSource = union(enum) {
    /// snapshot is a read-only stored tree, served without an upper.
    snapshot: wantfs.Segment,
    /// output overrides `lower` with a fresh writable upper captured as the
    /// run's output. `size` is the intended capacity in bytes, advisory.
    output: struct { lower: ?wantfs.Segment = null, size: u64 = 0 },
    /// drive is a fresh, host-disk-backed scratch upper removed with the job.
    drive: struct { lower: ?wantfs.Segment = null, size: u64 = 0 },
    /// cache is a persistent upper under the executor state dir, shared by
    /// name across runs; a task with a cache is not hermetic.
    cache: struct { lower: ?wantfs.Segment = null, name: []const u8 },
    /// port serves the host directory `path` (read-only or writable) with
    /// permission mapping, as one entry in the mount table.
    port: sys.System.MycPort,
};

/// FSMount pins a guest-absolute path to a filesystem source.
pub const FSMount = struct {
    dst: []const u8,
    src: FSSource,
};

/// FSBackend is the machine's filesystem: one virtio-fs device serving a mount
/// table. Every request is routed to the mount whose prefix matches, and each
/// mount is a snapshot-backed overlay with a local upper. The entry at "/" is
/// the root.
pub const FSBackend = struct {
    mounts: []const FSMount,
};

/// ShmRegion is a shared-memory region device (reserved for a VMM that maps
/// host pages into the guest; not yet attached by the QEMU backend).
pub const ShmRegion = struct {
    size: u64,
};

/// DeviceBackend is one kind of device attached to a machine.
pub const DeviceBackend = union(enum) {
    fs: FSBackend,
    net: NetworkConfig,
    block: BlockDev,
    shm: ShmRegion,
};

/// DeviceMount is one device in a machine's device list.
pub const DeviceMount = struct {
    backend: DeviceBackend,
};

/// StdioIn is where the guest process's stdin comes from: closed, an empty
/// stream, or a host capability port.
pub const StdioIn = union(enum) {
    closed,
    empty,
    port: sys.System.MycPort,
};

/// StdioOut is where a guest process stream goes: nowhere, the job log, or a
/// host capability port.
pub const StdioOut = union(enum) {
    none,
    log,
    port: sys.System.MycPort,
};

/// Stdio wires the guest process's standard streams. A port is forwarded over
/// the executor's virtio-serial device (the guest init must open the named
/// ports).
pub const Stdio = struct {
    stdin: StdioIn = .closed,
    stdout: StdioOut = .log,
    stderr: StdioOut = .log,
};

/// MachineTask is a task that runs on a full machine. This Task is suitable
/// for running operating systems that expect to run in the most privileged
/// mode. It is the input to every vm.<arch> operator: the kernel and optional
/// initrd to boot, extra kernel command line arguments, the block devices to
/// attach, and the virtio-fs shares to expose. The guest architecture is the
/// op name, not the task: the same shape boots amd64, arm64, and riscv64
/// guests. Every input is a wantfs.Segment, so a task is exactly the bytes the
/// VM boots with, and the result depends on nothing else. A read-write input
/// is staged as a fresh copy per run, so guest writes never persist.
pub const MachineTask = struct {
    /// kernel is the kernel image to boot for the op's guest architecture (a
    /// bzImage on amd64, an Image on arm64 and riscv64), a flat single-file
    /// Segment.
    kernel: wantfs.Segment,
    /// kargs are extra kernel command line arguments, passed to the VMM in
    /// order.
    kargs: []const []const u8,
    /// initrd is the initial ramdisk image, if any.
    initrd: ?wantfs.Segment,
    /// devices is the machine's hardware: exactly one fs device (the mount
    /// table), any network interfaces, any block devices, and shared memory.
    devices: []const DeviceMount,
    /// stdio wires the guest process's standard streams to host ports.
    stdio: Stdio = .{},
};

/// BlockDev is a spec for a Block device.
pub const BlockDev = struct {
    read_only: bool,
    source: Source,

    pub const Source = union(enum) {
        raw: wantfs.Segment,
        qcow2: wantfs.Segment,
        /// output is a fresh, empty disk of `size` bytes: sparse on the
        /// host, so the guest sees `size` zero bytes and the host stores
        /// only what the guest writes. The device is read-write (whatever
        /// `read_only` says) and its contents are the run's output when the
        /// guest stops. At most one output is allowed per task, counting
        /// fetches from the filesystem too.
        output: u64,
    };
};

/// OP_AMD64 is the vm.amd64 op name. The name carries the guest architecture:
/// an amd64 guest uses KVM on an amd64 host and TCG emulation elsewhere.
pub const OP_AMD64 = "vm.amd64";

/// OP_ARM64 is the vm.arm64 op name: an arm64 guest, accelerated on an arm64
/// host and TCG-emulated elsewhere.
pub const OP_ARM64 = "vm.arm64";

/// OP_RISCV64 is the vm.riscv64 op name: a riscv64 guest, accelerated on a
/// riscv64 host and TCG-emulated elsewhere.
pub const OP_RISCV64 = "vm.riscv64";

/// OP_AMD64_U is the vm.amd64_u op name: run an amd64 usermode image as the dnu
/// root process under QEMU, with the task's service queues served from want.
pub const OP_AMD64_U = "vm.amd64_u";

/// OP_RISCV64_U is the vm.riscv64_u op name: the riscv64 twin of vm.amd64_u.
pub const OP_RISCV64_U = "vm.riscv64_u";

/// ENV_QEMU names the directory holding the QEMU system emulators the vm
/// executor runs, overriding the PATH lookup. `want config` reports the value.
pub const ENV_QEMU = qemu.ENV_QEMU;

/// Output is what a run produced: nothing, a disk image the guest wrote (a
/// flat single-file Segment), or a directory the guest wrote (a tree
/// Segment). The variant names the device the bytes came from, so a consumer
/// knows whether to treat the Segment as a file or a tree.
pub const Output = union(enum) {
    none,
    block: wantfs.Segment,
    virtiofs: wantfs.Segment,
};

/// VmResult is the result of a successful vm run: the VMM's exit status and
/// the task's output. The status is always 0 here; any other status is an
/// application failure whose value is the status itself, and the build system
/// never caches a failure. The field is kept because the status is free and
/// keeps the result self-describing.
pub const VmResult = struct {
    exit_code: u8,
    output: Output,
};

/// OP_LOAD_ELF is the vm.loadELF op name: it parses a static usermode ELF and
/// returns the `utasks.Mount` image a `vm.<arch>_u` task runs, so a caller can
/// describe a program without naming its segments itself.
pub const OP_LOAD_ELF = "vm.loadELF";

/// LoadElfTask is the input to vm.loadELF: a static usermode ELF.
pub const LoadElfTask = struct {
    elf: wantfs.Segment,
};

/// LoadElfResult is the parsed image: the entry point and the mounts that place
/// the ELF's loadable segments in a usermode task. The thread is the caller's:
/// it sets `thread.pc = result.entry` and its stack/arguments, then runs the
/// task with `mounts`.
pub const LoadElfResult = struct {
    entry: u64,
    mounts: []const utasks.Mount,
};
