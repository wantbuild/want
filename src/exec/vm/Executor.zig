//! Executor is the vm executor: it boots guest VMs with QEMU, one per task,
//! for the guest architecture the op name selects. The machine-mode task and
//! result types (and the op names and environment) live in `mtasks.zig`; the
//! usermode task shapes live in `utasks.zig`. A usermode task is booted
//! directly as the dnu environment's first process: the executor folds its
//! `utasks.Mount`s and `UThread` into a `launch.Image`, and the boot's shutdown
//! hook frames the final thread on the serial console.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");
const qemu = @import("qemu");
const kvm = @import("kvm");
const cache_dir = @import("../cache_dir.zig");
const secrets_mod = @import("../secrets.zig");
const vhost_net = @import("vhost_net.zig");
const vhost_fs = @import("vhost_fs.zig");
const vhost_user = @import("vhost_user.zig");
const proc = @import("proc.zig");
const elf = @import("elf");
const boot = @import("dnu/boot");
const launch = @import("dnu/launch");
const svc = @import("dnu/svc");
const virtiofs = svc.virtiofs;
const http = svc.http;
const http_dev = @import("http.zig");
const overlay_mod = @import("fs.zig");
const boot_image = @import("boot_image");
const boot_image_amd64 = @import("boot_image_amd64");

/// vm_host_overhead is the QEMU process's non-guest memory (binary, device
/// models, TCG/KVM structures, the shared-memory object) counted against the
/// job budget alongside the guest RAM.
const vm_host_overhead: u64 = 128 << 20;

/// share_host_overhead is the host-side memory for serving one virtio-fs
/// share (the in-process backend and its buffers). Every share adds to the
/// VM's non-guest footprint.
const share_host_overhead: u64 = 32 << 20;

const VmBudget = struct { claim: sys.Cost, guest_mem: u64 };

/// vmBudget splits a VM job's budget into the claimed resources (guest RAM
/// plus the host overhead that backs it) and the guest's usable RAM. Charging
/// the overhead keeps parallel VMs from oversubscribing the host, and capping
/// it at half the claim keeps a small budget from starving the guest.
fn vmBudget(jc_budget: sys.Cost, shares: usize) VmBudget {
    const claim = sys.executorClaim(jc_budget);
    const overhead = @min(
        vm_host_overhead + @as(u64, @intCast(shares)) * share_host_overhead,
        claim.memory / 2,
    );
    return .{ .claim = claim, .guest_mem = claim.memory -| overhead };
}

/// ENV_QEMU names the directory holding the QEMU system emulators the vm
/// executor runs, overriding the PATH lookup. `want config` reports the value.
const ENV_QEMU = qemu.ENV_QEMU;

const utasks = @import("utasks.zig");
const AMD64UTask = utasks.AMD64UTask;
const RISCV64UTask = utasks.RISCV64UTask;
const ARM64UTask = utasks.ARM64UTask;
const LoadElfTask = utasks.LoadElfTask;
const LoadElfResult = utasks.LoadElfResult;

// The machine-mode task API lives in `mtasks.zig`; the usermode task shapes in
// `utasks.zig`. Alias them so the executor body reads unqualified. Unused
// aliases are harmless (Zig allows unused container-level declarations).
const mtasks = @import("mtasks.zig");
const ShmRegion = mtasks.ShmRegion;
const Device = mtasks.Device;
const DeviceMount = mtasks.DeviceMount;
const MachineTask = mtasks.MachineTask;
const FS = @import("root.zig").FS;
const OP_AMD64 = mtasks.OP_AMD64;
const OP_ARM64 = mtasks.OP_ARM64;
const OP_RISCV64 = mtasks.OP_RISCV64;
const OP_AMD64_U = utasks.OP_AMD64_U;
const OP_RISCV64_U = utasks.OP_RISCV64_U;
const OP_LOAD_ELF = utasks.OP_LOAD_ELF;
const VmResult = mtasks.VmResult;

/// Executor runs guest VMs with QEMU (https://www.qemu.org): one VM per Task,
/// for the guest architecture the op name selects. The executor stages the
/// task's Segments into the job's scratch dir, serves each virtio-fs share
/// from an in-process vhost-user-fs backend, starts the arch's QEMU system
/// emulator, streams the serial console, the guest's stdout/stderr, and QEMU's
/// own logs to the job logs, and captures the task's output device, if any,
/// once the guest stops.
pub const Executor = struct {
    state_dir: std.Io.Dir,
    /// qemu_path overrides the QEMU binary to run; null resolves the guest
    /// arch's `qemu-system-*` under the WANT_QEMU directory, then on PATH. An
    /// explicit binary also skips the /dev/kvm pre-check: the caller chose it,
    /// so it owns the host's suitability (tests use this hook for the path
    /// that cannot be run at all).
    qemu_path: ?[]const u8 = null,

    pub fn init(state_dir: std.Io.Dir) Executor {
        return .{ .state_dir = state_dir };
    }

    /// op_names is offered on Linux for every guest architecture. A full-machine
    /// or usermode guest that matches the host runs under KVM; the others run
    /// under QEMU's TCG emulation, so there is no host-arch gate.
    pub const op_names: []const []const u8 = if (builtin.os.tag == .linux)
        &.{ OP_AMD64, OP_ARM64, OP_RISCV64, OP_AMD64_U, OP_RISCV64_U, OP_LOAD_ELF }
    else
        &.{};

    /// ops writes all the supported operations to out
    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myccanon.SmallString)) !void {
        _ = io;
        _ = s;
        for (op_names) |name| {
            try out.append(try myccanon.SmallString.init(name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.Ctx, task: sys.Task) !sys.Result {
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{
                .{ "amd64", OP_AMD64, MachineTask },
                .{ "arm64", OP_ARM64, MachineTask },
                .{ "riscv64", OP_RISCV64, MachineTask },
                .{ "amd64_u", OP_AMD64_U, AMD64UTask },
                .{ "riscv64_u", OP_RISCV64_U, RISCV64UTask },
                .{ "loadELF", OP_LOAD_ELF, LoadElfTask },
            },
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .amd64 => |t| self.run(jc, alloc, .amd64, t),
            .arm64 => |t| self.run(jc, alloc, .arm64, t),
            .riscv64 => |t| self.run(jc, alloc, .riscv64, t),
            .amd64_u => |t| self.runUser(jc, alloc, .amd64, t),
            .riscv64_u => |t| self.runUser(jc, alloc, .riscv64, t),
            .loadELF => |t| self.loadElf(jc, alloc, t),
        };
    }

    /// runUser is the body of `vm.<arch>_u`: fold the task into a `launch.Image`,
    /// boot it, run it, and return the final `utasks.UOutcome`. The outcome is
    /// the ok branch when the task's `check` passes and the error branch
    /// otherwise.
    fn runUser(self: *Executor, jc: *sys.Ctx, alloc: std.mem.Allocator, arch: qemu.Arch, task: anytype) !sys.Result {
        const UThread = @TypeOf(task.thread);
        const outcome = self.runUserInner(jc, alloc, arch, task) catch |err| {
            std.log.err("vm.{s}: usermode task failed: {s}", .{ @tagName(arch), @errorName(err) });
            return err;
        };
        const value = try exec_root.task_marshaller.makeAnyValue(utasks.UOutcome(UThread), jc.io, jc.store.wo(), outcome);
        for (outcome.fs) |f| f.fs.deinit(alloc);
        if (checkPasses(task.check, @bitCast(outcome.thread.ret()))) return .{ .ok = .{ .value = value } };
        return .{ .err = value };
    }

    /// loadElf is the body of `vm.loadELF`: parse a static usermode ELF and
    /// return the `utasks.Mount` image that places its loadable segments.
    fn loadElf(self: *Executor, jc: *sys.Ctx, alloc: std.mem.Allocator, task: LoadElfTask) !sys.Result {
        _ = self;
        const bytes = try readFlat(jc.io, alloc, jc.store.ro(), task.elf);
        defer alloc.free(bytes);
        const result = try loadElfImage(alloc, bytes);
        defer {
            for (result.mounts) |m| alloc.free(m.src.bytes_ro);
            alloc.free(result.mounts);
        }
        const value = try exec_root.task_marshaller.makeAnyValue(LoadElfResult, jc.io, jc.store.wo(), result);
        return .{ .ok = .{ .value = value } };
    }

    /// runUserInner folds `task` into a `launch.Image`, boots it as the dnu
    /// environment's first process under QEMU, serves the task's devices from
    /// shared RAM, and reads the final thread (framed on the serial by the
    /// boot's shutdown hook) and captured filesystems back out.
    fn runUserInner(self: *Executor, jc: *sys.Ctx, alloc: std.mem.Allocator, arch: qemu.Arch, task: anytype) !utasks.UOutcome(@TypeOf(task.thread)) {
        const UThread = @TypeOf(task.thread);
        const io = jc.io;
        const ro = jc.store.ro();
        try task.validate();
        const boot_arch: boot.Arch = switch (arch) {
            .amd64 => .amd64,
            .riscv64 => .riscv64,
            else => return error.UnsupportedArch,
        };
        const boot_elf: []const u8 = switch (arch) {
            .amd64 => boot_image_amd64.elf,
            .riscv64 => boot_image.elf,
            else => return error.UnsupportedArch,
        };
        const job_dir = try jc.dir();
        const job_abs = try realDirPath(io, alloc, job_dir);
        const budget = sys.executorClaim(jc.budget);
        try jc.claim(budget);
        var guest_claimed = true;
        defer if (guest_claimed) jc.release(budget);
        const claimed: u64 = if (budget.memory == 0) boot.default_ram else budget.memory;
        const ram_bytes: u64 = std.mem.alignBackward(u64, claimed, 1 << 20);
        const cfg = boot.archConfig(boot_arch);
        const ram_base = cfg.ram_base;
        // QEMU pc's RAM is split by the 3..4 GiB PCI hole only once it exceeds
        // the 3.5 GiB ceiling below the hole; the second part begins at 4 GiB.
        const ram_top = boot.ramTop(boot_arch, ram_bytes);
        // QEMU's PVH boot writes its `hvm_start_info` at the top of RAM, so the
        // amd64 task image is placed below a margin.
        const reserve: u64 = if (boot_arch == .amd64) 4 << 20 else 0;

        // Back guest RAM with a memfd rather than a sparse file in the job
        // directory. The host and QEMU both map it shared, and keeping the
        // pages anonymous avoids filesystem allocation/writeback when a guest
        // compiler zeros large anonymous mappings.
        var ram_fd: ?std.posix.fd_t = null;
        var ram_file: ?std.Io.File = null;
        var ram_path: []const u8 = undefined;
        if (comptime builtin.os.tag == .linux) {
            const fd = std.posix.memfd_create("dnu-ram", 0) catch return error.MmapFailed;
            ram_fd = fd;
            if (linux.errno(linux.ftruncate(fd, @intCast(ram_bytes))) != .SUCCESS) return error.MmapFailed;
            ram_path = try std.fmt.allocPrint(alloc, "/proc/{d}/fd/{d}", .{ linux.getpid(), fd });
        } else {
            const ram_rel = "ram.bin";
            var f = try job_dir.createFile(io, ram_rel, .{ .truncate = true });
            try f.setLength(io, ram_bytes);
            ram_file = f;
            ram_path = try std.fs.path.join(alloc, &.{ job_abs, ram_rel });
        }
        defer {
            if (ram_fd) |fd| _ = linux.close(fd);
            if (ram_file) |f| f.close(io);
        }

        // The boot's shutdown hook writes the final thread to the serial
        // console; send it to a file we read back once the guest stops.
        const serial_rel = "serial.log";
        const serial_abs = try std.fs.path.join(alloc, &.{ job_abs, serial_rel });
        const serial_arg = try std.fmt.allocPrint(alloc, "file:{s}", .{serial_abs});

        // `image_blob` is the task image: the memory-mount bytes, loaded by
        // QEMU at the top of RAM. Each memory mount names its slice of it.
        var image_blob: std.ArrayListUnmanaged(u8) = .empty;
        defer image_blob.deinit(alloc);
        var mounts: std.ArrayListUnmanaged(launch.Mount) = .empty;
        defer mounts.deinit(alloc);
        const Patch = struct { slot: usize, off: u64, len: u64 };
        var patches: std.ArrayListUnmanaged(Patch) = .empty;
        defer patches.deinit(alloc);
        // Device regions live in shared RAM below the arena, where the host
        // serves them; `scenario_addr` names that now-unused gap.
        var dev_phys: u64 = cfg.scenario_addr;

        var overlays: std.ArrayListUnmanaged(overlay_mod.Overlay) = .empty;
        var upper_dirs: std.ArrayListUnmanaged(std.Io.Dir) = .empty;
        const Phys = struct { phys: u64 };
        var vfs_phys: std.ArrayListUnmanaged(Phys) = .empty;
        const HttpMount = struct { client: *sys.http.HTTPClient };
        var http_mounts: std.ArrayListUnmanaged(HttpMount) = .empty;
        defer http_mounts.deinit(alloc);
        var http_phys: std.ArrayListUnmanaged(Phys) = .empty;
        defer http_phys.deinit(alloc);

        for (task.mounts, 0..) |m, i| {
            const dst = m.dst.start();
            const prefix_len = m.dst.size();
            switch (m.src) {
                .undef => try mounts.append(alloc, .{ .dst = dst, .len = @intCast(prefix_len / boot.page_bytes), .src = .{ .fill = .{ .byte = 0 } } }),
                .memset => |fill| try mounts.append(alloc, .{ .dst = dst, .len = @intCast(prefix_len / boot.page_bytes), .src = .{ .fill = .{ .byte = fill } } }),
                .bytes_ro => |bytes| {
                    const off: u64 = @intCast(image_blob.items.len);
                    try image_blob.appendSlice(alloc, bytes);
                    if (prefix_len > bytes.len) try image_blob.appendNTimes(alloc, 0, @intCast(prefix_len - bytes.len));
                    try mounts.append(alloc, .{ .dst = dst, .len = @intCast(prefix_len / boot.page_bytes), .src = .{ .mem = .{ .phys = off } } });
                    try patches.append(alloc, .{ .slot = mounts.items.len - 1, .off = off, .len = prefix_len });
                },
                .file => |seg| {
                    const off: u64 = @intCast(image_blob.items.len);
                    try appendSegment(io, alloc, ro, &image_blob, seg);
                    if (image_blob.items.len < off + prefix_len) {
                        try image_blob.appendNTimes(alloc, 0, @intCast(off + prefix_len - image_blob.items.len));
                    }
                    try mounts.append(alloc, .{ .dst = dst, .len = @intCast(prefix_len / boot.page_bytes), .src = .{ .mem = .{ .phys = off } } });
                    try patches.append(alloc, .{ .slot = mounts.items.len - 1, .off = off, .len = prefix_len });
                },
                .virtiofs => |fs| {
                    const dir = switch (fs) {
                        .cache => |c| blk: {
                            // TODO: check that the requesting proc is authorized
                            // to use this cache. Cache tokens are currently
                            // unauthenticated and any task can mount one.
                            const port = jc.lookupPort(c.port) orelse return error.UnknownPort;
                            const name = switch (port) {
                                .cache => |n| n,
                                else => return error.InvalidCachePort,
                            };
                            break :blk try cache_dir.openCacheDir(io, self.state_dir, name);
                        },
                        else => blk: {
                            const name = try std.fmt.allocPrint(alloc, "fs-{d}", .{i});
                            break :blk try job_dir.createDirPathOpen(io, name, .{ .open_options = .{ .iterate = true } });
                        },
                    };
                    try upper_dirs.append(alloc, dir);
                    try overlays.append(alloc, try overlay_mod.Overlay.init(jc.allocator, io, ro, fsLower(fs), dir));
                    const len = virtiofs.Layout.total;
                    const pages: u32 = @intCast(std.mem.alignForward(u64, len, boot.page_bytes) / boot.page_bytes);
                    dev_phys = std.mem.alignForward(u64, dev_phys, boot.page_bytes);
                    const tag = try launch.virtiofsTag(alloc, @intCast(dev_phys));
                    const tags = try alloc.alloc([]const u8, 1);
                    tags[0] = tag;
                    try mounts.append(alloc, .{ .dst = dst, .len = pages, .src = .{ .dev_virtio = .{ .phys = @intCast(dev_phys), .pages = pages } }, .tags = tags });
                    try vfs_phys.append(alloc, .{ .phys = dev_phys });
                    dev_phys += std.mem.alignForward(u64, len, boot.page_bytes);
                },
                .port_http => |port| {
                    const cap = jc.lookupPort(port) orelse return error.UnknownPort;
                    const client = switch (cap) {
                        .http_client => |c| c,
                        else => return error.InvalidHttpPort,
                    };
                    try http_mounts.append(alloc, .{ .client = client });
                    const len = http.Layout.total;
                    dev_phys = std.mem.alignForward(u64, dev_phys, boot.page_bytes);
                    try mounts.append(alloc, .{ .dst = dst, .len = @intCast(len / boot.page_bytes), .src = .{ .mem = .{ .phys = dev_phys } } });
                    try http_phys.append(alloc, .{ .phys = dev_phys });
                    dev_phys += std.mem.alignForward(u64, len, boot.page_bytes);
                },
            }
        }

        // The device regions must stay in the gap below the boot's arena.
        if (dev_phys > cfg.arena_start) return error.ScenarioTooLarge;

        const image_bytes = std.mem.alignForward(u64, image_blob.items.len, 4096);
        const image_addr = ram_top - reserve - image_bytes;
        for (patches.items) |p| {
            const data = image_blob.items[@intCast(p.off)..][0..@intCast(p.len)];
            mounts.items[p.slot].src = .{ .seeded = .{ .phys = image_addr + p.off, .data = data } };
        }

        // Give an amd64 usermode task as much of the claimed RAM as the boot's
        // direct-map windows can reach, as the free run between arena_start and
        // the seeded task image (capped below QEMU pc's PCI hole at 3 GiB). A
        // hosted Linux compiler needs over 2 GiB for large debug builds, while
        // a small guest still gets all the room left below its image.
        const scratch_bytes: u64 = if (boot_arch == .amd64) blk: {
            const max_end: u64 = 3 << 30;
            const end = @min(image_addr, max_end);
            if (end <= cfg.arena_start) return error.ProgramTooLarge;
            break :blk end - cfg.arena_start;
        } else 0;
        // The RAM above QEMU's PCI hole is also usable, as a separate
        // contiguous arena starting at 4 GiB. Expose a whole 1 or 2 GiB run
        // below the seeded image; linuxemu detects the leading token and
        // routes its high allocations there.
        const high_scratch_bytes: u64 = if (boot_arch == .amd64 and ram_bytes >= boot.qemu_pc_split_min) blk: {
            const high_base: u64 = ram_base + (4 << 30);
            if (image_addr <= high_base) break :blk 0;
            const free_high = image_addr - high_base;
            if (free_high >= (2 << 30)) break :blk 2 << 30;
            if (free_high >= (1 << 30)) break :blk 1 << 30;
            break :blk 0;
        } else 0;

        // Give usermode tasks one virtual core per core in their CPU budget,
        // capped by the board's hart count; other architectures keep one.
        const guest_cores: u32 = if (boot_arch == .amd64) blk: {
            const cpu_budget = if (budget.cpu == 0) sys.cpu_per_core else budget.cpu;
            break :blk @intCast(std.math.clamp(cpu_budget / sys.cpu_per_core, 1, boot.max_cores));
        } else 1;

        // A native single-core amd64 usermode guest can boot directly under
        // KVM when QEMU was not explicitly forced. The KVM backend is amd64
        // only, so arm64/riscv64 guests (and non-x86-64 hosts) stay on QEMU;
        // multi-vCPU AP bring-up is not ported yet either.
        const kvm_arch: ?kvm.GuestArch = switch (boot_arch) {
            .amd64 => .amd64,
            .riscv64 => .riscv64,
            else => null,
        };
        const use_direct = self.qemu_path == null and guest_cores == 1 and
            (if (kvm_arch) |a| kvm.availableFor(io, a) else false);
        const result_phys: u64 = if (use_direct) ram_top - 4096 else 0;

        // Fold in the boot handoff: a usermode program reaches the resources
        // the boot owns through `launch.InitConfig`, and never names its
        // address.
        const base = launch.Image{
            .thread = std.mem.asBytes(&task.thread),
            .mounts = mounts.items,
        };
        var entropy_bytes: [8]u8 = undefined;
        std.Io.randomSecure(io, &entropy_bytes) catch {
            const ts = std.Io.Timestamp.now(io, .real);
            const ns: u96 = @bitCast(ts.nanoseconds);
            std.mem.writeInt(u64, &entropy_bytes, @truncate(ns), .little);
        };
        const configured = try boot.withBootConfig(alloc, base, .{
            .scratch_bytes = scratch_bytes,
            .high_scratch_bytes = high_scratch_bytes,
            .entropy = std.mem.readInt(u64, &entropy_bytes, .little),
            .cores = guest_cores,
            .result_phys = result_phys,
        });
        const user_image = try boot.userImage(alloc, boot_arch, configured, boot.handoff_va);
        const ram_handle: std.posix.fd_t = ram_fd orelse (ram_file orelse return error.MmapFailed).handle;
        const ram = std.posix.mmap(null, @intCast(ram_bytes), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, ram_handle, 0) catch return error.MmapFailed;
        defer std.posix.munmap(ram);

        // Serve the device regions in place, over the shared RAM.
        var vfs_list: std.ArrayListUnmanaged(overlay_mod.Vfs) = .empty;
        for (overlays.items) |*ovl| try vfs_list.append(alloc, try overlay_mod.Vfs.init(jc.allocator, ovl));
        var servers: std.ArrayListUnmanaged(virtiofs.Server) = .empty;
        defer servers.deinit(alloc);
        for (vfs_list.items, vfs_phys.items) |*v, vp| {
            const region = ram[@intCast(vp.phys - ram_base)..][0..virtiofs.Layout.total];
            try servers.append(alloc, try virtiofs.Server.initInRam(v.service(), virtiofs.Layout.ring(region), virtiofs.Layout.num, ram, ram_base));
        }
        var http_services: std.ArrayListUnmanaged(http_dev.HttpService) = .empty;
        defer {
            for (http_services.items) |*hs| hs.deinit();
            http_services.deinit(alloc);
        }
        for (http_mounts.items) |hm| try http_services.append(alloc, http_dev.HttpService.init(jc, hm.client));
        var http_servers: std.ArrayListUnmanaged(http.Server) = .empty;
        defer {
            for (http_servers.items) |*srv| srv.deinit();
            http_servers.deinit(alloc);
        }
        for (http_services.items, http_phys.items) |*hs, hp| {
            const region = ram[@intCast(hp.phys - ram_base)..][0..http.Layout.total];
            try http_servers.append(alloc, try http.Server.initInRam(alloc, hs.service(), region));
        }

        var group: std.Io.Group = .init;
        // Await on the way out too: an early return (e.g. a bad result) must
        // stop the fs/http server tasks before their backing state is freed by
        // the defers below, or they can touch freed memory.
        defer {
            group.cancel(io);
            group.await(io) catch {};
        }
        for (servers.items) |*srv| group.async(io, serveUsermodeFs, .{ io, srv });
        for (http_servers.items) |*srv| group.async(io, http_dev.serveHttp, .{ io, srv });

        var final: UThread = .{};
        if (use_direct) {
            // Prepare the guest RAM in the parent, then fork a child that
            // creates the VM in its own address space (KVM rejects a VM created
            // in another process's mm). The child shares the RAM mapping the
            // parent serves device regions from, only issues raw KVM ioctls,
            // and writes the serial stream to serial.log. Its process group is
            // the job's cancellation handle.
            var mem = try kvm.Memory.init(ram, ram_bytes);
            const entry = try mem.loadElf(alloc, boot_elf, true);
            const plan = try launch.encodeLayout(alloc, user_image);
            defer alloc.free(plan);
            try mem.writePhys(cfg.plan_addr, plan);
            for (user_image.mounts) |m| switch (m.src) {
                .seeded => |s| try mem.writePhys(s.phys, s.data),
                else => {},
            };

            var serial_file = try job_dir.createFile(io, serial_rel, .{ .truncate = true });
            const child_ctx = KvmChildCtx{
                .ram = ram,
                .ram_bytes = ram_bytes,
                .entry = entry,
                .serial_fd = serial_file.handle,
            };
            const child = proc.spawnFork(io, &child_ctx, kvmChildMain) catch |err| {
                serial_file.close(io);
                return err;
            };
            serial_file.close(io);
            jc.kill_pgid().store(child.pid, .seq_cst);
            defer jc.kill_pgid().store(0, .seq_cst);
            const term = try child.wait(io);
            group.cancel(io);
            group.await(io) catch {};
            var found = false;
            if (result_phys != 0) {
                if (mem.readPhys(result_phys, 4096)) |wire| {
                    found = findResult(UThread, wire, &final);
                } else |_| {}
            }
            if (!found) {
                const wire = job_dir.readFileAlloc(io, serial_rel, alloc, .unlimited) catch |err| switch (err) {
                    error.FileNotFound => return error.BadResult,
                    else => return err,
                };
                defer alloc.free(wire);
                if (!findResult(UThread, wire, &final)) return error.BadResult;
            }
            _ = term;
        } else {
            const image = try boot.createBootImage(boot_elf, user_image, .{
                .arch = boot_arch,
                .ram_bytes = ram_bytes,
                .shared_ram = ram_path,
                .serial = serial_arg,
                .cores = guest_cores,
            });
            const qemu_bin = try qemu.resolveBinary(alloc, io, arch, self.qemu_path);
            const argv = try image.qemuArgs(alloc, job_dir, io, qemu_bin);
            const vmm_log = jc.openLog(sys.logName("vmm")).file_writer.file;
            const child = proc.spawnChild(io, alloc, argv, vmm_log, vmm_log) catch |err| switch (err) {
                error.FileNotFound => return error.QemuNotFound,
                else => return err,
            };
            jc.kill_pgid().store(child.pid, .seq_cst);
            defer jc.kill_pgid().store(0, .seq_cst);

            const term = try child.wait(io);
            group.cancel(io);
            group.await(io) catch {};

            // The boot's shutdown hook framed the final thread on the serial file.
            const wire = job_dir.readFileAlloc(io, serial_rel, alloc, .unlimited) catch |err| switch (err) {
                error.FileNotFound => return error.BadResult,
                else => return err,
            };
            defer alloc.free(wire);
            if (!findResult(UThread, wire, &final)) return error.BadResult;
            _ = term;
        }

        // The guest is gone, so return its budget before capturing the output:
        // the import is host scratch that can exceed the reserve
        // executorClaim leaves under the job budget, and should run under the
        // whole job budget, as the container import does.
        jc.release(budget);
        guest_claimed = false;

        // Capture the filesystems the task asked for.
        var fs_out: std.ArrayListUnmanaged(utasks.UOutcome(UThread).FSOutcome) = .empty;
        for (task.collect_fs) |idx| {
            if (idx >= task.mounts.len) return error.CollectIndexOOB;
            const m = task.mounts[idx];
            if (m.src != .virtiofs) return error.CollectNotFS;
            const name = try std.fmt.allocPrint(alloc, "fs-{d}", .{idx});
            const abs = try std.fs.path.join(alloc, &.{ job_abs, name });
            try fs_out.append(alloc, .{ .index = idx, .fs = try wantfs.importPath(io, alloc, jc.store.wo(), abs) });
        }
        for (vfs_list.items) |*v| v.deinit();
        for (overlays.items) |*ovl| ovl.deinit();
        for (upper_dirs.items) |dir| dir.close(io);

        return .{ .thread = final, .fs = fs_out.items };
    }

    fn run(self: *Executor, jc: *sys.Ctx, alloc: std.mem.Allocator, arch: qemu.Arch, task: MachineTask) !sys.Result {
        const io = jc.io;
        const ro = jc.store.ro();
        // The job's scratch dir is set up lazily; blocks until ready.
        const job_dir = try jc.dir();

        // Claim a slice of the job's budget for the guest; the rest stays
        // available for this executor's own Ctx.allocator scratch. The guest's
        // RAM and cores come from the task's budget after carving out the host
        // overhead that backs the VM and its shares: sizing is the caller's
        // policy (see build.downloadBudget / build.buildBudget), not the
        // executor's.
        var share_count: usize = 0;
        for (task.devices) |d| {
            if (d.backend == .virtiofs) share_count += 1;
        }
        const vmb = vmBudget(jc.budget, share_count);
        const budget = vmb.claim;
        const guest_mem = vmb.guest_mem;
        try jc.claim(budget);
        var guest_claimed = true;
        defer if (guest_claimed) jc.release(budget);

        // Validate the task's output selection before staging anything, so a
        // malformed task fails the same way on every host (and never boots).
        try validateOutputs(task);

        // Inputs are staged into the job dir as plain files and dirs: QEMU
        // opens paths, and the Segments are content addressed, so the staged
        // bytes are exactly the task's inputs. They are removed when the task
        // ends: a block image can far exceed the rest of the job dir in size.
        var staged: std.ArrayList(Staged) = .empty;
        defer cleanupStaged(io, alloc, job_dir, staged.items);

        // Secrets mounts are materialized into their own staging dirs (on a
        // host tmpfs where available), not the job dir; each is removed when
        // the run ends.
        var staged_secrets: std.ArrayList(secrets_mod.StagedSecrets) = .empty;
        defer {
            for (staged_secrets.items) |s| secrets_mod.cleanup(io, s);
            staged_secrets.deinit(alloc);
        }

        try stageFile(jc, alloc, ro, task.kernel, job_dir, "kernel");
        try staged.append(alloc, .{ .name = "kernel" });

        var initrd: ?[]const u8 = null;
        if (task.initrd) |seg| {
            try stageFile(jc, alloc, ro, seg, job_dir, "initrd");
            try staged.append(alloc, .{ .name = "initrd" });
            initrd = "initrd";
        }

        // Absolute paths: the child inherits want's working directory, not
        // the job dir, so relative names would resolve somewhere else. Share
        // paths in particular may point outside the job dir (a cache volume),
        // so they are absolute from here on.
        const job_abs = try realDirPath(io, alloc, job_dir);

        // The vhost-user backends (fs and net) listen on AF_UNIX sockets under
        // this directory before QEMU starts. Prefer the job's scratch dir,
        // removed with the rest of the job when the run ends; see openSockDir
        // for the path-length fallback.
        var sock_threads: std.ArrayList(std.Thread) = .empty;
        var sock_listeners: std.ArrayList(i32) = .empty;
        var sock_stops: std.ArrayList(i32) = .empty;
        var sock_dir: ?[]const u8 = null;
        defer {
            for (sock_stops.items) |fd| vhost_user.wake(fd);
            for (sock_threads.items) |th| th.join();
            for (sock_stops.items) |fd| _ = linux.close(fd);
            for (sock_listeners.items) |fd| _ = linux.close(fd);
            if (sock_dir) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
        }
        sock_dir = try openSockDir(io, alloc, job_abs);

        // The kernel serial console writes to log/console, so boot and panic
        // output does not interleave with the VMM's. Opening the vmm log
        // creates the log directory before QEMU does.
        _ = jc.openLog(sys.logName("vmm"));
        const console_path = try std.fs.path.join(alloc, &.{ job_abs, "log/console" });
        // QEMU's QMP monitor classifies a stop: a guest shutdown is the success
        // signal, a reset or panic a failure. It is shorter than the longest
        // vhost-user socket name, so openSockDir's length check covers it too.
        const qmp_path = try std.fmt.allocPrint(alloc, "{s}/qmp.sock", .{sock_dir.?});

        // QEMU's own stdout and stderr are the task's chosen sinks. `.log`
        // names a job log, `.discard` drops the stream, and `.port` forwards
        // it over an inherited socket pair the executor pumps.
        var qemu_stdout = try resolveLogSink(jc, io, task.qemu_stdout);
        defer qemu_stdout.deinit(io);
        var qemu_stderr = try resolveLogSink(jc, io, task.qemu_stderr);
        defer qemu_stderr.deinit(io);
        var qemu_pumps: std.ArrayList(std.Thread) = .empty;
        defer for (qemu_pumps.items) |th| th.join();
        if (qemu_stdout.pump) |p| try qemu_pumps.append(alloc, try std.Thread.spawn(.{}, pumpFdToWriter, .{ p.fd, p.writer.? }));
        if (qemu_stderr.pump) |p| try qemu_pumps.append(alloc, try std.Thread.spawn(.{}, pumpFdToWriter, .{ p.fd, p.writer.? }));

        // Partition the device list: any number of virtio-fs shares (served by
        // one vhost-user-fs backend whose mount table routes every guest path
        // to its share), any number of block devices, and any number of
        // network interfaces. A device's index is its identity: staged files
        // and output selection are both keyed by it.
        var fs_mounts: std.ArrayList(vhost_fs.Mount) = .empty;
        const BlockEntry = struct { index: usize, dev: Device.Block };
        var block_devs: std.ArrayList(BlockEntry) = .empty;
        var net_devs: std.ArrayList(Device.Network) = .empty;
        const CharEntry = struct {
            dev: qemu.CharDevice,
            pump: ?Pump = null,
            qemu_fd: i32 = -1,
            pump_started: bool = false,
        };
        var chardevs: std.ArrayList(CharEntry) = .empty;
        defer for (chardevs.items) |*c| {
            if (c.qemu_fd >= 0) _ = linux.close(c.qemu_fd);
            if (c.pump) |p| {
                if (!c.pump_started) _ = linux.close(p.fd);
                if (p.stop_fd >= 0) _ = linux.close(p.stop_fd);
            }
        };
        for (task.devices, 0..) |d, i| switch (d.backend) {
            .virtiofs => |v| try appendVirtioFs(jc, alloc, io, ro, self, job_dir, job_abs, i, v, &fs_mounts, &staged, &staged_secrets),
            .block => |b| try block_devs.append(alloc, .{ .index = i, .dev = b }),
            .net => |n| try net_devs.append(alloc, n),
            .shm => return error.ShmNotSupported,
            .chardev => |cd| {
                try validateCharDeviceName(cd.name);
                for (chardevs.items) |existing| {
                    if (std.mem.eql(u8, existing.dev.name, cd.name)) return error.DuplicateCharDeviceName;
                }
                const name = try alloc.dupe(u8, cd.name);
                switch (cd.backend) {
                    .discard => try chardevs.append(alloc, .{ .dev = .{ .name = name, .backend = .null_device } }),
                    .log => |log_name| {
                        try validateLogName(log_name);
                        const ln = myccanon.SmallString.init(log_name) catch return error.InvalidLogName;
                        _ = jc.openLog(ln);
                        const path = try std.fs.path.join(alloc, &.{ job_abs, "log", log_name });
                        try chardevs.append(alloc, .{ .dev = .{ .name = name, .backend = .{ .file = path } } });
                    },
                    .port => |token| {
                        const port = jc.lookupPort(token) orelse return error.UnknownPort;
                        const pair = try makeSocketpair();
                        clearCloexec(pair[0]);
                        const pump: Pump = switch (port) {
                            .bytes_in => |reader| blk: {
                                if (maybeFileOfReader(reader)) |file| {
                                    const stop_fd = vhost_user.makeWakeFd() catch |err| {
                                        _ = linux.close(pair[0]);
                                        _ = linux.close(pair[1]);
                                        return err;
                                    };
                                    break :blk .{ .fd = pair[1], .reader_fd = @intCast(file.handle), .stop_fd = stop_fd };
                                }
                                break :blk .{ .fd = pair[1], .reader = reader };
                            },
                            .bytes_out => |writer| .{ .fd = pair[1], .writer = writer },
                            else => {
                                _ = linux.close(pair[0]);
                                _ = linux.close(pair[1]);
                                return error.InvalidCharDevicePort;
                            },
                        };
                        chardevs.append(alloc, .{
                            .dev = .{ .name = name, .backend = .{ .fd = pair[0] } },
                            .pump = pump,
                            .qemu_fd = pair[0],
                        }) catch |err| {
                            _ = linux.close(pair[0]);
                            _ = linux.close(pair[1]);
                            return err;
                        };
                    },
                }
            },
        };

        // Every virtio-fs share is served by one in-process vhost-user-fs
        // backend, so the guest mounts a single `root` tag and the backend
        // routes each path to the share mounted there.
        var shares: std.ArrayList(qemu.Share) = .empty;
        if (fs_mounts.items.len > 0) {
            const sock_path = try std.fmt.allocPrint(alloc, "{s}/fs.sock", .{sock_dir.?});
            const listen_fd = try vhost_user.listenUnix(sock_path);
            try sock_listeners.append(alloc, listen_fd);
            const stop_fd = try vhost_user.makeWakeFd();
            try sock_stops.append(alloc, stop_fd);
            const fs_cfg = vhost_fs.Config{ .mounts = fs_mounts.items, .ro = ro, .tag = "root" };
            const th = try std.Thread.spawn(.{}, serveFs, .{ jc.allocator, io, listen_fd, fs_cfg, stop_fd });
            try sock_threads.append(alloc, th);
            try shares.append(alloc, .{
                .path = "",
                .socket = sock_path,
                .tag = "root",
                .num_request_queues = @intCast(vhost_fs.request_queue_count),
            });
        }

        // Block devices, staged in order; the guest sees them in task order as
        // vda, vdb, ... A staged entry is named by the device's index so output
        // selection can find it.
        var block_names: std.ArrayList([]const u8) = .empty;
        for (block_devs.items) |entry| {
            const name = try std.fmt.allocPrint(alloc, "blk-{d}", .{entry.index});
            switch (entry.dev.backend) {
                .snapshot_raw => |seg| try stageFile(jc, alloc, ro, seg, job_dir, name),
                .snapshot_qcow2 => |seg| try stageFile(jc, alloc, ro, seg, job_dir, name),
                // An empty disk starts sparse; its holes cost nothing.
                .scratch => |size| try createSparse(io, job_dir, name, size),
                // A copy-on-write disk reads a stored image and writes into a
                // fresh local copy; guest writes never touch the stored bytes.
                .cow => |c| try stageFile(jc, alloc, ro, c.read, job_dir, name),
            }
            try staged.append(alloc, .{ .name = name });
            try block_names.append(alloc, name);
        }

        // The guest's ceilings come from the claimed slice: guest RAM maps to
        // the memory claim and the CPU bandwidth to the vCPU count. Zero means
        // no ceiling was set, so QEMU's defaults stand.
        const cpus: u64 = if (budget.cpu == 0) 0 else @max(@as(u64, 1), budget.cpu / sys.cpu_per_core);

        var block_specs: std.ArrayList(qemu.Block) = .empty;
        for (block_names.items, block_devs.items) |name, entry| {
            const backend = entry.dev.backend;
            const format: qemu.Format = switch (backend) {
                .snapshot_qcow2, .cow => .qcow2,
                else => .raw,
            };
            // Snapshot inputs are read-only; scratch and CoW disks are writable.
            const read_only = switch (backend) {
                .snapshot_raw, .snapshot_qcow2 => true,
                else => false,
            };
            try block_specs.append(alloc, .{ .name = name, .read_only = read_only, .format = format });
        }

        // Network interfaces: one vhost-user-net backend per device. The
        // backend listens on a socket under the run dir before QEMU starts,
        // and QEMU connects to it as a virtio-net frontend. The guest sees
        // the fixed addressing the userspace stack (usnet) expects: guest
        // 10.0.2.15, gateway 10.0.2.2.
        var net_socks: std.ArrayList([]const u8) = .empty;
        for (net_devs.items) |n| {
            if (n.name.len == 0) return error.InvalidInterfaceName;
            if (std.meta.activeTag(n.backend) == .loopback) {
                // Loopback is internal to the guest: no host device is attached;
                // the guest brings its own `lo` interface up.
                if (!std.mem.eql(u8, n.name, "lo")) return error.LoopbackNameMismatch;
                continue;
            }
            var forward = false;
            var log_fd: i32 = -1;
            switch (n.backend) {
                .loopback => unreachable,
                .private => {},
                .internet => |token| {
                    const port = jc.lookupPort(token) orelse return error.UnknownPort;
                    switch (port) {
                        .internet => {},
                        else => return error.InvalidInternetPort,
                    }
                    forward = true;
                },
                .log => |token| {
                    const port = jc.lookupPort(token) orelse return error.UnknownPort;
                    log_fd = switch (port) {
                        .bytes_out => |w| @intCast(fileOfWriter(w).handle),
                        else => return error.InvalidLogPort,
                    };
                },
            }
            const sock_path = try std.fmt.allocPrint(alloc, "{s}/net-{d}.sock", .{ sock_dir.?, net_socks.items.len });
            const listen_fd = try vhost_user.listenUnix(sock_path);
            try sock_listeners.append(alloc, listen_fd);
            const stop_fd = try vhost_user.makeWakeFd();
            try sock_stops.append(alloc, stop_fd);
            const net_cfg = vhost_net.Config{
                .ip = .{ 10, 0, 2, 15 },
                .peer = .{ 10, 0, 2, 2 },
                .log_fd = log_fd,
                .forward = forward,
            };
            const th = try std.Thread.spawn(.{}, serveNet, .{ jc.allocator, listen_fd, net_cfg, stop_fd });
            try sock_threads.append(alloc, th);
            try net_socks.append(alloc, sock_path);
        }

        var qemu_chardevs: std.ArrayList(qemu.CharDevice) = .empty;
        for (chardevs.items) |c| try qemu_chardevs.append(alloc, c.dev);

        // Resolve QEMU now that the task is known to be well-formed. A
        // malformed task (a tree handed in as a file, two outputs, ...) must
        // fail as such on every host, whether or not a QEMU exists: the
        // host's missing VMM cannot mask a task bug. The binary is resolved
        // before the fork so a missing one fails as QemuNotFound without
        // leaving a child unreaped.
        const command = try qemu.command(alloc, io, .{
            .arch = arch,
            .explicit_path = self.qemu_path,
            .job_dir = job_abs,
            .kernel = "kernel",
            .initrd = initrd,
            .blocks = block_specs.items,
            .shares = shares.items,
            .nets = net_socks.items,
            .chardevs = qemu_chardevs.items,
            .console_path = console_path,
            .qmp_socket = qmp_path,
            .kargs = task.kargs,
            .memory_bytes = guest_mem,
            .cpus = cpus,
        });

        // The child leads a fresh process group, so the job's cancellation path
        // (kill_pgid below) kills the VM and everything QEMU spawned. QEMU's
        // stdout and stderr go to the sinks resolved above; the guest's serial
        // console goes to its own log.
        const child = proc.spawnChild(io, alloc, command.argv, qemu_stdout.file, qemu_stderr.file) catch |err| switch (err) {
            // The binary resolved above, but it can disappear (or stop being
            // executable) before the fork.
            error.FileNotFound => return error.QemuNotFound,
            else => return err,
        };

        // The child inherited its copies of the log files and character-device
        // fds; the parent only needs the socket ends for the port pumps, which
        // the pumps own.
        qemu_stdout.closeParent(io);
        qemu_stderr.closeParent(io);
        for (chardevs.items) |*c| {
            if (c.qemu_fd >= 0) {
                _ = linux.close(c.qemu_fd);
                c.qemu_fd = -1;
            }
        }
        var char_threads: std.ArrayList(std.Thread) = .empty;
        defer for (char_threads.items) |th| th.join();
        defer for (chardevs.items) |c| {
            if (c.pump) |p| {
                if (p.stop_fd >= 0) vhost_user.wake(p.stop_fd);
            }
        };
        for (chardevs.items) |*c| {
            if (c.pump) |p| {
                try char_threads.ensureUnusedCapacity(alloc, 1);
                const th = if (p.writer) |w|
                    try std.Thread.spawn(.{}, pumpFdToWriter, .{ p.fd, w })
                else if (p.reader_fd >= 0)
                    try std.Thread.spawn(.{}, pumpFileReaderToFd, .{ p.reader_fd, p.fd, p.stop_fd })
                else if (p.reader) |r|
                    try std.Thread.spawn(.{}, pumpReaderToFd, .{ r, p.fd })
                else
                    unreachable;
                c.pump_started = true;
                char_threads.appendAssumeCapacity(th);
            }
        }

        // Register the VM's process group so cancellation (a cancelled job,
        // or the CLI's signal handler) can kill it. The wait is an async
        // child wait (a zio/io_uring waitid): it does not block the runtime
        // thread, and it is a cancellation point, so a cancelled job
        // interrupts it after killContainer has killed QEMU's group.
        jc.kill_pgid().store(child.pid, .seq_cst);
        // Watch QEMU's QMP monitor so a guest shutdown (success) can be told
        // from a reset or panic (failure). The watcher stops QEMU once it has
        // an answer, which releases the wait below.
        var qmp_outcome = std.atomic.Value(u8).init(@backingInt(qemu.qmp.Outcome.unknown));
        const qmp_thread = try std.Thread.spawn(.{}, qmpWatch, .{ qmp_path, &qmp_outcome, child.pid });
        defer qmp_thread.join();

        const term = child.wait(io) catch |err| {
            jc.kill_pgid().store(0, .seq_cst);
            return err;
        };
        jc.kill_pgid().store(0, .seq_cst);

        // A guest shutdown is the only success. A status of 0 without that
        // event means QEMU stopped for some other reason, so it fails too.
        const outcome: qemu.qmp.Outcome = @fromBackingInt(@intCast(qmp_outcome.load(.acquire)));
        const exit_code: u8 = if (outcome == .success) 0 else switch (term) {
            .exited => |code| if (code == 0) 1 else code,
            .signal => 255,
            else => return error.UnexpectedExit,
        };

        // Only a clean stop is a result. Any other status is an application
        // failure carrying the VMM's status: the VMM or the host failed, so
        // the failure is never cached. A failed run produces no output, the
        // staged devices go away with the job.
        if (exit_code != 0) {
            // warn, not err: a non-zero status is a legitimate failure value
            // this path returns on purpose (e.g. the bogus-kernel test), so it
            // must not trip the test harness's error-log accounting.
            std.log.warn("vm.{s}: QEMU exited with status {d} (see this job's vmm log for its output)", .{ @tagName(arch), exit_code });
            return .{ .err = try exec_root.task_marshaller.makeAnyValue(u8, io, jc.store.wo(), exit_code) };
        }

        // The guest is gone, so return its budget before capturing the output:
        // the import is host scratch that can exceed the reserve
        // executorClaim leaves under the job budget, and should run under the
        // whole job budget, as the container import does.
        jc.release(budget);
        guest_claimed = false;

        // Capture the devices the task named as outputs, in order. A block
        // output is a disk image (flat file); a virtio-fs output is the share
        // directory (tree).
        const wo = jc.store.wo();
        var captured: std.ArrayList(VmResult.Output) = .empty;
        errdefer for (captured.items) |o| switch (o) {
            .block, .virtiofs => |seg| seg.deinit(alloc),
        };
        for (task.outputs) |sel| {
            const seg = switch (task.devices[sel.index].backend) {
                .block => |b| blk: {
                    switch (b.backend) {
                        .scratch, .cow => {},
                        .snapshot_raw, .snapshot_qcow2 => return error.OutputNotWritable,
                    }
                    const name = try std.fmt.allocPrint(alloc, "blk-{d}", .{sel.index});
                    break :blk VmResult.Output{ .block = try importStaged(io, alloc, wo, job_abs, name) };
                },
                .virtiofs => |v| blk: {
                    if (!fsWritable(v.fs)) return error.OutputNotWritable;
                    const name = try std.fmt.allocPrint(alloc, "fs-{d}", .{sel.index});
                    break :blk VmResult.Output{ .virtiofs = try importStaged(io, alloc, wo, job_abs, name) };
                },
                else => return error.OutputNotWritable,
            };
            try captured.append(alloc, seg);
        }

        const result = VmResult{ .exit_code = exit_code, .outputs = captured.items };
        const value = try exec_root.task_marshaller.makeAnyValue(VmResult, io, wo, result);
        // The output Segment's paths were only needed to marshal the result.
        for (captured.items) |o| switch (o) {
            .block, .virtiofs => |seg| seg.deinit(alloc),
        };
        return .{ .ok = .{ .value = value } };
    }
};

/// KvmChildCtx is what the forked direct-KVM child needs: the prepared guest
/// RAM, the boot entry, and the serial log fd. It must stay allocation-free
/// inside the child.
const KvmChildCtx = struct {
    ram: []align(4096) u8,
    ram_bytes: u64,
    entry: u64,
    serial_fd: linux.fd_t,
};

/// kvmChildMain is the forked KVM child's entry. It opens /dev/kvm with raw
/// syscalls, builds the VM in the child's mm, boots the guest, and exits 0 on
/// poweroff. No allocation or std.Io may be used here.
fn kvmChildMain(ctx: *const KvmChildCtx) u8 {
    const rc = linux.open("/dev/kvm", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return 11;
    const kvm_fd: linux.fd_t = @intCast(rc);
    var kvm_boot = kvm.Boot.initWithFd(std.heap.page_allocator, kvm_fd, ctx.ram, ctx.ram_bytes, .{ .cores = 1 }) catch return 12;
    kvm_boot.start(ctx.entry) catch return 13;
    const result = kvm_boot.runFd(ctx.serial_fd) catch return 14;
    if (!result.powered_off) return 15;
    return 0;
}

/// findResult scans `wire` for the boot's framed final thread and, on the first
/// valid frame, copies the `mach.Thread` bytes into `out`.
fn findResult(comptime T: type, wire: []const u8, out: *T) bool {
    if (wire.len < 8) return false;
    var i: usize = 0;
    while (i + 8 <= wire.len) : (i += 1) {
        if (std.mem.readInt(u32, wire[i..][0..4], .little) != launch.result_magic) continue;
        const len = std.mem.readInt(u32, wire[i + 4 ..][0..4], .little);
        if (len != @sizeOf(T)) return false;
        if (i + 8 + len > wire.len) return false;
        @memcpy(std.mem.asBytes(out), wire[i + 8 ..][0..len]);
        return true;
    }
    return false;
}

/// checkPasses applies a task's `utasks.Check` to the guest's exit code.
fn checkPasses(check: utasks.Check, exit_code: i64) bool {
    return switch (check) {
        .none => true,
        .exitcode_in => |list| for (list) |c| {
            if (@as(i64, c) == exit_code) return true;
        } else false,
    };
}

/// appendSegment appends the bytes of a flat single-file Segment to `out`,
/// rejecting a tree where a file was expected.
fn appendSegment(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, out: *std.ArrayListUnmanaged(u8), seg: wantfs.Segment) !void {
    var it = try wantfs.Iter.init(io, alloc, ro, seg, .{});
    defer it.deinit();
    const first = (try it.next(io)) orelse return error.MissingInfoEntry;
    if (first.key.path.len != 0) return error.NotAFile;
    const buf = try alloc.alloc(u8, stores.MAX_BLOB_SIZE);
    defer alloc.free(buf);
    while (try it.next(io)) |entry| {
        const ext = switch (entry.value) {
            .extent => |e| e,
            .info => return error.UnexpectedInfoEntry,
        };
        const n = try ro.get(io, ext.ref, buf[0..ext.len]);
        try out.appendSlice(alloc, buf[0..n]);
    }
}

/// readFlat reads a flat single-file Segment into a fresh slice owned by `alloc`.
fn readFlat(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, seg: wantfs.Segment) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendSegment(io, alloc, ro, &out, seg);
    return out.toOwnedSlice(alloc);
}

/// page_bytes is the granularity an ELF segment is page-aligned to.
const page_bytes: u64 = 4096;

/// loadElfImage parses a static ELF for any architecture and returns the entry
/// point plus the `utasks.Mount`s that place its PT_LOAD spans. Each span is
/// zero-filled first, so a segment's page head and its BSS are correct; the file
/// bytes are copied in at the segment's virtual address.
///
/// A `MemPrefix` names a power-of-two region at an address aligned to that size,
/// while segments are only page-aligned. Rounding each segment up to its own
/// power of two can therefore make neighbouring segments overlap (a segment
/// ending mid-page rounds into the page the next segment starts in), which the
/// boot rejects with `PageAlreadyMapped`. The covered pages are merged into
/// runs, and each run is tiled with aligned power-of-two blocks, so the mounts
/// never overlap and still need only O(log n) mounts per run.
pub fn loadElfImage(alloc: std.mem.Allocator, bytes: []const u8) !LoadElfResult {
    const image = try elf.parse(alloc, bytes);
    defer alloc.free(image.segments);

    const Range = struct { start: u64, end: u64 };
    var ranges: [elf.maxSegments]Range = undefined;
    for (image.segments, 0..) |seg, i| {
        ranges[i] = .{
            .start = std.mem.alignBackward(u64, seg.vaddr, page_bytes),
            .end = std.mem.alignForward(u64, seg.vaddr + seg.memsz, page_bytes),
        };
    }
    std.mem.sort(Range, ranges[0..image.segments.len], {}, struct {
        fn lessThan(_: void, a: Range, b: Range) bool {
            return a.start < b.start;
        }
    }.lessThan);

    var mounts: std.ArrayListUnmanaged(utasks.Mount) = .empty;
    errdefer {
        for (mounts.items) |m| alloc.free(m.src.bytes_ro);
        mounts.deinit(alloc);
    }

    var range_i: usize = 0;
    while (range_i < image.segments.len) {
        const run_start = ranges[range_i].start;
        var run_end = ranges[range_i].end;
        range_i += 1;
        while (range_i < image.segments.len and ranges[range_i].start <= run_end) : (range_i += 1) {
            run_end = @max(run_end, ranges[range_i].end);
        }

        // One zero-filled buffer per run holds every segment byte that lands in
        // it. Segments may share a page (and even overlap), so they are copied
        // in program-header order, as a loader would.
        const run_buf = try alloc.alloc(u8, @intCast(run_end - run_start));
        defer alloc.free(run_buf);
        @memset(run_buf, 0);
        for (image.segments) |seg| {
            const seg_start = std.mem.alignBackward(u64, seg.vaddr, page_bytes);
            if (seg_start < run_start or seg_start >= run_end) continue;
            const at: usize = @intCast(seg.vaddr - run_start);
            @memcpy(run_buf[at..][0..@intCast(seg.filesz)], seg.bytes(bytes));
        }

        // Tile the run with blocks that are each a power of two in size and
        // aligned to it, taking the largest such block at every step.
        var at = run_start;
        while (at < run_end) {
            const remaining = run_end - at;
            const align_limit: u64 = if (at == 0) remaining else at & (~at + 1);
            var size: u64 = page_bytes;
            while (size <= remaining / 2 and size <= align_limit / 2) size *= 2;

            var log_size: u6 = 0;
            while ((@as(u64, 1) << log_size) < size) : (log_size += 1) {}
            const off: usize = @intCast(at - run_start);
            const block = try alloc.dupe(u8, run_buf[off..][0..@intCast(size)]);
            mounts.append(alloc, .{
                .dst = utasks.MemPrefix.init(at, log_size),
                .src = .{ .bytes_ro = block },
            }) catch |err| {
                alloc.free(block);
                return err;
            };
            at += size;
        }
    }

    // Return an owned slice: the caller frees `mounts` and its segment buffers,
    // and freeing a slice whose len is less than the list's capacity would be
    // an invalid free.
    return .{ .entry = image.entry, .mounts = try mounts.toOwnedSlice(alloc) };
}

/// serveUsermodeFs drains one usermode virtio-fs ring until the group is
/// cancelled. The guest is a separate process, so the server yields instead of
/// parking; the sleep is a cancellation point.
fn serveUsermodeFs(io: std.Io, server: *virtiofs.Server) std.Io.Cancelable!void {
    // Poll the shared-ring avail word in a short spin before sleeping. A 1ms
    // sleep on every miss makes a compiler's thousands of FUSE round trips
    // take milliseconds each; spinning while the guest is actively issuing
    // requests keeps the service responsive, and backing off once the guest
    // is busy computing keeps idle mounts from burning cores.
    //
    // Yield to the runtime periodically even when requests keep arriving.
    // Otherwise a busy filesystem share monopolizes its executor until the
    // guest pauses, and several concurrent usermode tasks can occupy every
    // executor with their shares so the parent's child wait never runs.
    var spins: u32 = 0;
    var served_since_yield: u32 = 0;
    while (true) {
        var served = false;
        while (server.tryServeOne(io)) {
            served = true;
            spins = 0;
            served_since_yield += 1;
            if (served_since_yield >= 32) {
                served_since_yield = 0;
                std.Io.sleep(io, std.Io.Duration.fromNanoseconds(0), .awake) catch return error.Canceled;
            }
        }
        if (served) continue;
        if (spins < 200_000) {
            spins += 1;
            std.atomic.spinLoopHint();
            continue;
        }
        std.Io.sleep(io, std.Io.Duration.fromMicroseconds(50), .awake) catch return error.Canceled;
        spins = 0;
    }
}

/// fsHostPath resolves an fs capability's handle to the absolute host path it
/// names. The system owns the handle for the port's lifetime, so /proc/self/fd
/// resolves while the mount is built. `alloc` owns the returned slice.
fn fsHostPath(io: std.Io, alloc: std.mem.Allocator, f: sys.Capability.FS) ![]const u8 {
    var proc_buf: [32]u8 = undefined;
    const proc_path = try std.fmt.bufPrint(&proc_buf, "/proc/self/fd/{d}", .{f.handle});
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.readLinkAbsolute(io, proc_path, &buf);
    return alloc.dupe(u8, buf[0..n]);
}

/// appendVirtioFs turns one `Device.VirtioFS` into a vhost_fs mount. The
/// device's `name` is the guest path; its `FS` describes the lower and upper:
/// a `port` serves a host directory, a `cache` a persistent upper, and a
/// `scratch`/`overlay` a fresh writable upper staged under the job dir. A
/// plain snapshot is a read-only lower.
fn appendVirtioFs(
    jc: *sys.Ctx,
    alloc: std.mem.Allocator,
    io: std.Io,
    ro: stores.RO,
    self: *Executor,
    job_dir: std.Io.Dir,
    job_abs: []const u8,
    index: usize,
    v: Device.VirtioFS,
    out: *std.ArrayList(vhost_fs.Mount),
    staged: *std.ArrayList(Staged),
    staged_secrets: *std.ArrayList(secrets_mod.StagedSecrets),
) !void {
    _ = ro;
    var lower: ?wantfs.Segment = null;
    var upper: ?[]const u8 = null;
    var read_only = false;

    switch (v.fs) {
        .snapshot => |seg| lower = seg,
        .scratch => |size| {
            _ = size;
            upper = try stageUpper(io, alloc, job_dir, job_abs, index, staged);
        },
        .overlay => |o| {
            lower = fsLower(o.read.*);
            const up = try resolveUpperLayer(jc, alloc, io, self, job_dir, job_abs, index, o.write.*, staged, staged_secrets);
            upper = up.upper;
            read_only = up.read_only;
        },
        .cache => |c| {
            // TODO: check that the requesting proc is authorized to use this
            // cache. Cache tokens are currently unauthenticated and any task
            // can mount one.
            const port = jc.lookupPort(c.port) orelse return error.UnknownPort;
            const name = switch (port) {
                .cache => |n| n,
                else => return error.InvalidMountPort,
            };
            var dir = try cache_dir.openCacheDir(io, self.state_dir, name);
            upper = try realDirPath(io, alloc, dir);
            dir.close(io);
        },
        .port => |token| {
            const port = jc.lookupPort(token) orelse return error.UnknownPort;
            switch (port) {
                .fs => |f| {
                    upper = try fsHostPath(io, alloc, f);
                    read_only = !f.flags.allow_write;
                },
                // A secrets port is materialized as a read-only directory of
                // files and served as the share. The bytes stay on a host
                // tmpfs (or the job scratch) and never enter the store; the
                // guest reads them, but cannot write them back.
                .secrets => |map| {
                    const staged_secret = try secrets_mod.createStagingDir(io, alloc, job_dir, @intCast(staged_secrets.items.len));
                    errdefer secrets_mod.cleanup(io, staged_secret);
                    try secrets_mod.writeDir(io, staged_secret.dir, map);
                    try staged_secrets.append(alloc, staged_secret);
                    upper = try realDirPath(io, alloc, staged_secret.dir);
                    read_only = true;
                },
                else => return error.InvalidMountPort,
            }
        },
    }
    try out.append(alloc, .{ .dst = v.name, .lower = lower, .upper_path = upper, .read_only = read_only });
}

/// stageUpper creates the job-dir upper `fs-<index>` for a writable share and
/// records it for cleanup, returning its absolute path. The two writable
/// variants (scratch and overlay) share it; only the lower differs.
fn stageUpper(
    io: std.Io,
    alloc: std.mem.Allocator,
    job_dir: std.Io.Dir,
    job_abs: []const u8,
    index: usize,
    staged: *std.ArrayList(Staged),
) ![]const u8 {
    const name = try std.fmt.allocPrint(alloc, "fs-{d}", .{index});
    var dir = try job_dir.createDirPathOpen(io, name, .{ .open_options = .{ .iterate = true } });
    dir.close(io);
    try staged.append(alloc, .{ .name = name, .is_dir = true });
    return std.fs.path.join(alloc, &.{ job_abs, name });
}

/// fsWritable reports whether an `FS` carries a writable upper the executor
/// must stage: a scratch or an overlay whose write layer is writable.
fn fsWritable(fs: FS) bool {
    return switch (fs) {
        .scratch => true,
        .overlay => |o| fsWritable(o.write.*),
        else => false,
    };
}

/// fsLower is the read-only layer under an `FS`: recursively through an
/// overlay's `read` layer to a snapshot segment. Other variants have no
/// lower.
fn fsLower(fs: FS) ?wantfs.Segment {
    return switch (fs) {
        .snapshot => |seg| seg,
        .overlay => |o| fsLower(o.read.*),
        else => null,
    };
}

/// resolveUpperLayer resolves an overlay's write layer to a host upper path.
fn resolveUpperLayer(
    jc: *sys.Ctx,
    alloc: std.mem.Allocator,
    io: std.Io,
    self: *Executor,
    job_dir: std.Io.Dir,
    job_abs: []const u8,
    index: usize,
    fs: FS,
    staged: *std.ArrayList(Staged),
    staged_secrets: *std.ArrayList(secrets_mod.StagedSecrets),
) !struct { upper: ?[]const u8, read_only: bool } {
    switch (fs) {
        .scratch => return .{
            .upper = try stageUpper(io, alloc, job_dir, job_abs, index, staged),
            .read_only = false,
        },
        .cache => |c| {
            const port = jc.lookupPort(c.port) orelse return error.UnknownPort;
            const name = switch (port) {
                .cache => |n| n,
                else => return error.InvalidMountPort,
            };
            var dir = try cache_dir.openCacheDir(io, self.state_dir, name);
            defer dir.close(io);
            return .{ .upper = try realDirPath(io, alloc, dir), .read_only = false };
        },
        .port => |token| {
            const port = jc.lookupPort(token) orelse return error.UnknownPort;
            switch (port) {
                .fs => |f| return .{
                    .upper = try fsHostPath(io, alloc, f),
                    .read_only = !f.flags.allow_write,
                },
                .secrets => |map| {
                    const staged_secret = try secrets_mod.createStagingDir(io, alloc, job_dir, @intCast(staged_secrets.items.len));
                    errdefer secrets_mod.cleanup(io, staged_secret);
                    try secrets_mod.writeDir(io, staged_secret.dir, map);
                    try staged_secrets.append(alloc, staged_secret);
                    return .{
                        .upper = try realDirPath(io, alloc, staged_secret.dir),
                        .read_only = true,
                    };
                },
                else => return error.InvalidMountPort,
            }
        },
        .overlay => |o| return resolveUpperLayer(jc, alloc, io, self, job_dir, job_abs, index, o.write.*, staged, staged_secrets),
        .snapshot => return error.UnsupportedOverlayLayer,
    }
}

/// makeSocketpair creates a connected AF_UNIX socket pair.
fn makeSocketpair() ![2]i32 {
    var fds: [2]i32 = undefined;
    switch (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &fds))) {
        .SUCCESS => return fds,
        else => |e| return switch (e) {
            .NOMEM, .MFILE, .NFILE, .AGAIN => error.SystemResources,
            else => error.Unexpected,
        },
    }
}

/// Pump is one end of a socket pair: `fd` is the executor's end, and exactly
/// one of `writer`/`reader` is set.
const Pump = struct {
    fd: i32,
    writer: ?*std.Io.Writer = null,
    reader: ?*std.Io.Reader = null,
    /// reader_fd is the host file descriptor behind `reader` when it is a
    /// File.Reader; the pump can then poll it alongside stop_fd instead of
    /// blocking forever in a read after the VM has exited.
    reader_fd: i32 = -1,
    stop_fd: i32 = -1,
};

/// ResolvedSink is one QEMU log stream after resolving the task's `LogSink`:
/// the file QEMU writes to and, for a `.port` sink, the executor end of the
/// socket pair to pump into the port. `owned` marks a file the executor opened
/// and must close.
const ResolvedSink = struct {
    file: std.Io.File,
    owned: bool,
    pump: ?Pump = null,

    /// closeParent closes the executor's copy of an owned file once the child
    /// has inherited its own. It is a no-op for a job-owned log file.
    fn closeParent(self: *ResolvedSink, io: std.Io) void {
        if (self.owned) {
            self.file.close(io);
            self.owned = false;
        }
    }

    fn deinit(self: *ResolvedSink, io: std.Io) void {
        self.closeParent(io);
    }
};

/// resolveLogSink turns a task's `LogSink` into a file QEMU writes to. `.log`
/// names a job log, `.discard` drops the stream, and `.port` forwards it over
/// a socket pair the caller pumps.
fn resolveLogSink(jc: *sys.Ctx, io: std.Io, sink: mtasks.MachineTask.LogSink) !ResolvedSink {
    switch (sink) {
        .discard => return .{
            .file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .read_write }),
            .owned = true,
        },
        .log => |name| {
            try validateLogName(name);
            const log_name = try myccanon.SmallString.init(name);
            return .{ .file = jc.openLog(log_name).file_writer.file, .owned = false };
        },
        .port => |token| {
            const port = jc.lookupPort(token) orelse return error.UnknownPort;
            const writer = switch (port) {
                .bytes_out => |w| w,
                else => return error.InvalidLogPort,
            };
            const pair = try makeSocketpair();
            clearCloexec(pair[0]);
            return .{ .file = .{ .handle = pair[0], .flags = .{ .nonblocking = false } }, .owned = true, .pump = .{ .fd = pair[1], .writer = writer } };
        },
    }
}

/// validateLogName rejects job-log names that could escape the job's log
/// directory or exceed the inline LogName limit. Log names are used as path
/// components in QEMU chardev paths, so path separators and "."/".." are not
/// allowed.
fn validateLogName(name: []const u8) !void {
    if (name.len == 0 or name.len > 31) return error.InvalidLogName;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidLogName;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
        if (!ok) return error.InvalidLogName;
    }
}

/// validateCharDeviceName rejects names QEMU's virtserialport property parser
/// or the guest's port-name lookup cannot express safely.
fn validateCharDeviceName(name: []const u8) !void {
    if (name.len == 0 or name.len > 63) return error.InvalidCharDeviceName;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
        if (!ok) return error.InvalidCharDeviceName;
    }
}

/// fileOfWriter returns the std.Io.File behind a byte-stream capability writer.
/// `w` must point at the `interface` field of a live std.Io.File.Writer.
fn fileOfWriter(w: *std.Io.Writer) std.Io.File {
    std.debug.assert(w.vtable.drain == &std.Io.File.Writer.drain);
    const fw: *std.Io.File.Writer = @alignCast(@fieldParentPtr("interface", w));
    return fw.file;
}

/// maybeFileOfReader returns the std.Io.File behind a byte-stream capability
/// reader when it is a File.Reader, or null for any other reader
/// implementation.
fn maybeFileOfReader(r: *std.Io.Reader) ?std.Io.File {
    const ref = std.Io.File.Reader.initInterface(undefined);
    if (r.vtable != ref.vtable) return null;
    const fr: *std.Io.File.Reader = @alignCast(@fieldParentPtr("interface", r));
    return fr.file;
}

/// pumpFileReaderToFd copies host input from the file descriptor `src_fd` to
/// the guest socket `dst_fd` until EOF, an error, or `stop_fd` becomes
/// readable. Polling both descriptors lets the pump exit when the VM stops
/// without waiting for more host input. It closes `dst_fd` on the way out.
fn pumpFileReaderToFd(src_fd: i32, dst_fd: i32, stop_fd: i32) void {
    var buf: [4096]u8 = undefined;
    while (true) {
        var fds = [_]linux.pollfd{
            .{ .fd = src_fd, .events = linux.POLL.IN },
            .{ .fd = stop_fd, .events = linux.POLL.IN },
        };
        const rc = linux.poll(&fds, fds.len, -1);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => break,
        }
        if (fds[1].revents != 0) break;
        if (fds[0].revents & (linux.POLL.ERR | linux.POLL.NVAL) != 0) break;
        if (fds[0].revents & (linux.POLL.IN | linux.POLL.HUP) == 0) continue;
        const n = linux.read(src_fd, &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) break;
                var off: usize = 0;
                const total: usize = @intCast(n);
                var failed = false;
                while (off < total) {
                    const w = linux.write(dst_fd, buf[off..].ptr, total - off);
                    switch (linux.errno(w)) {
                        .SUCCESS => off += @intCast(w),
                        .INTR => continue,
                        else => {
                            failed = true;
                            break;
                        },
                    }
                }
                if (failed) break;
            },
            .INTR, .AGAIN => continue,
            else => break,
        }
    }
    _ = linux.close(dst_fd);
}

/// clearCloexec makes `fd` survive the exec into QEMU.
fn clearCloexec(fd: i32) void {
    const rc = linux.fcntl(fd, linux.F.GETFD, 0);
    if (linux.errno(rc) == .SUCCESS) _ = linux.fcntl(fd, linux.F.SETFD, rc & ~@as(usize, linux.FD_CLOEXEC));
}

/// pumpFdToWriter copies guest output from the socket `fd` to the host stream
/// `w` until the guest closes the port. It closes `fd` on the way out.
fn pumpFdToWriter(fd: i32, w: *std.Io.Writer) void {
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) break;
                w.writeAll(buf[0..n]) catch break;
            },
            .INTR => continue,
            else => break,
        }
    }
    _ = linux.close(fd);
}

/// pumpReaderToFd copies host input from `r` to the guest's stdin socket `fd`,
/// then closes `fd` so the guest sees EOF. It closes `fd` on the way out.
fn pumpReaderToFd(r: *std.Io.Reader, fd: i32) void {
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = r.readSliceShort(buf[0..]) catch break;
        if (n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const w = linux.write(fd, buf[off..].ptr, n - off);
            switch (linux.errno(w)) {
                .SUCCESS => off += @intCast(w),
                .INTR => continue,
                else => {
                    _ = linux.close(fd);
                    return;
                },
            }
        }
    }
    _ = linux.close(fd);
}

/// serveNet runs one vhost-user-net backend, reporting a failure to the vmm
/// log so a protocol or mapping error is not silently swallowed by the thread.
fn serveNet(alloc: std.mem.Allocator, listen_fd: i32, cfg: vhost_net.Config, stop_fd: i32) void {
    vhost_net.serve(alloc, listen_fd, cfg, stop_fd) catch |err| {
        std.log.err("vm: vhost-user-net backend failed: {s}", .{@errorName(err)});
    };
}

/// serveFs runs one vhost-user-fs backend, reporting a failure to the vmm log
/// so a protocol or mapping error is not silently swallowed by the thread.
fn serveFs(alloc: std.mem.Allocator, io: std.Io, listen_fd: i32, cfg: vhost_fs.Config, stop_fd: i32) void {
    vhost_fs.serve(alloc, io, listen_fd, cfg, stop_fd) catch |err| {
        std.log.err("vm: vhost-user-fs backend failed: {s}", .{@errorName(err)});
    };
}

/// qmpWatch reads QEMU's QMP monitor and records why the VM stopped, then stops
/// QEMU so the executor's child wait returns. It always stops QEMU, so a
/// monitor that cannot be reached does not leave a guest-shutdown VM running.
fn qmpWatch(socket_path: []const u8, outcome: *std.atomic.Value(u8), pid: linux.pid_t) void {
    const result = qemu.qmp.watch(socket_path);
    outcome.store(@backingInt(result), .release);
    _ = linux.kill(-pid, linux.SIG.TERM);
}

/// openSockDir chooses the directory for the vhost-user sockets. The job's
/// scratch dir is preferred, so the sockets are removed with the rest of the
/// job. An AF_UNIX pathname is capped near 108 bytes, though, and a deep state
/// dir can exceed that, so fall back to a short per-run directory under /tmp
/// when the preferred path leaves too little room for the longest socket name.
/// The caller removes the returned directory (best effort) when the run ends.
fn openSockDir(io: std.Io, alloc: std.mem.Allocator, job_abs: []const u8) ![]const u8 {
    const preferred = try std.fs.path.join(alloc, &.{ job_abs, "sock" });
    // "net-<n>.sock" is the longest name the executor creates; leave room for
    // the slash, the name, and the NUL terminator the kernel counts.
    if (preferred.len + "/net-9999.sock".len < 108) {
        try std.Io.Dir.cwd().createDirPath(io, preferred);
        std.Io.Dir.cwd().setFilePermissions(io, preferred, .fromMode(0o700), .{}) catch {};
        return preferred;
    }
    var nonce_bytes: [8]u8 = undefined;
    std.Io.random(io, &nonce_bytes);
    const nonce = std.mem.readInt(u64, &nonce_bytes, .little);
    const dir = try std.fmt.allocPrint(alloc, "/tmp/want-vm-{x}", .{nonce});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    std.Io.Dir.cwd().setFilePermissions(io, dir, .fromMode(0o700), .{}) catch {};
    return dir;
}

/// stageFile streams the flat single-file Segment `seg` into `dir` as `name`.
/// The segment must hold exactly one regular file at its root (the shape
/// importPath produces for a file); a tree segment is rejected. Extents are
/// copied one blob at a time, so an image larger than the job's memory still
/// stages. A partial file is removed on failure, so cleanup never sees one.
fn stageFile(jc: *sys.Ctx, alloc: std.mem.Allocator, ro: stores.RO, seg: wantfs.Segment, dir: std.Io.Dir, name: []const u8) !void {
    const io = jc.io;
    var it = try wantfs.Iter.init(io, alloc, ro, seg, .{});
    defer it.deinit();

    const first = (try it.next(io)) orelse return error.MissingInfoEntry;
    // A file's single entry sits at the empty path. A tree Segment's entries
    // are the files inside it (the root directory is implicit), so a non-empty
    // first path means a tree was handed in place of a file.
    if (first.key.path.len != 0) return error.NotAFile;
    const info = switch (first.value) {
        .info => |info| info,
        else => return error.MissingInfoEntry,
    };
    // A flat file is a regular file. Permission-only modes (no type bits)
    // count as regular files; directories, symlinks, and special nodes are
    // rejected before anything is staged to the host.
    const type_bits = info.mode & 0o170000;
    if (type_bits != 0 and type_bits != 0o100000) return error.NotAFile;

    var file = try dir.createFile(io, name, .{});
    var complete = false;
    defer {
        file.close(io);
        if (!complete) dir.deleteFile(io, name) catch {};
    }

    const buf = try alloc.alloc(u8, stores.MAX_BLOB_SIZE);
    while (try it.next(io)) |entry| {
        const ext = switch (entry.value) {
            .extent => |ext| ext,
            .info => return error.UnexpectedInfoEntry,
        };
        const n = try ro.get(io, ext.ref, buf[0..ext.len]);
        if (n != ext.len) return error.InvalidLoadSize;
        try file.writeStreamingAll(io, buf[0..n]);
    }
    complete = true;
}

/// Staged is one executor-created entry in the job's scratch dir: an input it
/// wrote (a file) or a share it created (a directory).
const Staged = struct {
    name: []const u8,
    is_dir: bool = false,
};

/// validateOutputs checks the task's output selection before a VM boots: each
/// index names a device, and that device carries writable state (a scratch or
/// CoW block, or a writable virtio-fs share). A violation is a property of the
/// task, so it is an application error and is never cached.
fn validateOutputs(task: MachineTask) !void {
    for (task.outputs) |sel| {
        if (sel.index >= task.devices.len) return error.OutputIndexOOB;
        switch (task.devices[sel.index].backend) {
            .block => |b| switch (b.backend) {
                .scratch, .cow => {},
                .snapshot_raw, .snapshot_qcow2 => return error.OutputNotWritable,
            },
            .virtiofs => |v| if (!fsWritable(v.fs)) return error.OutputNotWritable,
            else => return error.OutputNotWritable,
        }
    }
}

/// importStaged captures the staged file or directory `name` under `job_abs`
/// into the store, as a flat Segment for a file and a tree Segment for a
/// directory.
fn importStaged(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, job_abs: []const u8, name: []const u8) !wantfs.Segment {
    const full = try std.fs.path.join(alloc, &.{ job_abs, name });
    defer alloc.free(full);
    return wantfs.importPath(io, alloc, wo, full);
}

/// createSparse creates an empty file of `size` bytes in `dir`: the output
/// disk's holes are free until the guest writes them.
fn createSparse(io: std.Io, dir: std.Io.Dir, name: []const u8, size: u64) !void {
    var file = try dir.createFile(io, name, .{});
    var complete = false;
    defer {
        file.close(io);
        if (!complete) dir.deleteFile(io, name) catch {};
    }
    try file.setLength(io, size);
    complete = true;
}

/// setTreeReadOnly clears the write bits across the staged tree `dir`, so the
/// guest cannot change a snapshot it was given. It is best-effort: the copy
/// is discarded when the task ends, so a failure only means the guest could
/// write into a directory that is about to be thrown away.
fn setTreeReadOnly(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) void {
    var walker = dir.walk(alloc) catch return;
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        switch (entry.kind) {
            .file, .directory => {},
            else => continue,
        }
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        const mode = stat.permissions.toMode() & 0o7777 & ~@as(std.posix.mode_t, 0o222);
        entry.dir.setFilePermissions(io, entry.basename, .fromMode(mode), .{}) catch {};
    }
    dir.setPermissions(io, .fromMode(0o555)) catch {};
}

/// makeTreeWritable gives the directories of the staged tree `name` their
/// write bit back, so cleanup can remove them: the children of a read-only
/// directory cannot be unlinked otherwise. Best-effort, like cleanupStaged.
fn makeTreeWritable(io: std.Io, alloc: std.mem.Allocator, parent: std.Io.Dir, name: []const u8) void {
    var dir = parent.openDir(io, name, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = dir.walk(alloc) catch return;
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        const mode = stat.permissions.toMode() & 0o7777 | 0o200;
        entry.dir.setFilePermissions(io, entry.basename, .fromMode(mode), .{}) catch {};
    }
    dir.setPermissions(io, .fromMode(0o755)) catch {};
}

/// cleanupStaged removes the staged inputs and share dirs when the task ends.
/// It is best-effort: the result is already computed, so a failure leaves the
/// entry (and the job dir cleanup can have it) rather than failing the task.
/// The shield defers a cancellation delivered mid-cleanup so the entries
/// still go.
fn cleanupStaged(io: std.Io, alloc: std.mem.Allocator, job_dir: std.Io.Dir, staged: []const Staged) void {
    sys.beginShield();
    defer sys.endShield();
    for (staged) |s| {
        if (s.is_dir) {
            makeTreeWritable(io, alloc, job_dir, s.name);
            job_dir.deleteTree(io, s.name) catch {};
        } else {
            job_dir.deleteFile(io, s.name) catch {};
        }
    }
}

// realDirPath resolves `dir` to an absolute host filesystem path.
fn realDirPath(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.realPath(dir, io, &buf);
    return alloc.dupe(u8, buf[0..n]);
}
