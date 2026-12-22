//! root is the host side of the boot image. `createBootImage` takes the boot
//! ELF and a `launch.Image` (the initial `mach.Thread`, the mounts, and the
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
//! descriptor and seeded mounts with `-device loader`. `qemuArgs` writes every
//! piece into a directory and returns the whole argument list.

const std = @import("std");
const builtin = @import("builtin");
const mach = @import("dnu/mach");
const launch = @import("dnu/launch");

const Mount = launch.Mount;
const Image = launch.Image;

/// PIO ports the guest kernel uses to reach the host for external device
/// lines. They must match src/3p/kvm/boot.zig.
pub const line_notify_port: u16 = 0x510;
pub const line_wait_port: u16 = 0x511;

/// max_device_regions bounds the trusted external-device regions a boot can
/// hand the kernel via BootConfig.
pub const max_device_regions = 16;

/// DeviceRegion is one external-device shared-memory range and its two line
/// ids. The start and length are guest-physical bytes.
pub const DeviceRegion = struct {
    start: u64,
    len: u64,
    to_device: u32 = 0,
    from_device: u32 = 0,
};

/// BootConfig is the boot-only configuration carried in the launch.Image
/// value as a tagged mount record. The launch.Image wire format stays
/// unchanged: the boot strips this record before launching the environment.
pub const BootConfig = struct {
    /// scratch_bytes is the low arena size the first process may use from the
    /// boot's arena_start; zero keeps the boot's default scratch size.
    scratch_bytes: u64 = 0,
    /// high_scratch_bytes is the optional amd64 physical arena above 4 GiB.
    high_scratch_bytes: u64 = 0,
    /// entropy seeds the board's random source so each boot's getrandom
    /// stream differs, even when the boot image is identical.
    entropy: u64 = 0,
    /// cores is the machine's vCPU count when the host knows it; zero leaves
    /// the boot to discover cores itself. One lets the boot skip AP bring-up.
    cores: u32 = 0,
    /// result_phys is a guest physical page the boot writes the final thread
    /// frame into instead of the serial sink. Zero keeps serial framing.
    result_phys: u64 = 0,
    /// line_phys is a guest physical page holding line counters for external
    /// device regions; line_slots is how many u64 counter slots it has.
    line_phys: u64 = 0,
    line_slots: u32 = 0,
    /// device_region_count is how many entries of device_regions are live.
    device_region_count: u8 = 0,
    device_regions: [max_device_regions]DeviceRegion = @splat(.{ .start = 0, .len = 0 }),

    pub fn addDeviceRegion(self: *BootConfig, region: DeviceRegion) !void {
        if (region.len == 0) return error.InvalidDeviceRegion;
        if (self.device_region_count >= max_device_regions) return error.TooManyDeviceRegions;
        self.device_regions[self.device_region_count] = region;
        self.device_region_count += 1;
    }
};

/// TAG_BOOT_CONFIG marks the control mount that carries a BootConfig.
pub const TAG_BOOT_CONFIG = "dnu/boot/config";
/// TAG_BOOT_ENTROPY marks the control mount that carries host entropy.
pub const TAG_BOOT_ENTROPY = "dnu/boot/entropy";
/// TAG_BOOT_CORES marks the control mount that carries the expected core count.
pub const TAG_BOOT_CORES = "dnu/boot/cores";
/// TAG_BOOT_RESULT marks the control mount naming a physical result page.
pub const TAG_BOOT_RESULT = "dnu/boot/result";
/// TAG_BOOT_LINES marks the control mount naming the shared line page.
pub const TAG_BOOT_LINES = "dnu/boot/lines";
/// TAG_BOOT_DEVICE marks one control mount describing a DeviceRegion.
pub const TAG_BOOT_DEVICE = "dnu/boot/device";
const boot_config_tags = [_][]const u8{TAG_BOOT_CONFIG};
const boot_entropy_tags = [_][]const u8{TAG_BOOT_ENTROPY};
const boot_cores_tags = [_][]const u8{TAG_BOOT_CORES};
const boot_result_tags = [_][]const u8{TAG_BOOT_RESULT};
const boot_lines_tags = [_][]const u8{TAG_BOOT_LINES};
const boot_device_tags = [_][]const u8{TAG_BOOT_DEVICE};

/// withBootConfig returns an Image value with `config` attached as a tagged
/// control mount. The wire format is unchanged; the boot reads and removes the
/// mount before launch.
pub fn withBootConfig(a: std.mem.Allocator, image: Image, config: BootConfig) !Image {
    const has_space = config.scratch_bytes != 0 or config.high_scratch_bytes != 0;
    const has_entropy = config.entropy != 0;
    const has_cores = config.cores != 0;
    const has_result = config.result_phys != 0;
    const has_lines = config.line_phys != 0 and config.line_slots != 0;
    const region_n: usize = config.device_region_count;
    if (!has_space and !has_entropy and !has_cores and !has_result and !has_lines and region_n == 0) return image;
    const extra: usize = @as(usize, @intFromBool(has_space)) + @as(usize, @intFromBool(has_entropy)) + @as(usize, @intFromBool(has_cores)) + @as(usize, @intFromBool(has_result)) + @as(usize, @intFromBool(has_lines)) + region_n;
    const mounts = try a.alloc(Mount, image.mounts.len + extra);
    @memcpy(mounts[0..image.mounts.len], image.mounts);
    var at = image.mounts.len;
    if (has_space) {
        mounts[at] = .{
            .dst = config.scratch_bytes,
            .len = 1,
            .src = .{ .mem = .{ .phys = config.high_scratch_bytes } },
            .tags = &boot_config_tags,
        };
        at += 1;
    }
    if (has_entropy) {
        mounts[at] = .{
            .dst = config.entropy,
            .len = 0,
            .src = .{ .mem = .{ .phys = 0 } },
            .tags = &boot_entropy_tags,
        };
        at += 1;
    }
    if (has_cores) {
        mounts[at] = .{
            .dst = config.cores,
            .len = 0,
            .src = .{ .mem = .{ .phys = 0 } },
            .tags = &boot_cores_tags,
        };
        at += 1;
    }
    if (has_result) {
        mounts[at] = .{
            .dst = config.result_phys,
            .len = 0,
            .src = .{ .mem = .{ .phys = 0 } },
            .tags = &boot_result_tags,
        };
        at += 1;
    }
    if (has_lines) {
        mounts[at] = .{
            .dst = config.line_phys,
            .len = config.line_slots,
            .src = .{ .mem = .{ .phys = 0 } },
            .tags = &boot_lines_tags,
        };
        at += 1;
    }
    for (config.device_regions[0..region_n]) |region| {
        mounts[at] = .{
            .dst = region.start,
            .len = @intCast(region.len / page_bytes),
            .src = .{ .mem = .{ .phys = (@as(u64, region.from_device) << 32) | region.to_device } },
            .tags = &boot_device_tags,
        };
        at += 1;
    }
    return .{ .thread = image.thread, .mounts = mounts };
}

fn hasTag(m: Mount, tag: []const u8) bool {
    for (m.tags) |t| {
        if (std.mem.eql(u8, t, tag)) return true;
    }
    return false;
}

fn isBootConfigMount(m: Mount) bool {
    return hasTag(m, TAG_BOOT_CONFIG) or hasTag(m, TAG_BOOT_ENTROPY) or hasTag(m, TAG_BOOT_CORES) or hasTag(m, TAG_BOOT_RESULT) or hasTag(m, TAG_BOOT_LINES) or hasTag(m, TAG_BOOT_DEVICE);
}

fn mergeConfigMount(config: *BootConfig, m: Mount) void {
    if (hasTag(m, TAG_BOOT_CONFIG)) {
        switch (m.src) {
            .mem => |mem| {
                config.scratch_bytes = m.dst;
                config.high_scratch_bytes = mem.phys;
            },
            else => {},
        }
    } else if (hasTag(m, TAG_BOOT_ENTROPY)) {
        config.entropy = m.dst;
    } else if (hasTag(m, TAG_BOOT_CORES)) {
        config.cores = @intCast(m.dst);
    } else if (hasTag(m, TAG_BOOT_RESULT)) {
        config.result_phys = m.dst;
    } else if (hasTag(m, TAG_BOOT_LINES)) {
        config.line_phys = m.dst;
        config.line_slots = m.len;
    } else if (hasTag(m, TAG_BOOT_DEVICE)) {
        if (config.device_region_count >= max_device_regions) return;
        const lines_packed = switch (m.src) {
            .mem => |mem| mem.phys,
            else => 0,
        };
        config.device_regions[config.device_region_count] = .{
            .start = m.dst,
            .len = @as(u64, m.len) * page_bytes,
            .to_device = @truncate(lines_packed),
            .from_device = @truncate(lines_packed >> 32),
        };
        config.device_region_count += 1;
    }
}

/// bootConfigFromImage reads the BootConfig attached to an Image value.
pub fn bootConfigFromImage(image: Image) BootConfig {
    var config: BootConfig = .{};
    for (image.mounts) |m| {
        if (isBootConfigMount(m)) mergeConfigMount(&config, m);
    }
    return config;
}

/// TakenBootConfig is the result of removing BootConfig mounts from a mount
/// array: the decoded config and the new live length of the array.
pub const TakenBootConfig = struct {
    config: BootConfig = .{},
    mounts_len: usize,
};

/// takeBootConfig removes every boot-config control mount from `mounts` in
/// place and returns the merged config plus the reduced live length. The boot
/// calls this on the decoded plan before handing the image to the launcher.
pub fn takeBootConfig(mounts: []Mount) TakenBootConfig {
    var config: BootConfig = .{};
    var out: usize = 0;
    for (mounts, 0..) |m, i| {
        if (isBootConfigMount(m)) {
            mergeConfigMount(&config, m);
            continue;
        }
        if (out != i) mounts[out] = m;
        out += 1;
    }
    return .{ .config = config, .mounts_len = out };
}

/// handoff_va is where a usermode task's `Handoff` appears. It sits above
/// the task image, stack, and device regions and clear of the cap service's
/// fixed address.
pub const handoff_va: u64 = 0x5_0000_0000;

/// memory_va and compute_va are where the launcher places the capability
/// regions the `memory` and `compute` mounts declare: the remaining hardware
/// memory and one compute slice per core. They sit below `handoff_va`, clear of
/// the task image, stack, and device regions.
pub const memory_va: u64 = handoff_va - 0x10_0000;
pub const compute_va: u64 = handoff_va - 0x20_0000;
/// ptt_va is where the launcher places the bootstrap page-table pool run: the
/// ptnode capabilities the first process maps its own scratch from.
pub const ptt_va: u64 = handoff_va - 0x30_0000;
/// ptt_slots is the pool run's slot count: one page-table node capability per
/// level (0, 1, 2).
pub const ptt_slots: u32 = launch.ptt_slots;

/// default_ram is the RAM `createBootImage` asks QEMU for when none is given.
/// It must hold the boot image, the descriptor, the program, and the arena.
pub const default_ram: u64 = 256 << 20;

/// page_bytes is the page size every supported machine maps at.
pub const page_bytes: u64 = mach.Space.PAGE_BYTES;

/// max_cores bounds the harts a boot image may bring up. Every supported
/// machine caps at the same count, so one bound covers all of them.
pub const max_cores: u32 = mach.Mach.max_harts;

/// default_scratch is the arena size the freestanding boots carve after
/// `arena_start`: the RAM the launcher fills capability and fill mounts from
/// and the first process owns. It is fixed per boot image, so the host and the
/// guest agree without the image naming it.
pub const default_scratch: u64 = 64 << 20;

/// compute_slots is the compute region's capacity: one capability per core the
/// machine can bring up.
pub const compute_slots: u32 = max_cores;

/// memory_pages and compute_pages are the page counts the capability regions
/// occupy: enough pages for `launch.memory_slots` / `compute_slots` tokens.
pub const memory_pages: u32 = @intCast((launch.memory_slots * launch.cap_token_bytes + page_bytes - 1) / page_bytes);
pub const compute_pages: u32 = @intCast((compute_slots * launch.cap_token_bytes + page_bytes - 1) / page_bytes);

/// ptt_run_pages is the page count the bootstrap page-table pool run occupies:
/// enough for `ptt_slots` tokens plus the run header.
pub const ptt_run_pages: u32 = @intCast((launch.run_header_bytes + @as(u64, ptt_slots) * launch.cap_token_bytes + page_bytes - 1) / page_bytes);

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
            .arena_start = 0x0540_0000,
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

/// qemu_pc_split_min is the RAM size at which QEMU's `pc` machine starts
/// placing RAM above the 3..4 GiB PCI hole. Below it all RAM is contiguous
/// below 4 GiB; at or above it QEMU keeps 3 GiB below the hole and puts the
/// remainder starting at 4 GiB.
pub const qemu_pc_split_min: u64 = 0xe000_0000;

/// ramTop returns the highest guest physical address plus one that QEMU gives
/// the guest. On amd64 `pc`, RAM sizes between 3 and 3.5 GiB stay entirely
/// below the PCI hole; only `ram_bytes >= qemu_pc_split_min` splits at 3 GiB.
pub fn ramTop(arch: Arch, ram_bytes: u64) u64 {
    const cfg = archConfig(arch);
    if (arch == .amd64 and ram_bytes >= qemu_pc_split_min) {
        return cfg.ram_base + (4 << 30) + (ram_bytes - (3 << 30));
    }
    return cfg.ram_base + ram_bytes;
}

/// Options configures `createBootImage`.
pub const Options = struct {
    /// ram_bytes is QEMU's `-m`.
    ram_bytes: u64 = default_ram,
    /// serial is QEMU's `-serial` target. It defaults to `stdio`; a caller that
    /// wants the output in a file (to inspect a hang) names one.
    serial: ?[]const u8 = null,
    /// cores is QEMU's `-smp` count; the boot discovers how many harts the
    /// machine actually started.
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
    /// cores is QEMU's `-smp` count.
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
        // QEMU pc has a PCI hole between 3 and 4 GiB only once RAM exceeds
        // the 3.5 GiB ceiling below it; until then all RAM stays below 4 GiB.
        const ram_top: u64 = ramTop(options.arch, options.ram_bytes);
        const boot_cfg = bootConfigFromImage(image);
        const scratch_bytes: u64 = if (boot_cfg.scratch_bytes != 0) boot_cfg.scratch_bytes else default_scratch;
        const high_base: u64 = 4 << 30;
        if (cfg.arena_start < cfg.ram_base or cfg.arena_start + scratch_bytes > ram_top) return error.ProgramTooLarge;
        if (boot_cfg.high_scratch_bytes != 0 and
            (options.arch != .amd64 or options.ram_bytes < qemu_pc_split_min or high_base + boot_cfg.high_scratch_bytes > ram_top)) return error.ProgramTooLarge;
        for (image.mounts) |m| switch (m.src) {
            .seeded => |s| {
                const len = @as(u64, m.len) * page_bytes;
                if (s.data.len > len) return error.ProgramTooLarge;
                const end = s.phys + len;
                if (s.phys < cfg.ram_base or end > ram_top) return error.ProgramTooLarge;
                // The arena and the seeded hosts must not overlap.
                if (s.phys < cfg.arena_start + scratch_bytes and end > cfg.arena_start) return error.ProgramTooLarge;
                if (boot_cfg.high_scratch_bytes != 0 and s.phys < high_base + boot_cfg.high_scratch_bytes and end > high_base) return error.ProgramTooLarge;
            },
            else => {},
        };
        return .{
            .kernel = kernel,
            .image = image,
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
        var loader_i: usize = 0;
        for (self.image.mounts) |m| switch (m.src) {
            .seeded => |s| {
                const name = try std.fmt.allocPrint(a, "boot-image-{d}.bin", .{loader_i});
                try dir.writeFile(io, .{ .sub_path = name, .data = s.data });
                const path = try realPath(a, dir, io, name);
                const arg = try std.fmt.allocPrint(a, "loader,file={s},addr=0x{x},force-raw=on", .{ path, s.phys });
                try loader_args.append(a, arg);
                loader_i += 1;
            },
            else => {},
        };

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
        const native = switch (self.arch) {
            .amd64 => builtin.cpu.arch == .x86_64,
            .arm64 => builtin.cpu.arch == .aarch64,
            .riscv64 => builtin.cpu.arch == .riscv64,
        };
        const accelerated = native and kvmAvailable(io);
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
            .amd64 => if (accelerated) "host" else "max",
            .arm64 => if (accelerated) "host" else "cortex-a57",
            .riscv64 => if (accelerated) "host" else "rv64,zkr=on,d=on,f=on",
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

    /// planBlob serializes the image into the blob QEMU loads at `plan_addr`.
    /// The blob carries only the userspace layout; the boot supplies the
    /// machine facts itself.
    fn planBlob(self: BootImage, a: std.mem.Allocator) ![]u8 {
        return launch.encodeLayout(a, self.image);
    }
};

/// createBootImage is the one entry: it is `BootImage.create`.
pub fn createBootImage(kernel: []const u8, image: Image, options: Options) !BootImage {
    return BootImage.create(kernel, image, options);
}

/// userImage returns `image` with `cap_mem` and `cap_compute` mounts below
/// `handoff_va` and a `handoff` mount at `handoff_va`, with the initial
/// thread's boot-config register pointed at the latter. The boot fills the
/// `cap_mem` region with the remaining hardware memory, the `cap_compute`
/// region with one capability per core, and the `Handoff` with the console
/// and interrupt resources it owns, so a usermode program reaches them without
/// the caller naming any address (see `launch.handOffBoot`). The thread's
/// entry, stack, and other registers are preserved.
pub fn userImage(a: std.mem.Allocator, arch: Arch, image: Image, cfg_va: u64) !Image {
    const mounts = try a.alloc(Mount, image.mounts.len + 4);
    @memcpy(mounts[0..image.mounts.len], image.mounts);
    mounts[image.mounts.len] = .{ .dst = memory_va, .len = memory_pages, .src = .{ .cap_mem = .{ .max_len = launch.memory_slots } } };
    mounts[image.mounts.len + 1] = .{ .dst = compute_va, .len = compute_pages, .src = .{ .cap_compute = .{ .max_len = compute_slots } } };
    mounts[image.mounts.len + 2] = .{ .dst = ptt_va, .len = ptt_run_pages, .src = .{ .cap_ptt = .{ .max_len = ptt_slots } } };
    mounts[image.mounts.len + 3] = .{ .dst = cfg_va, .len = 0, .src = .handoff };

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
    return .{ .thread = thread, .mounts = mounts };
}

/// kvmAvailable reports whether the host exposes /dev/kvm to this process.
pub fn kvmAvailable(io: std.Io) bool {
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
