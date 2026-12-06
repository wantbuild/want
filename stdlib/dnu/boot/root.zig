//! root is the host side of the boot image. `createBootImage` takes the boot
//! ELF and the ELF of the program to run as PID 1 and returns a `BootImage`:
//! the files to hand QEMU, the addresses to load them at, and the descriptor
//! the boot reads to find the program.
//!
//! Nothing about the first process is compiled into the boot. The boot image
//! only fixes where the descriptor lives (`plan_addr`), where the arena it
//! hands PID 1 starts (`arena_start`), and where the optional scenario region
//! goes; `createBootImage` chooses the program's address from QEMU's RAM size
//! and writes a `plan.BootPlan` that names it and the scratch size. So the
//! same boot runs a tiny test program or a full-sized Go binary, and the only
//! thing that changes is the descriptor.
//!
//! The image is not self-contained: QEMU loads the boot with `-kernel` and the
//! descriptor, program, and scenario with `-device loader`. `qemuArgs` writes
//! every piece into a directory and returns the whole argument list.

const std = @import("std");
const builtin = @import("builtin");
const plan = @import("dnu/plan");
const handoff = @import("handoff.zig");

/// Slice, TokenSlice, and InitConfig are the boot-to-userspace handoff; see
/// `handoff.zig`. They live there so the `user` library can share the exact
/// same type by importing `boot`.
pub const Slice = handoff.Slice;
pub const TokenSlice = handoff.TokenSlice;
pub const InitConfig = handoff.InitConfig;
pub const mountMemory = handoff.mountMemory;
pub const max_memory_pieces = handoff.max_memory_pieces;

/// plan_addr is where the host places the boot descriptor, and where the boot
/// reads it. It sits above the boot image and below the arena.
pub const plan_addr: u64 = 0x8100_0000;
/// arena_start is the first byte the boot may use for PID 1's memory. It sits
/// above the boot image and the descriptor page.
pub const arena_start: u64 = 0x8190_0000;
/// ram_base is where the `virt` machine puts RAM.
pub const ram_base: u64 = 0x8000_0000;
/// scenario_addr and scenario_max are the fixed region the host loads a
/// scenario blob into; the boot maps it into PID 1. It sits below the arena.
pub const scenario_addr: u64 = 0x8110_0000;
pub const scenario_max: u64 = 8 << 20;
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

/// Options configures `createBootImage`.
pub const Options = struct {
    /// scenario is an optional blob (a `plan.Plan` page plus an ELF) mapped
    /// into PID 1 at `scenario_addr`.
    scenario: ?[]const u8 = null,
    /// ram_bytes is the RAM QEMU is given with `-m`. The program is placed at
    /// the top of it.
    ram_bytes: u64 = default_ram,
    /// scratch_bytes is how much memory PID 1 gets for child stacks, service
    /// buffers, and heaps.
    scratch_bytes: u64 = default_scratch,
    /// serial is QEMU's `-serial` target. It defaults to `stdio`; a caller that
    /// wants the output in a file (to inspect a hang) names one.
    serial: ?[]const u8 = null,
    /// cores is QEMU's `-smp` count and how many harts the boot brings up.
    cores: u32 = 1,
    /// arch selects the QEMU machine and the fixed addresses the boot reads.
    arch: Arch = .riscv64,
    /// shared_ram is the host path of a file to back guest RAM with
    /// (`memory-backend-file,share=on`), or null for QEMU's anonymous RAM. A
    /// usermode sandbox that serves the guest's service queues from the want
    /// process names one: the host maps the same file, so the queues are
    /// shared live between the two.
    shared_ram: ?[]const u8 = null,
    /// extra_args are appended to QEMU's command line before the fixed tail.
    /// They are how a test attaches a device the boot knows nothing about,
    /// such as a virtio-blk drive.
    extra_args: []const []const u8 = &.{},
};

/// BootImage is the assembled image: the bytes, where each goes, and the
/// descriptor the boot reads.
pub const BootImage = struct {
    /// kernel is the boot ELF QEMU loads with `-kernel`.
    kernel: []const u8,
    /// program is the PID 1 ELF, loaded at `plan.program_at`.
    program: []const u8,
    /// scenario is the optional blob, loaded at `scenario_addr`.
    scenario: ?[]const u8,
    /// plan is the descriptor, loaded a page long at `plan_addr`.
    plan: plan.BootPlan,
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

    /// createBootImage lays `program` at the top of a `ram_bytes` machine,
    /// builds the descriptor for `options.scratch_bytes`, and returns the
    /// pieces. It fails when the program and scratch cannot fit above the
    /// boot's own regions.
    pub fn create(kernel: []const u8, program: []const u8, options: Options) !BootImage {
        const program_bytes = std.mem.alignForward(u64, program.len, 4096);
        const scratch_bytes = std.mem.alignForward(u64, options.scratch_bytes, 4096);
        const cfg = archConfig(options.arch);
        // QEMU's PVH boot writes its `hvm_start_info` and related structures at
        // the top of RAM, so the amd64 program is placed below a margin.
        const reserve: u64 = if (options.arch == .amd64) 4 << 20 else 0;
        const ram_top = cfg.ram_base + options.ram_bytes;
        if (ram_top < cfg.arena_start + program_bytes + scratch_bytes + reserve) return error.ProgramTooLarge;

        // The program sits at the top of RAM; the arena runs from
        // `arena_start` up to it.
        const program_at = ram_top - reserve - program_bytes;
        if (options.scenario) |s| {
            if (s.len > scenario_max) return error.ScenarioTooLarge;
        }
        const bp = plan.BootPlan{
            .program_at = program_at,
            .program_len = program.len,
            .scratch_bytes = scratch_bytes,
            .cores = if (options.cores == 0) 1 else options.cores,
        };

        return .{
            .kernel = kernel,
            .program = program,
            .scenario = options.scenario,
            .plan = bp,
            .ram_bytes = options.ram_bytes,
            .serial = options.serial,
            .arch = options.arch,
            .shared_ram = options.shared_ram,
            .extra_args = options.extra_args,
        };
    }

    /// qemuArgs writes the kernel, descriptor, program, and scenario into `dir`
    /// and returns the full QEMU argument list, starting with `qemu`. The
    /// returned slice and every string in it are allocated from `a`.
    pub fn qemuArgs(self: BootImage, a: std.mem.Allocator, dir: std.Io.Dir, io: std.Io, qemu: []const u8) ![][]const u8 {
        var plan_page: [4096]u8 = @splat(0);
        @memcpy(plan_page[0..@sizeOf(plan.BootPlan)], std.mem.asBytes(&self.plan));

        try dir.writeFile(io, .{ .sub_path = "boot-kernel.elf", .data = self.kernel });
        try dir.writeFile(io, .{ .sub_path = "boot-plan.bin", .data = &plan_page });
        try dir.writeFile(io, .{ .sub_path = "boot-program.bin", .data = self.program });
        if (self.scenario) |s| {
            try dir.writeFile(io, .{ .sub_path = "boot-scenario.bin", .data = s });
        }

        const kernel_path = try realPath(a, dir, io, "boot-kernel.elf");
        errdefer a.free(kernel_path);
        const plan_path = try realPath(a, dir, io, "boot-plan.bin");
        errdefer a.free(plan_path);
        const program_path = try realPath(a, dir, io, "boot-program.bin");
        errdefer a.free(program_path);
        var scenario_path: ?[]const u8 = null;
        if (self.scenario != null) {
            scenario_path = try realPath(a, dir, io, "boot-scenario.bin");
        }

        const cfg = archConfig(self.arch);
        const plan_loader = try std.fmt.allocPrint(a, "loader,file={s},addr=0x{x},force-raw=on", .{ plan_path, cfg.plan_addr });
        errdefer a.free(plan_loader);
        const program_loader = try std.fmt.allocPrint(a, "loader,file={s},addr=0x{x},force-raw=on", .{ program_path, self.plan.program_at });
        errdefer a.free(program_loader);
        var scenario_loader: ?[]const u8 = null;
        if (scenario_path) |p| {
            scenario_loader = try std.fmt.allocPrint(a, "loader,file={s},addr=0x{x},force-raw=on", .{ p, cfg.scenario_addr });
        }

        const ram = try std.fmt.allocPrint(a, "{d}M", .{self.ram_bytes >> 20});
        errdefer a.free(ram);

        var argv: std.ArrayList([]const u8) = .empty;
        errdefer argv.deinit(a);
        try argv.append(a, qemu);
        // Guest RAM is a shared file: the host has already created and sized
        // it, and QEMU maps it MAP_SHARED. QEMU wires a memory backend to the
        // machine with `-numa node,memdev=` (the same way the vm executor's
        // vhost-user devices do), not `-machine memory-backend=`.
        if (self.shared_ram) |path| {
            try argv.append(a, "-object");
            try argv.append(a, try std.fmt.allocPrint(a, "memory-backend-file,id=dnurm,size={d},mem-path={s},share=on", .{ self.ram_bytes, path }));
        }
        // An amd64 guest on an amd64 host can run under KVM. Without it QEMU
        // falls back to TCG, where the sandbox's cross-process service queues
        // take tens of milliseconds per round trip and loading a guest image
        // is impractical. Use KVM when the host exposes it.
        const accelerated = self.arch == .amd64 and builtin.cpu.arch == .x86_64 and kvmAvailable(io);
        if (accelerated) {
            try argv.append(a, "-accel");
            try argv.append(a, "kvm");
        }
        try argv.append(a, "-machine");
        try argv.append(a, switch (self.arch) {
            .amd64 => "pc",
            .riscv64 => "virt",
            // EL2 gives QEMU the HVC conduit its PSCI is reached on; the boot
            // drops from EL2 to EL1 before running the kernel.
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
        if (self.plan.cores > 1) {
            const smp = try std.fmt.allocPrint(a, "{d}", .{self.plan.cores});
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
        try argv.append(a, "-device");
        try argv.append(a, program_loader);
        if (scenario_loader) |s| {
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

    /// programAt is where the PID 1 ELF sits in RAM.
    pub fn programAt(self: BootImage) u64 {
        return self.plan.program_at;
    }
};

/// createBootImage is the one entry: it is `BootImage.create`.
pub fn createBootImage(kernel: []const u8, program: []const u8, options: Options) !BootImage {
    return BootImage.create(kernel, program, options);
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
