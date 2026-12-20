//! mtasks.zig is the machine-mode task API: the shape a full-machine
//! `vm.<arch>` task carries (its devices), the results a run produces, and
//! the op names and environment the executor routes. The task itself is
//! `MachineTask`; the executor that consumes it lives in `Executor.zig`.
const sys = @import("sys");
const wantfs = @import("wantfs");
const qemu = @import("qemu");

/// OP_AMD64 is the vm.amd64 op name. The name carries the guest architecture:
/// an amd64 guest uses KVM on an amd64 host and TCG emulation elsewhere.
pub const OP_AMD64 = "vm.amd64";
/// OP_ARM64 is the vm.arm64 op name: an arm64 guest, accelerated on an arm64
/// host and TCG-emulated elsewhere.
pub const OP_ARM64 = "vm.arm64";
/// OP_RISCV64 is the vm.riscv64 op name: a riscv64 guest, accelerated on a
/// riscv64 host and TCG-emulated elsewhere.
pub const OP_RISCV64 = "vm.riscv64";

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

    /// devices is the machine's hardware
    devices: []const DeviceMount,

    qemu_stdout: LogSink,
    qemu_stderr: LogSink,
    outputs: []const Output,

    pub const Output = struct {
        index: u32, // index into devices.
    };

    /// LogSink is a sink for qemu's own logs
    pub const LogSink = union(enum) {
        discard: void,
        port: sys.System.MycPort,
        log: []const u8, // write to the named job log
    };
};

/// DeviceMount is one device in a machine's device list.
pub const DeviceMount = struct {
    backend: Device,
};

const FS = @import("root.zig").FS;

/// CharDevice is one guest-visible character device (a virtio-serial port).
/// The VM layer does not assign any process meaning to the name; the guest
/// decides what a port named `foo` is for.
pub const CharDevice = struct {
    /// name is the guest-visible port name.
    name: []const u8,
    backend: Backend,

    pub const Backend = union(enum) {
        /// discard: the port exists, and anything written to it is dropped.
        discard: void,
        /// log: guest writes are appended to the named job log.
        log: []const u8,
        /// port: the port is connected to a host byte-stream capability. A
        /// bytes_in port feeds the guest; a bytes_out port consumes guest
        /// writes.
        port: sys.System.MycPort,
    };
};

/// Device is one kind of device attached to a machine.
pub const Device = union(enum) {
    virtiofs: VirtioFS,
    net: Network,
    block: Block,
    shm: ShmRegion,
    chardev: CharDevice,

    pub const VirtioFS = struct {
        // the virtio name
        name: []const u8,
        fs: Backend,

        pub const Backend = FS;
    };

    /// Network brings up one guest interface backed by a vhost-user-net
    /// device. The guest names and configures the interface itself; `name` is
    /// carried for diagnostics.
    pub const Network = struct {
        name: []const u8,
        backend: Backend,
        pub const Backend = union(enum) {
            loopback,
            private,
            internet: sys.System.MycPort,
            log: sys.System.MycPort,
        };
    };

    pub const Block = struct {
        name: []const u8,
        backend: Backend,

        pub const Backend = union(enum) {
            // must be a file rooted fs, read-only
            snapshot_raw: wantfs.Segment,
            // must be a file rooted fs, read-only
            snapshot_qcow2: wantfs.Segment,
            // empty disk with this many bytes
            scratch: u64,
            cow: CoW,
        };
        /// CoW is a copy-on-write block device.
        pub const CoW = struct {
            read: wantfs.Segment, // same as snapshot_qcow2
            write: u64, // same as scratch
        };
    };
};

/// VmResult is the result of a successful vm run: the VMM's exit status and
/// the task's output. The status is always 0 here; any other status is an
/// application failure whose value is the status itself, and the build system
/// never caches a failure. The field is kept because the status is free and
/// keeps the result self-describing.
pub const VmResult = struct {
    exit_code: u8,
    outputs: []const Output,

    /// Output is what a run produced: nothing, a disk image the guest wrote (a
    /// flat single-file Segment), or a directory the guest wrote (a tree
    /// Segment). The variant names the device the bytes came from, so a consumer
    /// knows whether to treat the Segment as a file or a tree.
    pub const Output = union(enum) {
        block: wantfs.Segment,
        virtiofs: wantfs.Segment,
    };
};

/// ShmRegion is a shared-memory region device (reserved for a VMM that maps
/// host pages into the guest; not yet attached by the QEMU backend).
pub const ShmRegion = struct {
    size: u64,
};
