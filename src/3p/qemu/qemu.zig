//! qemu.zig builds the command line for a QEMU system emulator invocation. It
//! owns everything specific to QEMU's CLI: resolving the arch's binary,
//! checking KVM, the shared-memory backend that vhost-user devices need, the
//! block and virtio-fs argument shapes, and virtio-serial character devices.
//! The vm executor owns staging, the task/result contract, the vhost-user
//! backends, and process management.
const std = @import("std");
const builtin = @import("builtin");

/// qmp classifies why a VM stopped from QEMU's monitor: a guest shutdown is
/// the success signal, a reset or panic is a failure.
pub const qmp = @import("qmp.zig");

/// ENV_QEMU names the directory holding the QEMU system emulators the vm
/// executor runs, overriding the PATH lookup. The arch's `qemu-system-*` is
/// resolved under it. `want config` reports the value.
pub const ENV_QEMU = "WANT_QEMU";

/// Arch is the guest architecture a VM op boots. Each has its own QEMU system
/// emulator, machine type, CPU model, and kernel console device.
pub const Arch = enum {
    amd64,
    arm64,
    riscv64,

    /// binary is the QEMU system emulator for this guest.
    pub fn binary(self: Arch) []const u8 {
        return switch (self) {
            .amd64 => "qemu-system-x86_64",
            .arm64 => "qemu-system-aarch64",
            .riscv64 => "qemu-system-riscv64",
        };
    }

    /// machine is the QEMU machine type: q35 is the standard PCIe x86 machine,
    /// virt is the standard machine for arm64 and riscv64.
    fn machine(self: Arch) []const u8 {
        return switch (self) {
            .amd64 => "q35",
            .arm64, .riscv64 => "virt",
        };
    }

    /// console is the kernel console device the machine's serial port has.
    fn console(self: Arch) []const u8 {
        return switch (self) {
            .amd64, .riscv64 => "ttyS0",
            .arm64 => "ttyAMA0",
        };
    }

    /// accelerated reports whether QEMU can use KVM for this guest, which is
    /// only when the host is the same architecture. Every other guest runs
    /// under TCG emulation.
    fn accelerated(self: Arch) bool {
        return hostArch() == self;
    }

    /// fsIsMmio reports whether a virtio-fs share attaches to the virtio-mmio
    /// bus rather than PCI. The `virt` machine (arm64, riscv64) exposes
    /// virtio-mmio slots; q35 does not, so amd64 keeps PCI. Getting mmio on
    /// amd64 means `microvm`, whose boot/console are a separate change.
    fn fsIsMmio(self: Arch) bool {
        return switch (self) {
            .amd64 => false,
            .arm64, .riscv64 => true,
        };
    }
};

/// tcg_cpu is the CPU model emulated for a guest that does not match the host.
/// `max` is the fullest model QEMU offers for every architecture here.
const tcg_cpu = "max";

/// hostArch maps the host CPU to the guest architecture KVM can accelerate, or
/// null on a host with no vm op.
fn hostArch() ?Arch {
    return switch (builtin.cpu.arch) {
        .x86_64 => .amd64,
        .aarch64 => .arm64,
        .riscv64 => .riscv64,
        else => null,
    };
}

/// Format is the on-disk format of a staged block device. The staged file has
/// no extension, so the format cannot be probed: QEMU is told explicitly.
pub const Format = enum { raw, qcow2 };

/// Block is one staged block device to attach.
pub const Block = struct {
    /// name is the staged file's name under the job directory.
    name: []const u8,
    read_only: bool,
    format: Format = .raw,
};

/// Share is one virtio-fs share to expose. Unlike a block device, a share is
/// already an absolute host directory: the executor shares both job-scratch
/// directories and persistent cache volumes, which live outside the job dir.
pub const Share = struct {
    /// path is the absolute host directory to share.
    path: []const u8,
    /// socket is the absolute path of the vhost-user-fs backend socket serving
    /// this share. The backend must be listening there before QEMU starts.
    socket: []const u8,
    /// tag is the virtio-fs tag the guest mounts, by convention fs0, fs1, ...
    /// in task order (the root share is tagged `root`).
    tag: []const u8,
    /// num_request_queues is how many request queues the guest may use. It
    /// must match the backend's `virtio_fs_config.num_request_queues`; the
    /// executor sets both from `vhost_fs.request_queue_count`.
    num_request_queues: u16 = 1,
};

/// CharDevice is one guest-visible character device attached over virtio-serial.
/// The name is passed through to the guest verbatim; QEMU has no notion of what
/// the guest uses the port for.
pub const CharDevice = struct {
    name: []const u8,
    backend: Backend,

    pub const Backend = union(enum) {
        null_device: void,
        file: []const u8,
        fd: i32,
    };
};

/// RunSpec describes one QEMU invocation. Paths are built from `job_dir`,
/// which must be absolute: the child inherits want's working directory, not
/// the job dir, so relative names would resolve elsewhere.
pub const RunSpec = struct {
    /// arch is the guest architecture to boot: it selects the QEMU binary,
    /// machine, CPU model, and console device.
    arch: Arch = .amd64,
    /// explicit_path overrides the binary; null resolves the arch's
    /// `qemu-system-*` under the ENV_QEMU directory, then on PATH. An explicit
    /// binary also skips the /dev/kvm pre-check: the caller chose it, so it
    /// owns the host's suitability.
    explicit_path: ?[]const u8 = null,
    job_dir: []const u8,
    /// kernel is the staged kernel file's name under job_dir.
    kernel: []const u8,
    /// initrd is the staged initrd file's name under job_dir, if any.
    initrd: ?[]const u8 = null,
    blocks: []const Block = &.{},
    /// shares are absolute host directories to expose as virtio-fs devices,
    /// each with the vhost-user-fs socket QEMU connects to and the tag the guest
    /// mounts.
    shares: []const Share = &.{},
    /// nets are the absolute paths of vhost-user-net backend sockets: QEMU
    /// connects each as a virtio-net device frontend (`-netdev vhost-user`).
    /// The backend, not QEMU, drives the queues.
    nets: []const []const u8 = &.{},
    /// chardevs are guest-visible character devices, each attached as a named
    /// virtio-serial port. Every device has its own chardev backend (discard,
    /// file, or inherited fd).
    chardevs: []const CharDevice = &.{},
    /// console_path is the job log file the guest kernel's serial console
    /// writes to, if any.
    console_path: ?[]const u8 = null,
    /// qmp_socket enables QEMU's QMP monitor on this unix socket and adds
    /// `-no-shutdown`, so the executor can tell a guest shutdown (success)
    /// from a reset or panic (failure) instead of relying on the process exit
    /// code, which cannot distinguish them.
    qmp_socket: ?[]const u8 = null,
    kargs: []const []const u8 = &.{},
    /// memory_bytes is the guest RAM ceiling; zero uses a 256 MiB default.
    /// Any nonzero value is rounded up to a whole MiB, because QEMU's `-m`
    /// takes a size with a unit.
    memory_bytes: u64 = 0,
    /// cpus is the vCPU count; zero leaves QEMU's default.
    cpus: u64 = 0,
};

/// Command is the resolved argv for a QEMU run. argv[0] is the binary.
pub const Command = struct {
    argv: []const []const u8,
};

/// DEFAULT_MEMORY_BYTES is the guest RAM used when the task sets no ceiling.
/// QEMU's own default is 128 MiB; crosvm's was 256 MiB, and the executor has
/// always documented 256 MiB, so the vCPU/RAM defaults stay put across the
/// switch.
const DEFAULT_MEMORY_BYTES: u64 = 256 << 20;

/// command resolves QEMU, checks the host, and builds the argv for one run.
pub fn command(alloc: std.mem.Allocator, io: std.Io, spec: RunSpec) !Command {
    const arch = spec.arch;
    const binary = try resolveQemu(alloc, io, try binaryPath(alloc, arch, spec.explicit_path));
    // A native guest runs through KVM. Without it QEMU fails on its own (an
    // application failure, never cached), but the check turns the most common
    // host problem into a clear error before forking. An explicit binary skips
    // it: the caller owns the host's suitability. An emulated guest (TCG)
    // needs no KVM.
    if (spec.explicit_path == null and arch.accelerated()) try checkKvm(io);

    const mem_bytes: u64 = if (spec.memory_bytes == 0) DEFAULT_MEMORY_BYTES else spec.memory_bytes;
    const mem_mib = std.math.divCeil(u64, mem_bytes, 1 << 20) catch unreachable;
    // vhost-user devices share guest RAM with their backend process, so the
    // RAM must be a shared, mmap-able object. A plain anonymous mapping is
    // not: QEMU would fail to start the backend's vrings. With no vhost-user
    // device, plain `-m` is enough.
    const needs_shared = spec.shares.len > 0 or spec.nets.len > 0;

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, binary);
    try argv.append(alloc, "-accel");
    try argv.append(alloc, if (arch.accelerated()) "kvm" else "tcg");
    try argv.append(alloc, "-cpu");
    try argv.append(alloc, if (arch.accelerated()) "host" else tcg_cpu);
    try argv.append(alloc, "-machine");
    try argv.append(alloc, arch.machine());
    try argv.append(alloc, "-m");
    try argv.append(alloc, try std.fmt.allocPrint(alloc, "{d}M", .{mem_mib}));
    if (needs_shared) {
        try argv.append(alloc, "-object");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "memory-backend-memfd,id=mem,size={d},share=on", .{mem_mib << 20}));
        try argv.append(alloc, "-numa");
        try argv.append(alloc, "node,memdev=mem");
    }
    if (spec.cpus > 0) {
        try argv.append(alloc, "-smp");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "{d}", .{spec.cpus}));
    }
    try argv.append(alloc, "-display");
    try argv.append(alloc, "none");
    try argv.append(alloc, "-monitor");
    try argv.append(alloc, "none");
    // No implicit NIC: the guest gets a network device only when the task asks
    // for one.
    try argv.append(alloc, "-nic");
    try argv.append(alloc, "none");
    // pvpanic lets a guest kernel panic terminate the VM instead of leaving it
    // running until the job's timeout; the exit-failure action makes that a
    // failure (never cached), not a clean stop. A guest that panics without
    // the pvpanic driver still hangs, exactly as with crosvm.
    try argv.append(alloc, "-device");
    try argv.append(alloc, "pvpanic-pci");
    try argv.append(alloc, "-action");
    try argv.append(alloc, "panic=exit-failure");
    // The QMP monitor lets the executor classify a stop: a guest shutdown is a
    // success, a reset or panic is a failure. `-no-shutdown` keeps QEMU alive
    // after a guest shutdown or reset so its event can be read; the executor
    // stops QEMU once it has. Without `-no-shutdown`, only the exit code is
    // available, and a reset and a clean poweroff both look like status 0.
    if (spec.qmp_socket) |path| {
        try argv.append(alloc, "-qmp");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "unix:{s},server=on,wait=off", .{try escapeOpt(alloc, path)}));
        try argv.append(alloc, "-no-shutdown");
    } else {
        try argv.append(alloc, "-no-reboot");
    }

    // The kernel serial console: the guest's boot and panic output. QEMU
    // writes it straight to the job's console log.
    if (spec.console_path) |path| {
        try argv.append(alloc, "-chardev");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "file,id=console,path={s}", .{try escapeOpt(alloc, path)}));
        try argv.append(alloc, "-serial");
        try argv.append(alloc, "chardev:console");
    }
    // Character devices: one virtio-serial controller with one named port per
    // device. The guest discovers the ports by name and decides what they mean.
    if (spec.chardevs.len > 0) {
        try argv.append(alloc, "-device");
        try argv.append(alloc, if (arch.fsIsMmio()) "virtio-serial-device" else "virtio-serial-pci");
        for (spec.chardevs, 0..) |dev, i| {
            const id = try std.fmt.allocPrint(alloc, "ch{d}", .{i});
            switch (dev.backend) {
                .null_device => {
                    try argv.append(alloc, "-chardev");
                    try argv.append(alloc, try std.fmt.allocPrint(alloc, "null,id={s}", .{id}));
                },
                .file => |path| {
                    try argv.append(alloc, "-chardev");
                    try argv.append(alloc, try std.fmt.allocPrint(alloc, "file,id={s},path={s}", .{ id, try escapeOpt(alloc, path) }));
                },
                .fd => |fd| {
                    try argv.append(alloc, "-chardev");
                    try argv.append(alloc, try std.fmt.allocPrint(alloc, "socket,id={s},fd={d}", .{ id, fd }));
                },
            }
            try argv.append(alloc, "-device");
            try argv.append(alloc, try std.fmt.allocPrint(alloc, "virtserialport,chardev={s},name={s}", .{ id, try escapeOpt(alloc, dev.name) }));
        }
    }

    try argv.append(alloc, "-kernel");
    try argv.append(alloc, try jobPath(alloc, spec.job_dir, spec.kernel));
    if (spec.initrd) |name| {
        try argv.append(alloc, "-initrd");
        try argv.append(alloc, try jobPath(alloc, spec.job_dir, name));
    }
    // The kernel command line: the serial console goes to ttyS0 (the `-serial
    // chardev:console` device), quiet by default (every printk is a synchronous
    // write to the emulated serial console), with the task's own args after so
    // it can raise the level or pick a different console. `panic=1` makes a
    // guest kernel panic reboot after a second, which QEMU reports as a RESET
    // and the executor classifies as a failure: a panic that would otherwise
    // spin forever (the kernel's default) becomes a stop the host can observe.
    {
        var append: std.ArrayList(u8) = .empty;
        try append.appendSlice(alloc, "console=");
        try append.appendSlice(alloc, arch.console());
        try append.appendSlice(alloc, " quiet loglevel=3 panic=1");
        for (spec.kargs) |karg| {
            try validateKarg(karg);
            try append.append(alloc, ' ');
            try append.appendSlice(alloc, karg);
        }
        try argv.append(alloc, "-append");
        try argv.append(alloc, append.items);
    }
    for (spec.blocks) |dev| {
        const path = try jobPath(alloc, spec.job_dir, dev.name);
        const format = switch (dev.format) {
            .raw => "raw",
            .qcow2 => "qcow2",
        };
        try argv.append(alloc, "-drive");
        const escaped_path = try escapeOpt(alloc, path);
        try argv.append(alloc, if (dev.read_only)
            try std.fmt.allocPrint(alloc, "file={s},format={s},if=virtio,readonly=on", .{ escaped_path, format })
        else
            try std.fmt.allocPrint(alloc, "file={s},format={s},if=virtio", .{ escaped_path, format }));
    }
    // Each share is a vhost-user-fs device whose backend is the executor's
    // in-process server listening on `socket`.
    for (spec.shares, 0..) |share, i| {
        try argv.append(alloc, "-chardev");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "socket,id=fs{d},path={s}", .{ i, try escapeOpt(alloc, share.socket) }));
        try argv.append(alloc, "-device");
        const dev = if (arch.fsIsMmio()) "vhost-user-fs-device" else "vhost-user-fs-pci";
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "{s},chardev=fs{d},tag={s},num-request-queues={d}", .{ dev, i, try escapeOpt(alloc, share.tag), share.num_request_queues }));
    }
    // Each network interface is a virtio-net device whose queues QEMU exports
    // to a vhost-user backend over the given socket. No TAP and no host
    // network privileges are involved: the backend moves the frames.
    for (spec.nets, 0..) |sock, i| {
        try argv.append(alloc, "-chardev");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "socket,id=net{d},path={s}", .{ i, try escapeOpt(alloc, sock) }));
        try argv.append(alloc, "-netdev");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "vhost-user,chardev=net{d},id=net{d}", .{ i, i }));
        try argv.append(alloc, "-device");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "virtio-net-pci,netdev=net{d}", .{i}));
    }

    return .{ .argv = argv.items };
}

/// resolveBinary resolves the QEMU binary to run for `arch`, honoring
/// WANT_QEMU and an explicit override. It is the part of `command` a caller
/// that builds its own argv (the usermode sandbox) needs.
pub fn resolveBinary(alloc: std.mem.Allocator, io: std.Io, arch: Arch, explicit_path: ?[]const u8) ![]const u8 {
    return resolveQemu(alloc, io, try binaryPath(alloc, arch, explicit_path));
}

/// binaryPath names the QEMU binary to run: the explicit override first, then
/// the arch's `qemu-system-*` under the WANT_QEMU directory, then the arch's
/// default, which resolveQemu looks up on PATH.
fn binaryPath(alloc: std.mem.Allocator, arch: Arch, explicit: ?[]const u8) ![]const u8 {
    if (explicit) |p| return p;
    if (std.c.getenv(ENV_QEMU)) |dir| {
        return std.fs.path.join(alloc, &.{ std.mem.span(dir), arch.binary() });
    }
    return arch.binary();
}

/// checkKvm reports an explicit error when /dev/kvm cannot be opened. QEMU
/// fails with a nonzero status either way (an application failure, never
/// cached), but the check turns the most common host problem into a clear
/// error before anything is staged.
fn checkKvm(io: std.Io) !void {
    const f = std.Io.Dir.openFileAbsolute(io, "/dev/kvm", .{ .mode = .read_write }) catch {
        return error.KvmUnavailable;
    };
    defer f.close(io);
    // Opening the device is not enough: a host without nested virtualization
    // exposes it but rejects KVM_CREATE_VM, so QEMU would start and then fail.
    // KVM_CREATE_VM is the check that actually proves a VM can be made.
    const vm_fd = std.os.linux.ioctl(f.handle, kvm_create_vm, 0);
    if (std.os.linux.errno(vm_fd) != .SUCCESS) return error.KvmUnavailable;
    _ = std.os.linux.close(@intCast(vm_fd));
}

/// kvm_create_vm is the KVM_CREATE_VM ioctl number (_IO(KVMIO, 0x01)).
const kvm_create_vm: u32 = 0xAE01;

/// resolveQemu resolves the QEMU binary to run: a path with a directory
/// component (an explicit override, or an arch binary under the WANT_QEMU
/// directory) is used as-is, and a bare name is searched on PATH. A binary
/// that cannot be executed is reported as QemuNotFound here, without forking
/// a child: the spawner forks first and reports the exec failure afterwards,
/// and a child that fails before exec is left unreaped (a zombie until want
/// exits). A file that exists but lacks execute permission is reported as
/// AccessDenied, matching what an exec of it would return.
fn resolveQemu(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, path, '/') != null) {
        std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch |err| switch (err) {
            error.FileNotFound => return error.QemuNotFound,
            else => return err,
        };
        return path;
    }

    // No PATH to search: leave the name to the spawner, which has its own
    // default. (The PATH environment is set on every host that runs want.)
    const path_env = std.c.getenv("PATH") orelse return path;

    var saw_denied = false;
    var it = std.mem.tokenizeScalar(u8, std.mem.span(path_env), ':');
    while (it.next()) |dir| {
        const candidate = try std.fs.path.join(alloc, &.{ dir, path });
        std.Io.Dir.cwd().access(io, candidate, .{ .execute = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.AccessDenied => {
                saw_denied = true;
                continue;
            },
            else => return err,
        };
        return candidate;
    }
    if (saw_denied) return error.AccessDenied;
    return error.QemuNotFound;
}

/// escapeOpt escapes a QEMU option value for the comma-separated QemuOpts
/// syntax. Values containing a comma must double it (,,) so the comma is not
/// parsed as an option separator.
fn escapeOpt(alloc: std.mem.Allocator, value: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, value, ',') == null) return value;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, value.len + std.mem.count(u8, value, ","));
    for (value) |c| {
        try out.append(alloc, c);
        if (c == ',') try out.append(alloc, ',');
    }
    return out.toOwnedSlice(alloc);
}

/// validateKarg rejects kernel command-line entries that contain whitespace
/// or control characters. A karg is joined with spaces into QEMU's -append
/// value, so an embedded separator would split one argument into several.
fn validateKarg(karg: []const u8) !void {
    for (karg) |c| {
        if (c <= ' ' or c == 0x7f) return error.InvalidKernelArg;
    }
}

/// jobPath joins an absolute job directory with a staged entry name.
fn jobPath(alloc: std.mem.Allocator, job_dir: []const u8, name: []const u8) ![]const u8 {
    return std.fs.path.join(alloc, &.{ job_dir, name });
}
