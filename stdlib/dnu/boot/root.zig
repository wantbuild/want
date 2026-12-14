//! root is the host side of the boot image. `createBootImage` takes the boot
//! ELF and a `boot.Image` (the initial `mach.Thread`, the mounts, and the
//! blobs QEMU copies to fixed addresses) and returns a `BootImage`: the files
//! to hand QEMU, the addresses to load them at, and the descriptor the boot
//! reads.
//!
//! Nothing about the first process is compiled into the boot. The boot fixes
//! only the per-arch descriptor, arena, and plan addresses (`archConfig`); the
//! `Image` names everything else. So the same boot runs a tiny test program or
//! a full-sized Go binary, and the only thing that changes is the descriptor.
//!
//! The image is not self-contained: QEMU loads the boot with `-kernel` and the
//! descriptor and loaders with `-device loader`. `qemuArgs` writes every piece
//! into a directory and returns the whole argument list.

const std = @import("std");
const builtin = @import("builtin");
const mach = @import("dnu/mach");
const plan = @import("dnu/plan");
const handoff = @import("handoff.zig");

/// Slice, TokenSlice, and InitConfig are the boot-to-userspace handoff; see
/// `handoff.zig`. They live there so the `user` library can share the exact
/// same type by importing `boot`.
pub const Slice = handoff.Slice;
pub const TokenSlice = handoff.TokenSlice;
pub const InitConfig = handoff.InitConfig;
pub const MapEntry = handoff.MapEntry;
pub const regionPhys = handoff.regionPhys;
pub const mountMemory = handoff.mountMemory;
pub const max_memory_pieces = handoff.max_memory_pieces;

/// result_magic frames the final machine state a boot writes to its shutdown
/// sink, so a host reading a serial log can find it. The frame is
/// `result_magic`, a u32 length, then the `mach.Thread` bytes (see
/// `launch.zig`).
pub const result_magic: u32 = 0x53544d54; // "TMTS"

/// handoff_va is where a usermode task's `InitConfig` appears. It sits above
/// the task image, stack, and device regions and clear of the cap service's
/// fixed address.
pub const handoff_va: u64 = 0x5_0000_0000;

/// default_ram is the RAM `createBootImage` asks QEMU for when none is given.
/// It must hold the boot image, the descriptor, the program, and the arena.
pub const default_ram: u64 = 256 << 20;
/// default_scratch is the arena PID 1 may carve its children's memory from.
pub const default_scratch: u64 = 48 << 20;

/// Arch names the qemu machine a boot image targets. The boot and the host
/// must agree on every fixed address, so both come from `ArchConfig`.
pub const Arch = enum { riscv64, amd64, arm64 };

/// ArchConfig is the per-arch set of fixed addresses `create` and `qemuArgs`
/// must agree with the boot on.
pub const ArchConfig = struct {
    ram_base: u64,
    plan_addr: u64,
    arena_start: u64,
    scenario_addr: u64,
};

/// archConfig returns the fixed addresses for `arch`.
pub fn archConfig(arch: Arch) ArchConfig {
    return switch (arch) {
        .riscv64 => .{
            .ram_base = 0x8000_0000,
            .plan_addr = 0x8100_0000,
            .arena_start = 0x8190_0000,
            .scenario_addr = 0x8110_0000,
        },
        .amd64 => .{
            .ram_base = 0,
            .plan_addr = 0x0200_0000,
            .arena_start = 0x0400_0000,
            .scenario_addr = 0x0300_0000,
        },
        .arm64 => .{
            .ram_base = 0x4000_0000,
            .plan_addr = 0x4200_0000,
            .arena_start = 0x4400_0000,
            .scenario_addr = 0x4300_0000,
        },
    };
}

/// Mount is one thing the boot makes appear at `dst` in the new environment.
/// Everything is carried in the data; the boot assumes no userspace address.
pub const Mount = struct {
    dst: u64,
    src: Source,

    pub const Source = union(enum) {
        /// Host-provided bytes: `len` hardware bytes at `phys` appear at dst.
        mem: struct { phys: u64, len: u64 },
        /// Kernel-provided zeroed pages.
        zero: u64,
        /// Kernel-provided pages filled with `byte`.
        fill: struct { byte: u8, len: u64 },
        /// The kernel builds an `InitConfig` at dst over the resources it
        /// owns: the free arena tail, compute slices, the console, and IRQs.
        handoff: void,
    };
};

/// Image is the whole description of the new environment.
pub const Image = struct {
    /// thread is its exact initial `mach.Thread`, as raw bytes.
    thread: []const u8,
    /// mounts are applied in order. A `mem` mount's `phys` names bytes in one
    /// of `loaders`.
    mounts: []const Mount,
    /// loaders are host blobs QEMU copies to fixed hardware addresses before
    /// the machine starts. A program is loaded at the top of RAM; a fixed
    /// region (a scenario, say) is loaded at its own address.
    loaders: []const Loader = &.{},

    pub const Loader = struct {
        bytes: []const u8,
        addr: u64,
    };
};

/// Options configures `createBootImage`.
pub const Options = struct {
    /// ram_bytes is QEMU's `-m`.
    ram_bytes: u64 = default_ram,
    /// scratch_bytes is how much RAM the boot may carve for zero/fill mounts.
    scratch_bytes: u64 = default_scratch,
    /// serial is QEMU's `-serial` target. It defaults to `stdio`; a caller that
    /// wants the output in a file (to inspect a hang) names one.
    serial: ?[]const u8 = null,
    /// cores is QEMU's `-smp` count and how many harts the boot brings up.
    cores: u32 = 1,
    /// arch selects the QEMU machine and the fixed addresses the boot reads.
    arch: Arch = .riscv64,
    /// shared_ram is the host path of a file to back guest RAM with
    /// (`memory-backend-file,share=on`), or null for QEMU's anonymous RAM.
    shared_ram: ?[]const u8 = null,
    /// extra_args are appended to QEMU's command line before the fixed tail.
    extra_args: []const []const u8 = &.{},
};

/// BootImage is the assembled image: the kernel, the environment, and where
/// each is loaded.
pub const BootImage = struct {
    /// kernel is the boot ELF QEMU loads with `-kernel`.
    kernel: []const u8,
    /// image is the environment the boot builds.
    image: Image,
    /// scratch_bytes is the RAM the boot may carve zero/fill mounts from.
    scratch_bytes: u64,
    /// cores is how many harts the boot brings up.
    cores: u32,
    /// ram_bytes is QEMU's `-m`.
    ram_bytes: u64,
    /// serial is QEMU's `-serial` target.
    serial: ?[]const u8,
    /// arch selects the QEMU machine and the loader addresses.
    arch: Arch,
    /// shared_ram is the host path backing guest RAM, or null.
    shared_ram: ?[]const u8,
    /// extra_args are passed through to QEMU's command line.
    extra_args: []const []const u8 = &.{},

    /// create records the image and rejects one that cannot fit.
    pub fn create(kernel: []const u8, image: Image, options: Options) !BootImage {
        const cfg = archConfig(options.arch);
        const scratch = std.mem.alignForward(u64, options.scratch_bytes, 4096);
        const ram_top = cfg.ram_base + options.ram_bytes;
        for (image.loaders) |l| {
            const len = std.mem.alignForward(u64, l.bytes.len, 4096);
            const end = l.addr + len;
            if (l.addr < cfg.ram_base or end > ram_top) return error.ProgramTooLarge;
            // The arena and the loaders must not overlap.
            if (l.addr < cfg.arena_start + scratch and end > cfg.arena_start) return error.ProgramTooLarge;
        }
        return .{
            .kernel = kernel,
            .image = image,
            .scratch_bytes = scratch,
            .cores = if (options.cores == 0) 1 else options.cores,
            .ram_bytes = options.ram_bytes,
            .serial = options.serial,
            .arch = options.arch,
            .shared_ram = options.shared_ram,
            .extra_args = options.extra_args,
        };
    }

    /// qemuArgs writes the kernel, descriptor, and host image into `dir` and
    /// returns the full QEMU argument list, starting with `qemu`.
    pub fn qemuArgs(self: BootImage, a: std.mem.Allocator, dir: std.Io.Dir, io: std.Io, qemu: []const u8) ![][]const u8 {
        const blob = try self.planBlob(a);
        errdefer a.free(blob);

        try dir.writeFile(io, .{ .sub_path = "boot-kernel.elf", .data = self.kernel });
        try dir.writeFile(io, .{ .sub_path = "boot-plan.bin", .data = blob });

        const kernel_path = try realPath(a, dir, io, "boot-kernel.elf");
        errdefer a.free(kernel_path);
        const plan_path = try realPath(a, dir, io, "boot-plan.bin");
        errdefer a.free(plan_path);

        var loader_args: std.ArrayList([]const u8) = .empty;
        errdefer loader_args.deinit(a);
        for (self.image.loaders, 0..) |l, i| {
            const name = try std.fmt.allocPrint(a, "boot-image-{d}.bin", .{i});
            try dir.writeFile(io, .{ .sub_path = name, .data = l.bytes });
            const path = try realPath(a, dir, io, name);
            const arg = try std.fmt.allocPrint(a, "loader,file={s},addr=0x{x},force-raw=on", .{ path, l.addr });
            try loader_args.append(a, arg);
        }

        const cfg = archConfig(self.arch);
        const plan_loader = try std.fmt.allocPrint(a, "loader,file={s},addr=0x{x},force-raw=on", .{ plan_path, cfg.plan_addr });
        errdefer a.free(plan_loader);

        const ram = try std.fmt.allocPrint(a, "{d}M", .{self.ram_bytes >> 20});
        errdefer a.free(ram);

        var argv: std.ArrayList([]const u8) = .empty;
        errdefer argv.deinit(a);
        try argv.append(a, qemu);
        if (self.shared_ram) |path| {
            try argv.append(a, "-object");
            try argv.append(a, try std.fmt.allocPrint(a, "memory-backend-file,id=dnurm,size={d},mem-path={s},share=on", .{ self.ram_bytes, path }));
        }
        const accelerated = self.arch == .amd64 and builtin.cpu.arch == .x86_64 and kvmAvailable(io);
        if (accelerated) {
            try argv.append(a, "-accel");
            try argv.append(a, "kvm");
        }
        try argv.append(a, "-machine");
        try argv.append(a, switch (self.arch) {
            .amd64 => "pc",
            .riscv64 => "virt",
            .arm64 => "virt,virtualization=on",
        });
        try argv.append(a, "-cpu");
        try argv.append(a, switch (self.arch) {
            .riscv64 => "rv64,zkr=on,d=on,f=on",
            .amd64 => if (accelerated) "host" else "max",
            .arm64 => "cortex-a57",
        });
        if (self.arch == .riscv64) {
            try argv.append(a, "-bios");
            try argv.append(a, "none");
        }
        try argv.append(a, "-kernel");
        try argv.append(a, kernel_path);
        try argv.append(a, "-m");
        try argv.append(a, ram);
        if (self.cores > 1) {
            const smp = try std.fmt.allocPrint(a, "{d}", .{self.cores});
            errdefer a.free(smp);
            try argv.append(a, "-smp");
            try argv.append(a, smp);
        }
        if (self.shared_ram != null) {
            try argv.append(a, "-numa");
            try argv.append(a, "node,memdev=dnurm");
        }
        try argv.append(a, "-device");
        try argv.append(a, plan_loader);
        for (loader_args.items) |s| {
            try argv.append(a, "-device");
            try argv.append(a, s);
        }
        try argv.appendSlice(a, self.extra_args);
        const serial = self.serial orelse "stdio";
        const tail = [_][]const u8{
            "-display", "none", "-monitor",   "none",
            "-serial",  serial, "-no-reboot",
        };
        try argv.appendSlice(a, &tail);
        return argv.toOwnedSlice(a);
    }

    /// planBlob serializes the descriptor: the `BootPlan` header, then the
    /// thread bytes, the `BootMount` array, and the `BootCap` arrays, all at
    /// offsets relative to `plan_addr`.
    fn planBlob(self: BootImage, a: std.mem.Allocator) ![]u8 {
        var blob: std.ArrayListUnmanaged(u8) = .empty;
        errdefer blob.deinit(a);

        try blob.appendNTimes(a, 0, @sizeOf(plan.BootPlan));
        const thread_off: u64 = blob.items.len;
        try blob.appendSlice(a, self.image.thread);
        while (blob.items.len % 8 != 0) try blob.append(a, 0);
        const mounts_off: u64 = blob.items.len;
        try blob.appendNTimes(a, 0, self.image.mounts.len * @sizeOf(plan.BootMount));

        for (self.image.mounts, 0..) |m, i| {
            var bm = plan.BootMount{ .dst = m.dst };
            switch (m.src) {
                .mem => |s| {
                    bm.kind = .mem;
                    bm.len = s.len;
                    bm.arg = s.phys;
                },
                .zero => |len| {
                    bm.kind = .zero;
                    bm.len = len;
                },
                .fill => |f| {
                    bm.kind = .fill;
                    bm.len = f.len;
                    bm.arg = f.byte;
                },
                .handoff => bm.kind = .handoff,
            }
            const at: usize = @intCast(mounts_off + @as(u64, i) * @sizeOf(plan.BootMount));
            @memcpy(blob.items[at..][0..@sizeOf(plan.BootMount)], std.mem.asBytes(&bm));
        }

        const bp = plan.BootPlan{
            .thread_len = @intCast(self.image.thread.len),
            .num_mounts = @intCast(self.image.mounts.len),
            .thread_off = thread_off,
            .mounts_off = mounts_off,
            .scratch = self.scratch_bytes,
            .cores = self.cores,
        };
        @memcpy(blob.items[0..@sizeOf(plan.BootPlan)], std.mem.asBytes(&bp));
        return blob.toOwnedSlice(a);
    }
};

/// createBootImage is the one entry: it is `BootImage.create`.
pub fn createBootImage(kernel: []const u8, image: Image, options: Options) !BootImage {
    return BootImage.create(kernel, image, options);
}

/// userImage returns `image` with a `handoff` mount at `handoff_va` and the
/// initial thread's boot-config register pointed at it. The boot fills that
/// `InitConfig` with the memory, compute, console, and interrupt resources it
/// owns, so a usermode program reaches them without the caller naming any
/// address (see `launch.handOffBoot`). The thread's entry, stack, and other
/// registers are preserved.
pub fn userImage(a: std.mem.Allocator, arch: Arch, image: Image, cfg_va: u64) !Image {
    const mounts = try a.alloc(Mount, image.mounts.len + 1);
    @memcpy(mounts[0..image.mounts.len], image.mounts);
    mounts[image.mounts.len] = .{ .dst = cfg_va, .src = .handoff };

    const thread: []const u8 = switch (arch) {
        .riscv64 => blk: {
            const t = try a.create(mach.riscv64.Thread);
            @memcpy(std.mem.asBytes(t), image.thread);
            mach.riscv64.setEntry(t, t.pc, t.regs[2], cfg_va, 0, 0);
            break :blk std.mem.asBytes(t);
        },
        .amd64 => blk: {
            const t = try a.create(mach.amd64.Thread);
            @memcpy(std.mem.asBytes(t), image.thread);
            mach.amd64.setEntry(t, t.rip, t.regs[mach.amd64.Thread.rsp], cfg_va, 0, 0);
            break :blk std.mem.asBytes(t);
        },
        .arm64 => blk: {
            const t = try a.create(mach.arm64.Thread);
            @memcpy(std.mem.asBytes(t), image.thread);
            mach.arm64.setEntry(t, t.pc, t.sp_el0, cfg_va, 0, 0);
            break :blk std.mem.asBytes(t);
        },
    };
    return .{ .thread = thread, .mounts = mounts, .loaders = image.loaders };
}

/// kvmAvailable reports whether the host exposes /dev/kvm to this process.
fn kvmAvailable(io: std.Io) bool {
    const f = std.Io.Dir.openFileAbsolute(io, "/dev/kvm", .{ .mode = .read_write }) catch return false;
    f.close(io);
    return true;
}

/// realPath resolves `sub_path` in `dir` to an absolute path owned by `a`.
fn realPath(a: std.mem.Allocator, dir: std.Io.Dir, io: std.Io, sub_path: []const u8) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPathFile(io, sub_path, &buf);
    return a.dupe(u8, buf[0..len]);
}
