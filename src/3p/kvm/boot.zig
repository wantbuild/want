//! boot is the x86-64 direct-KVM guest boot helper on top of api.zig. It loads a
//! boot ELF and arbitrary seeded memory into guest RAM, puts vCPU 0 in 32-bit
//! protected mode at the ELF entry, and runs the PC-style serial/poweroff port
//! protocol the dnu amd64 boot uses. It has no QEMU dependency and no dnu
//! dependency, so both the usermode executor and the dnu benchmarks can share
//! it.

const std = @import("std");
const linux = std.os.linux;
const api = @import("api.zig");
const elf = @import("elf");

/// split_min is the RAM size at which the dnu amd64 boot expects QEMU pc's
/// 3..4 GiB PCI hole split: 3 GiB at physical 0 and the remainder at 4 GiB.
pub const split_min: u64 = 0xe000_0000;
const low_ram_limit: u64 = 3 << 30;
const high_ram_base: u64 = 4 << 30;
const pci_hole_base: u64 = 3 << 30;
const kernel_vma: u64 = 0xffffffff80000000;

/// line_notify_port and line_wait_port are the PIO ports the dnu amd64 guest
/// uses to reach the host for external device lines. They must match
/// stdlib/os/dnu/boot/root.zig and boot/amd64.zig.
pub const line_notify_port: u16 = 0x510;
pub const line_wait_port: u16 = 0x511;

/// LineTransport lets the host KVM run loop service guest device-line exits.
/// notify receives an outgoing guest->host line id; wait blocks until the host
/// has asserted an incoming line (or another wake event).
pub const LineTransport = struct {
    ctx: ?*anyopaque = null,
    notify: *const fn (ctx: ?*anyopaque, line: u32) anyerror!void,
    wait: *const fn (ctx: ?*anyopaque) anyerror!void,
};

pub const Options = struct {
    /// cores is the requested vCPU count. Only vCPU 0 is started today; the
    /// guest's own boot discovers the cores it can start, so one is safe.
    cores: u32 = 1,
    /// irqchip creates the in-kernel PIC/PIT/local APIC so the dnu timer works
    /// without userspace port emulation.
    irqchip: bool = true,
};

/// RunResult reports how the guest stopped.
pub const RunResult = struct {
    powered_off: bool = false,
    halted: bool = false,
};

/// Memory is a guest RAM mapping with the physical-address layout the dnu
/// amd64 boot expects: below 3.5 GiB it is contiguous at physical 0; at or
/// above it, the low 3 GiB sits at physical 0 and the rest at 4 GiB. It lets a
/// caller prepare the guest image before a forked KVM child creates the VM.
pub const Memory = struct {
    ram: []align(4096) u8,
    ram_bytes: u64,
    split: bool,

    pub fn init(ram: []align(4096) u8, ram_bytes: u64) !Memory {
        if (ram.len < ram_bytes) return error.InvalidRam;
        const split = ram_bytes >= split_min;
        if (split and ram_bytes <= low_ram_limit) return error.InvalidRam;
        return .{ .ram = ram, .ram_bytes = ram_bytes, .split = split };
    }

    fn hostSlice(self: *const Memory, gpa: u64, len: u64) ![]u8 {
        if (len == 0) return &.{};
        if (self.split) {
            if (gpa < pci_hole_base and gpa + len <= pci_hole_base) {
                return self.ram[@intCast(gpa)..][0..@intCast(len)];
            }
            if (gpa >= high_ram_base) {
                const off = low_ram_limit + (gpa - high_ram_base);
                const end = off + len;
                if (end > self.ram_bytes) return error.GuestAddressOutOfRange;
                return self.ram[@intCast(off)..@intCast(end)];
            }
            return error.GuestAddressOutOfRange;
        }
        const end = gpa + len;
        if (end > self.ram_bytes) return error.GuestAddressOutOfRange;
        return self.ram[@intCast(gpa)..@intCast(end)];
    }

    /// writePhys copies `bytes` into guest physical memory. It handles the
    /// optional 3..4 GiB hole split, but a single write may not straddle it.
    pub fn writePhys(self: *const Memory, gpa: u64, bytes: []const u8) !void {
        const dst = try self.hostSlice(gpa, bytes.len);
        @memcpy(dst, bytes);
    }

    /// zeroPhys zeroes `len` bytes of guest physical memory.
    pub fn zeroPhys(self: *const Memory, gpa: u64, len: u64) !void {
        const dst = try self.hostSlice(gpa, len);
        @memset(dst, 0);
    }

    /// readPhys returns a mutable slice of guest physical memory.
    pub fn readPhys(self: *const Memory, gpa: u64, len: u64) ![]u8 {
        return self.hostSlice(gpa, len);
    }

    /// loadElf parses a static 64-bit ELF and copies its PT_LOAD segments to
    /// the addresses in their program headers. It returns the entry address as
    /// a guest physical address. When `fresh` is true the RAM is known to be
    /// zero, so each segment's BSS tail need not be written before loading.
    pub fn loadElf(self: *const Memory, alloc: std.mem.Allocator, bytes: []const u8, fresh: bool) !u64 {
        const image = try elf.parse(alloc, bytes);
        defer alloc.free(image.segments);
        for (image.segments) |seg| {
            var phys = seg.paddr;
            if (phys == seg.vaddr and seg.vaddr >= kernel_vma) phys = seg.vaddr - kernel_vma;
            if (!fresh and seg.memsz != 0) try self.zeroPhys(phys, seg.memsz);
            if (seg.filesz != 0) try self.writePhys(phys, seg.bytes(bytes));
        }
        var entry = image.entry;
        if (entry >= kernel_vma) entry -= kernel_vma;
        return entry;
    }
};

/// available reports whether this host can create a KVM VM.
pub fn available(io: std.Io) bool {
    if (!api.host_supported) return false;
    var k = api.Kvm.open(io) catch return false;
    defer k.close();
    var vm = k.createVm() catch return false;
    vm.deinit();
    return true;
}

/// Boot owns one direct-KVM VM, its vCPU, and the guest RAM slice the caller
/// supplied. The caller keeps the RAM mapping alive and serves any shared
/// device regions in it.
pub const Boot = struct {
    alloc: std.mem.Allocator,
    kvm: api.Kvm,
    vm: api.Vm,
    vcpu: api.Vcpu,
    mem: Memory,
    /// lines services the guest's PIO line exits when set.
    lines: ?LineTransport = null,

    /// init creates a KVM VM over `ram` and configures the initial vCPU.
    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        ram: []align(4096) u8,
        ram_bytes: u64,
        options: Options,
    ) !Boot {
        if (!api.host_supported) return error.KvmUnsupported;
        const kvm = try api.Kvm.open(io);
        return initFromKvm(alloc, kvm, ram, ram_bytes, options);
    }

    /// initWithFd is init for a forked child that already opened /dev/kvm with
    /// raw syscalls. It creates the VM in the child's address space and touches
    /// no allocator or std.Io state.
    pub fn initWithFd(
        alloc: std.mem.Allocator,
        kvm_fd: linux.fd_t,
        ram: []align(4096) u8,
        ram_bytes: u64,
        options: Options,
    ) !Boot {
        if (!api.host_supported) return error.KvmUnsupported;
        const kvm = try api.Kvm.fromFd(kvm_fd);
        return initFromKvm(alloc, kvm, ram, ram_bytes, options);
    }

    fn initFromKvm(
        alloc: std.mem.Allocator,
        kvm_in: api.Kvm,
        ram: []align(4096) u8,
        ram_bytes: u64,
        options: Options,
    ) !Boot {
        _ = options.cores;
        var kvm = kvm_in;
        errdefer kvm.close();
        const mem = try Memory.init(ram, ram_bytes);
        var vm = try kvm.createVm();
        errdefer vm.deinit();

        if (mem.split) {
            try vm.addMemory(0, 0, mem.ram[0..low_ram_limit]);
            try vm.addMemory(1, high_ram_base, mem.ram[@intCast(low_ram_limit)..@intCast(ram_bytes)]);
        } else {
            try vm.addMemory(0, 0, mem.ram[0..@intCast(ram_bytes)]);
        }

        if (options.irqchip) {
            // KVM's x86 irqchip wants a TSS address outside low RAM. QEMU pc
            // uses this one; it sits in the reserved top page below 4 GiB.
            try vm.setTssAddr(0xfffb_d000);
            try vm.createIrqchip();
            try vm.createPit();
        }
        var vcpu = try vm.createVcpu(0);
        errdefer vcpu.deinit();

        return .{
            .alloc = alloc,
            .kvm = kvm,
            .vm = vm,
            .vcpu = vcpu,
            .mem = mem,
        };
    }

    pub fn deinit(self: *Boot) void {
        self.vcpu.deinit();
        self.vm.deinit();
        self.kvm.close();
    }

    pub fn setLines(self: *Boot, lines: LineTransport) void {
        self.lines = lines;
    }

    pub fn writePhys(self: *const Boot, gpa: u64, bytes: []const u8) !void {
        return self.mem.writePhys(gpa, bytes);
    }

    pub fn zeroPhys(self: *const Boot, gpa: u64, len: u64) !void {
        return self.mem.zeroPhys(gpa, len);
    }

    pub fn readPhys(self: *const Boot, gpa: u64, len: u64) ![]u8 {
        return self.mem.readPhys(gpa, len);
    }

    pub fn loadElf(self: *const Boot, bytes: []const u8, fresh: bool) !u64 {
        return self.mem.loadElf(self.alloc, bytes, fresh);
    }

    /// start puts vCPU 0 into flat 32-bit protected mode at `entry`.
    pub fn start(self: *Boot, entry: u64) !void {
        try self.vcpu.setupProtected32(entry);
    }

    /// Sink receives the bytes the guest writes to COM1 as it runs.
    pub const Sink = struct {
        ctx: ?*anyopaque,
        write: *const fn (ctx: ?*anyopaque, bytes: []const u8) anyerror!void,
    };

    /// runSink loops over KVM_RUN exits, delivering the PC serial port (0x3f8)
    /// to `sink` and treating the ACPI S5 poweroff port (0x604) as a clean
    /// stop. It does not allocate, so it is safe to call in a forked child.
    pub fn runSink(self: *Boot, sink: Sink) !RunResult {
        var result: RunResult = .{};
        while (true) {
            const exit = self.vcpu.runOnce() catch |err| switch (err) {
                error.Interrupted => continue,
                else => return err,
            };
            switch (exit) {
                .io => |io| {
                    if (io.direction == .in) {
                        @memset(io.data, 0);
                        if (io.port == 0x3fd) @memset(io.data, 0x20); // LSR: THR empty
                        continue;
                    }
                    if (io.port == line_notify_port or io.port == line_wait_port) {
                        const lines = self.lines orelse return error.MissingLineTransport;
                        if (io.port == line_notify_port) {
                            if (io.data.len < 4) return error.InvalidLineNotification;
                            const line = std.mem.readInt(u32, io.data[0..4], .little);
                            try lines.notify(lines.ctx, line);
                        } else {
                            try lines.wait(lines.ctx);
                        }
                        continue;
                    }
                    var off: usize = 0;
                    var i: usize = 0;
                    while (i < io.count) : (i += 1) {
                        const len: usize = io.size;
                        const chunk = io.data[off..][0..len];
                        if (io.port == 0x3f8) {
                            try sink.write(sink.ctx, chunk);
                        } else if (io.port == 0x604 and len >= 2) {
                            const value = std.mem.readInt(u16, chunk[0..2], .little);
                            if (value == 0x2000) {
                                result.powered_off = true;
                                return result;
                            }
                        }
                        // PIT/PIC ports are handled by the in-kernel irqchip;
                        // anything else is ignored.
                        off += len;
                    }
                },
                .mmio => |mm| {
                    // Without an in-kernel APIC, ignore local-APIC accesses:
                    // the boot's IPI delivery-status poll sees zero and
                    // continues with the cores actually present.
                    if (!mm.is_write) @memset(mm.data, 0);
                },
                .hlt => {
                    result.halted = true;
                    return result;
                },
                .shutdown, .system_event => return result,
                .intr => continue,
                .fail_entry => return error.KvmFailEntry,
                .internal_error => return error.KvmInternalError,
                .other => return error.KvmUnexpectedExit,
            }
        }
    }

    /// run captures the serial output into `serial`.
    pub fn run(self: *Boot, serial: *std.ArrayListUnmanaged(u8)) !RunResult {
        const Ctx = struct {
            alloc: std.mem.Allocator,
            serial: *std.ArrayListUnmanaged(u8),
            fn write(ctx: ?*anyopaque, bytes: []const u8) anyerror!void {
                const c: *@This() = @ptrCast(@alignCast(ctx.?));
                try c.serial.appendSlice(c.alloc, bytes);
            }
        };
        var ctx = Ctx{ .alloc = self.alloc, .serial = serial };
        return self.runSink(.{ .ctx = &ctx, .write = Ctx.write });
    }

    /// runFd captures serial output by writing it directly to `fd` with raw
    /// syscalls. It allocates nothing, so it is the run loop for a forked
    /// KVM child.
    pub fn runFd(self: *Boot, fd: linux.fd_t) !RunResult {
        const Ctx = struct {
            fd: linux.fd_t,
            fn write(ctx: ?*anyopaque, bytes: []const u8) anyerror!void {
                const c: *@This() = @ptrCast(@alignCast(ctx.?));
                var off: usize = 0;
                while (off < bytes.len) {
                    const rc = linux.write(c.fd, bytes.ptr + off, bytes.len - off);
                    switch (linux.errno(rc)) {
                        .SUCCESS => {
                            if (rc == 0) return error.WriteFailed;
                            off += rc;
                        },
                        .INTR => continue,
                        else => return error.WriteFailed,
                    }
                }
            }
        };
        var ctx = Ctx{ .fd = fd };
        return self.runSink(.{ .ctx = &ctx, .write = Ctx.write });
    }
};
