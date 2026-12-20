//! kvm is a small Linux KVM userspace wrapper. It defines the ioctl numbers and
//! x86-64 register structures the kernel exposes, opens /dev/kvm, creates a VM
//! and vCPUs, and runs a vCPU. It intentionally has no dependency on QEMU or on
//! any other third-party KVM library: the kernel ABI is small enough to own
//! here, and keeping it in-tree lets the usermode executor boot a dnu guest
//! directly while leaving machine-mode guests on QEMU.
//!
//! The module is usable from any Linux x86-64 process. On other hosts the
//! public entry points return error.KvmUnsupported, so callers can fall back to
//! running the guest under QEMU.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const ioc = linux.IOCTL;

pub const kvmio: u8 = 0xae;

/// host_supported reports whether this build can use the direct KVM backend.
/// The implementation targets Linux x86-64 (amd64 guests) only.
pub const host_supported = builtin.os.tag == .linux and builtin.cpu.arch == .x86_64;

/// API version this header targets (KVM_API_VERSION).
pub const api_version: i32 = 12;

/// Error is the KVM wrapper's failure set. Ioctl failures are mapped to a
/// small, stable set so callers can decide whether to fall back to QEMU.
pub const Error = error{
    KvmUnsupported,
    KvmUnavailable,
    KvmApiVersion,
    KvmCreateVm,
    KvmSetTssAddr,
    KvmCreateIrqchip,
    KvmCreatePit,
    KvmSetMemory,
    KvmCreateVcpu,
    KvmGetMmapSize,
    KvmMmap,
    KvmGetSupportedCpuid,
    KvmSetCpuid,
    KvmGetRegs,
    KvmSetRegs,
    KvmGetSregs,
    KvmSetSregs,
    KvmRun,
    KvmFailure,
    Interrupted,
    KvmUnexpectedExit,
    KvmFailEntry,
    KvmInternalError,
};

/// UserspaceMemoryRegion is `struct kvm_userspace_memory_region`.
pub const UserspaceMemoryRegion = extern struct {
    slot: u32,
    flags: u32 = 0,
    guest_phys_addr: u64,
    memory_size: u64,
    userspace_addr: u64,
};

/// Regs is `struct kvm_regs` (x86-64).
pub const Regs = extern struct {
    rax: u64 = 0,
    rbx: u64 = 0,
    rcx: u64 = 0,
    rdx: u64 = 0,
    rsi: u64 = 0,
    rdi: u64 = 0,
    rsp: u64 = 0,
    rbp: u64 = 0,
    r8: u64 = 0,
    r9: u64 = 0,
    r10: u64 = 0,
    r11: u64 = 0,
    r12: u64 = 0,
    r13: u64 = 0,
    r14: u64 = 0,
    r15: u64 = 0,
    rip: u64 = 0,
    rflags: u64 = 2,
};

/// Segment is `struct kvm_segment`.
pub const Segment = extern struct {
    base: u64 = 0,
    limit: u32 = 0,
    selector: u16 = 0,
    type: u8 = 0,
    present: u8 = 0,
    dpl: u8 = 0,
    db: u8 = 0,
    s: u8 = 0,
    l: u8 = 0,
    g: u8 = 0,
    avl: u8 = 0,
    unusable: u8 = 0,
    padding: u8 = 0,
};

/// Dtable is `struct kvm_dtable`.
pub const Dtable = extern struct {
    base: u64 = 0,
    limit: u16 = 0,
    padding: [3]u16 = @splat(0),
};

/// Sregs is `struct kvm_sregs` (x86-64).
pub const Sregs = extern struct {
    cs: Segment = .{},
    ds: Segment = .{},
    es: Segment = .{},
    fs: Segment = .{},
    gs: Segment = .{},
    ss: Segment = .{},
    tr: Segment = .{},
    ldt: Segment = .{},
    gdt: Dtable = .{},
    idt: Dtable = .{},
    cr0: u64 = 0,
    cr2: u64 = 0,
    cr3: u64 = 0,
    cr4: u64 = 0,
    cr8: u64 = 0,
    efer: u64 = 0,
    apic_base: u64 = 0,
    interrupt_bitmap: [4]u64 = @splat(0),
};

/// CpuidEntry2 is `struct kvm_cpuid_entry2`.
pub const CpuidEntry2 = extern struct {
    function: u32 = 0,
    index: u32 = 0,
    flags: u32 = 0,
    eax: u32 = 0,
    ebx: u32 = 0,
    ecx: u32 = 0,
    edx: u32 = 0,
    padding: [3]u32 = @splat(0),
};

/// Cpuid2Header is the fixed prefix of `struct kvm_cpuid2`; the entries follow
/// it in memory. The ioctl request number encodes only the header's size.
pub const Cpuid2Header = extern struct {
    nent: u32 = 0,
    padding: u32 = 0,
};

/// PitConfig is `struct kvm_pit_config`.
pub const PitConfig = extern struct {
    flags: u32 = 0,
    pad: [15]u32 = @splat(0),
};

/// IoDirection is the direction byte of KVM_EXIT_IO.
pub const IoDirection = enum(u8) {
    in = 0,
    out = 1,
    _,
};

/// Io is the decoded KVM_EXIT_IO payload.
pub const Io = struct {
    direction: IoDirection,
    size: u8,
    port: u16,
    count: u32,
    data: []u8,
};

/// Mmio is the decoded KVM_EXIT_MMIO payload.
pub const Mmio = struct {
    phys_addr: u64,
    is_write: bool,
    data: []u8,
};

/// Exit is the reason a KVM_RUN returned.
pub const Exit = union(enum) {
    io: Io,
    mmio: Mmio,
    hlt: void,
    shutdown: void,
    system_event: u32,
    fail_entry: u64,
    internal_error: u32,
    intr: void,
    other: u32,
};

/// KvmRun mirrors the prefix of `struct kvm_run` up through the exit union on
/// x86-64. The vCPU mmap is at least one page, so callers only read the fields
/// they need from the live mapping.
pub const KvmRun = extern struct {
    request_interrupt_window: u8 = 0,
    immediate_exit: u8 = 0,
    padding1: [6]u8 = @splat(0),
    exit_reason: u32 = 0,
    ready_for_interrupt_injection: u8 = 0,
    if_flag: u8 = 0,
    flags: u16 = 0,
    cr8: u64 = 0,
    apic_base: u64 = 0,
    exit: extern union {
        hw: extern struct { hardware_exit_reason: u64 },
        fail_entry: extern struct { hardware_entry_failure_reason: u64, cpu: u32 },
        ex: extern struct { exception: u32, error_code: u32 },
        io: extern struct {
            direction: u8,
            size: u8,
            port: u16,
            count: u32,
            data_offset: u64,
        },
        mmio: extern struct {
            phys_addr: u64,
            data: [8]u8,
            len: u32,
            is_write: u8,
        },
        internal: extern struct {
            suberror: u32,
            ndata: u32,
            data: [16]u64,
        },
        system_event: extern struct {
            type: u32,
            ndata: u32,
            data: [16]u64,
        },
        padding: [256]u8,
    },
};

pub const get_api_version = ioc.IO(kvmio, 0x00);
pub const create_vm = ioc.IO(kvmio, 0x01);
pub const get_vcpu_mmap_size = ioc.IO(kvmio, 0x04);
pub const get_supported_cpuid = ioc.IOWR(kvmio, 0x05, Cpuid2Header);
pub const create_vcpu = ioc.IO(kvmio, 0x41);
pub const set_user_memory_region = ioc.IOW(kvmio, 0x46, UserspaceMemoryRegion);
pub const set_tss_addr = ioc.IO(kvmio, 0x47);
pub const create_irqchip = ioc.IO(kvmio, 0x60);
pub const create_pit2 = ioc.IOW(kvmio, 0x77, PitConfig);
pub const run_ioctl = ioc.IO(kvmio, 0x80);
pub const get_regs = ioc.IOR(kvmio, 0x81, Regs);
pub const set_regs = ioc.IOW(kvmio, 0x82, Regs);
pub const get_sregs = ioc.IOR(kvmio, 0x83, Sregs);
pub const set_sregs = ioc.IOW(kvmio, 0x84, Sregs);
pub const set_cpuid2 = ioc.IOW(kvmio, 0x90, Cpuid2Header);

pub const exit_io: u32 = 2;
pub const exit_hlt: u32 = 5;
pub const exit_mmio: u32 = 6;
pub const exit_shutdown: u32 = 8;
pub const exit_fail_entry: u32 = 9;
pub const exit_intr: u32 = 10;
pub const exit_internal_error: u32 = 17;
pub const exit_system_event: u32 = 24;

fn errnoError(e: linux.E, comptime what: Error) Error {
    return switch (e) {
        .SUCCESS => unreachable,
        .NODEV, .NOENT, .ACCES, .PERM => error.KvmUnavailable,
        else => what,
    };
}

fn ioctlRet(fd: linux.fd_t, request: u32, arg: usize, comptime what: Error) Error!usize {
    const rc = linux.ioctl(fd, request, arg);
    switch (linux.errno(rc)) {
        .SUCCESS => return rc,
        .INTR => return error.Interrupted,
        else => |e| return errnoError(e, what),
    }
}

/// Kvm owns the /dev/kvm handle.
pub const Kvm = struct {
    file: std.Io.File,

    /// open opens /dev/kvm and verifies its API version.
    pub fn open(io: std.Io) Error!Kvm {
        if (!host_supported) return error.KvmUnsupported;
        const file = std.Io.Dir.openFileAbsolute(io, "/dev/kvm", .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => return error.KvmUnavailable,
            error.AccessDenied => return error.KvmUnavailable,
            else => return error.KvmUnavailable,
        };
        var self = Kvm{ .file = file };
        _ = self.checkVersion() catch |err| {
            self.close();
            return err;
        };
        return self;
    }

    /// fromFd wraps an already open /dev/kvm fd and verifies its API version.
    /// It is how a forked child initializes KVM without touching std.Io.
    pub fn fromFd(fd: linux.fd_t) Error!Kvm {
        if (!host_supported) return error.KvmUnsupported;
        const self = Kvm{ .file = .{ .handle = fd, .flags = .{ .nonblocking = false } } };
        try self.checkVersion();
        return self;
    }

    fn checkVersion(self: Kvm) Error!void {
        const rc = linux.ioctl(self.file.handle, get_api_version, 0);
        if (linux.errno(rc) != .SUCCESS) return error.KvmApiVersion;
        if (@as(isize, @bitCast(rc)) != api_version) return error.KvmApiVersion;
    }

    pub fn close(self: *Kvm) void {
        _ = linux.close(self.file.handle);
    }

    /// createVm creates a VM fd. The caller owns the returned Vm and closes it
    /// with deinit.
    pub fn createVm(self: *Kvm) Error!Vm {
        const fd = try ioctlRet(self.file.handle, create_vm, 0, error.KvmCreateVm);
        return .{ .fd = @intCast(fd), .kvm_fd = self.file.handle };
    }
};

/// Vm is one KVM VM.
pub const Vm = struct {
    fd: linux.fd_t,
    kvm_fd: linux.fd_t,

    pub fn deinit(self: *Vm) void {
        _ = linux.close(self.fd);
    }

    /// setTssAddr sets the guest-physical TSS address the in-kernel irqchip
    /// uses. KVM requires it before KVM_CREATE_IRQCHIP on x86.
    pub fn setTssAddr(self: *Vm, addr: u64) Error!void {
        _ = try ioctlRet(self.fd, set_tss_addr, @intCast(addr), error.KvmSetTssAddr);
    }

    /// createIrqchip enables the in-kernel PIC, IOAPIC, and local APIC. This
    /// lets the dnu amd64 boot program its PIT/PIC and receive timer
    /// interrupts without userspace port emulation.
    pub fn createIrqchip(self: *Vm) Error!void {
        _ = try ioctlRet(self.fd, create_irqchip, 0, error.KvmCreateIrqchip);
    }

    /// createPit enables the in-kernel 8254 PIT.
    pub fn createPit(self: *Vm) Error!void {
        var cfg = PitConfig{};
        _ = try ioctlRet(self.fd, create_pit2, @intFromPtr(&cfg), error.KvmCreatePit);
    }

    /// addMemory registers a host memory slice as a guest physical region.
    pub fn addMemory(self: *Vm, slot: u32, guest_phys_addr: u64, host: []align(std.heap.page_size_min) u8) Error!void {
        var region = UserspaceMemoryRegion{
            .slot = slot,
            .flags = 0,
            .guest_phys_addr = guest_phys_addr,
            .memory_size = host.len,
            .userspace_addr = @intFromPtr(host.ptr),
        };
        _ = try ioctlRet(self.fd, set_user_memory_region, @intFromPtr(&region), error.KvmSetMemory);
    }

    /// createVcpu creates vCPU `id` and maps its run page. The new vCPU starts
    /// in real mode; callers configure registers before running it.
    pub fn createVcpu(self: *Vm, id: u32) Error!Vcpu {
        const fd = try ioctlRet(self.fd, create_vcpu, id, error.KvmCreateVcpu);
        const vcpu_fd: linux.fd_t = @intCast(fd);
        errdefer _ = linux.close(vcpu_fd);
        const size = try ioctlRet(self.kvm_fd, get_vcpu_mmap_size, 0, error.KvmGetMmapSize);
        const run = std.posix.mmap(
            null,
            size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            vcpu_fd,
            0,
        ) catch return error.KvmMmap;
        errdefer std.posix.munmap(run);
        var vcpu = Vcpu{ .fd = vcpu_fd, .run_mem = run };
        try vcpu.setSupportedCpuid(self.kvm_fd);
        return vcpu;
    }
};

/// Vcpu is one virtual CPU and its shared kvm_run mapping.
pub const Vcpu = struct {
    fd: linux.fd_t,
    run_mem: []align(std.heap.page_size_min) u8,

    pub fn deinit(self: *Vcpu) void {
        std.posix.munmap(self.run_mem);
        _ = linux.close(self.fd);
    }

    pub fn runPtr(self: *Vcpu) *KvmRun {
        return @ptrCast(@alignCast(self.run_mem.ptr));
    }

    /// setSupportedCpuid copies the host's KVM-supported CPUID leaves into the
    /// vCPU. KVM rejects or misbehaves on some CPUID queries without this.
    fn setSupportedCpuid(self: *Vcpu, kvm_fd: linux.fd_t) Error!void {
        const max_entries = 256;
        const Buf = extern struct {
            header: Cpuid2Header,
            entries: [max_entries]CpuidEntry2,
        };
        var buf: Buf = undefined;
        buf.header = .{ .nent = max_entries };
        _ = try ioctlRet(kvm_fd, get_supported_cpuid, @intFromPtr(&buf), error.KvmGetSupportedCpuid);
        const n = buf.header.nent;
        if (n > max_entries) return error.KvmGetSupportedCpuid;
        var set: Buf = undefined;
        set.header = .{ .nent = n };
        @memcpy(set.entries[0..n], buf.entries[0..n]);
        _ = try ioctlRet(self.fd, set_cpuid2, @intFromPtr(&set), error.KvmSetCpuid);
    }

    pub fn getRegs(self: *Vcpu) Error!Regs {
        var regs: Regs = undefined;
        _ = try ioctlRet(self.fd, get_regs, @intFromPtr(&regs), error.KvmGetRegs);
        return regs;
    }

    pub fn setRegs(self: *Vcpu, regs: *const Regs) Error!void {
        _ = try ioctlRet(self.fd, set_regs, @intFromPtr(regs), error.KvmSetRegs);
    }

    pub fn getSregs(self: *Vcpu) Error!Sregs {
        var sregs: Sregs = undefined;
        _ = try ioctlRet(self.fd, get_sregs, @intFromPtr(&sregs), error.KvmGetSregs);
        return sregs;
    }

    pub fn setSregs(self: *Vcpu, sregs: *const Sregs) Error!void {
        _ = try ioctlRet(self.fd, set_sregs, @intFromPtr(sregs), error.KvmSetSregs);
    }

    /// setupProtected32 puts the vCPU in flat 32-bit protected mode at `entry`
    /// with paging off, matching what QEMU's Multiboot/PVH loader hands to the
    /// dnu boot stub.
    pub fn setupProtected32(self: *Vcpu, entry: u64) Error!void {
        var sregs = try self.getSregs();
        const flat_code = Segment{
            .base = 0,
            .limit = 0xffff_ffff,
            .selector = 0x08,
            .type = 0xb, // execute/read, accessed
            .present = 1,
            .dpl = 0,
            .db = 1, // 32-bit
            .s = 1,
            .l = 0,
            .g = 1,
            .avl = 0,
            .unusable = 0,
        };
        const flat_data = Segment{
            .base = 0,
            .limit = 0xffff_ffff,
            .selector = 0x10,
            .type = 0x3, // read/write, accessed
            .present = 1,
            .dpl = 0,
            .db = 1,
            .s = 1,
            .l = 0,
            .g = 1,
            .avl = 0,
            .unusable = 0,
        };
        sregs.cs = flat_code;
        sregs.ds = flat_data;
        sregs.es = flat_data;
        sregs.fs = flat_data;
        sregs.gs = flat_data;
        sregs.ss = flat_data;
        sregs.tr = .{ .selector = 0, .limit = 0, .present = 0, .unusable = 1 };
        sregs.ldt = .{ .selector = 0, .limit = 0, .present = 0, .unusable = 1 };
        sregs.gdt = .{ .base = 0, .limit = 0 };
        sregs.idt = .{ .base = 0, .limit = 0 };
        // Protected mode, paging off, no write protect, no PAE. Keep the
        // default CR4/extended state otherwise.
        sregs.cr0 = 0x11; // PE | ET
        sregs.cr2 = 0;
        sregs.cr3 = 0;
        sregs.cr4 = 0;
        sregs.efer = 0;
        sregs.cr8 = 0;
        try self.setSregs(&sregs);

        var regs = Regs{};
        regs.rip = entry;
        regs.rflags = 0x2;
        regs.rsp = 0;
        try self.setRegs(&regs);
    }

    /// runOnce executes the vCPU until it exits. `error.Interrupted` means a
    /// host signal interrupted KVM_RUN; callers may retry or stop.
    pub fn runOnce(self: *Vcpu) Error!Exit {
        const rc = linux.ioctl(self.fd, run_ioctl, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => return error.Interrupted,
            else => return error.KvmRun,
        }
        const run = self.runPtr();
        return switch (run.exit_reason) {
            exit_io => blk: {
                const io = run.exit.io;
                const data = self.run_mem[@intCast(io.data_offset)..][0 .. @as(usize, io.size) * @as(usize, io.count)];
                break :blk .{ .io = .{
                    .direction = @fromBackingInt(@intCast(io.direction)),
                    .size = io.size,
                    .port = io.port,
                    .count = io.count,
                    .data = data,
                } };
            },
            exit_mmio => blk: {
                const mm = &run.exit.mmio;
                break :blk .{ .mmio = .{
                    .phys_addr = mm.phys_addr,
                    .is_write = mm.is_write != 0,
                    .data = mm.data[0..@min(@as(usize, mm.len), 8)],
                } };
            },
            exit_hlt => .{ .hlt = {} },
            exit_shutdown => .{ .shutdown = {} },
            exit_system_event => .{ .system_event = run.exit.system_event.type },
            exit_fail_entry => .{ .fail_entry = run.exit.fail_entry.hardware_entry_failure_reason },
            exit_internal_error => .{ .internal_error = run.exit.internal.suberror },
            exit_intr => .{ .intr = {} },
            else => .{ .other = run.exit_reason },
        };
    }
};

test "kvm structs match the kernel ABI sizes" {
    if (!host_supported) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(UserspaceMemoryRegion));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(Segment));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Dtable));
    try std.testing.expectEqual(@as(usize, 312), @sizeOf(Sregs));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(CpuidEntry2));
    try std.testing.expectEqual(@as(usize, 144), @sizeOf(Regs));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(PitConfig));
    try std.testing.expectEqual(@as(u32, 0xae01), create_vm);
    try std.testing.expectEqual(@as(u32, 0xae80), run_ioctl);
}

test "kvm opens on a linux x86_64 host with /dev/kvm" {
    if (!host_supported) return error.SkipZigTest;
    var k = Kvm.open(std.testing.io) catch |err| switch (err) {
        error.KvmUnavailable, error.KvmUnsupported => return error.SkipZigTest,
        else => return err,
    };
    defer k.close();
}
