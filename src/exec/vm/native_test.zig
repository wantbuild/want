//! native_test is the QEMU-free, current-architecture-only e2e suite for
//! host<->userspace communication under direct KVM. It boots the dnu boot
//! image directly with kvm.Boot over shared RAM, serves a normal dev.Pipe from
//! the host, and lets the guest use only the ordinary Pipe API.

const std = @import("std");
const builtin = @import("builtin");
const kvm = @import("kvm");
const boot = @import("dnu/boot");
const launch = @import("dnu/launch");
const mach = @import("dnu/mach");
const dev = @import("dnu/dev");
const boot_image_amd64 = @import("boot_image_amd64");
const executor = @import("Executor.zig");

const page_bytes: u64 = 4096;
const ram_bytes: u64 = 128 << 20;
const scenario_va: u64 = 0x6_0000_0000;
const stack_top: u64 = 0x2_0000_0000;
const stack_len: u64 = 8 << 20;
const rounds: u32 = 6;
const xor_key: u64 = 0xa5a5_5a5a_1234_0000;

const guest_lanes = [_]dev.LaneSpec{
    .{ .direction = .producer, .log_size = 12, .element = 8 },
    .{ .direction = .consumer, .log_size = 12, .element = 8 },
};

fn writeAll(fd: std.os.linux.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = std.os.linux.write(fd, bytes.ptr + off, bytes.len - off);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.WriteFailed;
                off += rc;
            },
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

fn readExact(fd: std.os.linux.fd_t, bytes: []u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = std.os.linux.read(fd, bytes.ptr + off, bytes.len - off);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.EndOfStream;
                off += rc;
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
}

const LineWire = struct {
    notify_fd: std.os.linux.fd_t,
    wait_fd: std.os.linux.fd_t,

    fn notify(ctx: ?*anyopaque, line: u32) anyerror!void {
        const self: *LineWire = @ptrCast(@alignCast(ctx.?));
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], line, .little);
        try writeAll(self.notify_fd, &bytes);
    }

    fn wait(ctx: ?*anyopaque) anyerror!void {
        const self: *LineWire = @ptrCast(@alignCast(ctx.?));
        var byte: [1]u8 = undefined;
        try readExact(self.wait_fd, &byte);
    }
};

const HostPipe = struct {
    pipe: dev.Pipe,
    lines: [*]u64,
    notify_fd: std.os.linux.fd_t,
    wake_fd: std.os.linux.fd_t,
    rounds_done: u32 = 0,
    failed: bool = false,

    fn sleepUs(us: i64) void {
        // Used only for the deliberate delay that forces the guest into await;
        // waiting for guest notifications is a blocking pipe read.
        const req: std.os.linux.timespec = .{ .sec = 0, .nsec = us * std.time.ns_per_us };
        _ = std.os.linux.nanosleep(&req, null);
    }

    fn run(self: *HostPipe) void {
        var got_rounds: u32 = 0;
        while (got_rounds < rounds) {
            var buf: [8]u8 = undefined;
            var req: ?u64 = null;
            while (req == null) {
                // Block until the guest's kernel raises the outgoing line via
                // its KVM PIO doorbell exit.
                var id_bytes: [4]u8 = undefined;
                readExact(self.notify_fd, &id_bytes) catch {
                    self.failed = true;
                    return;
                };
                const line = std.mem.readInt(u32, id_bytes[0..4], .little);
                if (line != 0) {
                    self.failed = true;
                    return;
                }
                if (self.pipe.lane(0).tryConsume(&buf)) |n| {
                    if (n != 8) {
                        self.failed = true;
                        return;
                    }
                    req = std.mem.readInt(u64, buf[0..8], .little);
                }
            }
            const request = req.?;
            if (request != 0x1000 + got_rounds) {
                self.failed = true;
                return;
            }
            // Delay the first reply well past the guest's futex spin budget so
            // the guest must park in await and be woken by the incoming line.
            if (got_rounds == 0) sleepUs(2_000);
            const reply = request ^ xor_key;
            var reply_bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, reply_bytes[0..8], reply, .little);
            if (!self.pipe.lane(1).tryProduce(&reply_bytes)) {
                self.failed = true;
                return;
            }
            _ = @atomicRmw(u64, &self.lines[1], .Add, 1, .release);
            var wake: [1]u8 = .{1};
            writeAll(self.wake_fd, &wake) catch {
                self.failed = true;
                return;
            };
            got_rounds += 1;
        }
        self.rounds_done = got_rounds;
    }
};

fn readGuestElf(io: std.Io, alloc: std.mem.Allocator) ![]u8 {
    const candidates = [_][]const u8{
        "zig-out/bin/pipeguest-amd64",
        "/out/bin/pipeguest-amd64",
    };
    var last: anyerror = error.FileNotFound;
    for (candidates) |path| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(16 << 20)) catch |err| {
            last = err;
            continue;
        };
        return bytes;
    }
    return last;
}

test "host<->userspace Pipe over direct KVM" {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const io = std.testing.io;
    if (!kvm.availableFor(io, .amd64)) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const elf_bytes = try readGuestElf(io, a);
    const loaded = try executor.loadElfImage(a, elf_bytes);

    const cfg = boot.archConfig(.amd64);
    const ram_top = boot.ramTop(.amd64, ram_bytes);
    const reserve: u64 = 4 << 20;
    const line_phys = cfg.scenario_addr;
    const line_slots: u32 = 2;
    const pipe_phys = std.mem.alignForward(u64, line_phys + page_bytes, page_bytes);
    const pipe_bytes = dev.Pipe.size(&guest_lanes);
    const pipe_pages: u32 = @intCast((pipe_bytes + page_bytes - 1) / page_bytes);
    const pipe_len = @as(u64, pipe_pages) * page_bytes;
    const pipe_va = scenario_va + page_bytes;
    if (pipe_phys + pipe_len > cfg.arena_start) return error.ScenarioTooLarge;

    // Guest image blob lives below the reserved top-of-RAM margin, as the
    // executor's usermode path places it.
    var image_blob: std.ArrayListUnmanaged(u8) = .empty;
    var mounts: std.ArrayListUnmanaged(launch.Mount) = .empty;
    const Patch = struct { slot: usize, off: u64, len: u64 };
    var patches: std.ArrayListUnmanaged(Patch) = .empty;
    for (loaded.mounts) |m| {
        const bytes = m.src.bytes_ro;
        while (image_blob.items.len % page_bytes != 0) try image_blob.append(a, 0);
        const off: u64 = @intCast(image_blob.items.len);
        try image_blob.appendSlice(a, bytes);
        const total = std.mem.alignForward(u64, bytes.len, page_bytes);
        if (image_blob.items.len < off + total) try image_blob.appendNTimes(a, 0, @intCast(off + total - image_blob.items.len));
        try mounts.append(a, .{
            .dst = m.dst.start(),
            .len = @intCast(total / page_bytes),
            .src = .{ .mem = .{ .phys = off } },
        });
        try patches.append(a, .{ .slot = mounts.items.len - 1, .off = off, .len = total });
    }
    const image_bytes = std.mem.alignForward(u64, image_blob.items.len, page_bytes);
    const image_addr = ram_top - reserve - image_bytes;
    for (patches.items) |p| {
        const data = image_blob.items[@intCast(p.off)..][0..@intCast(p.len)];
        mounts.items[p.slot].src = .{ .seeded = .{ .phys = image_addr + p.off, .data = data } };
    }
    try mounts.append(a, .{
        .dst = stack_top - stack_len,
        .len = @intCast(stack_len / page_bytes),
        .src = .{ .fill = .{ .byte = 0 } },
    });
    try mounts.append(a, .{
        .dst = pipe_va,
        .len = pipe_pages,
        .src = .{ .dev_pipe = .{
            .phys = pipe_phys,
            .config = launch.Slice(dev.LaneSpec).init(@constCast(&guest_lanes)),
            .side = .left,
        } },
    });

    const scratch_bytes: u64 = blk: {
        const end = @min(image_addr, 3 << 30);
        if (end <= cfg.arena_start) return error.ProgramTooLarge;
        break :blk end - cfg.arena_start;
    };
    const thread = try a.create(mach.amd64.Thread);
    thread.* = .{};
    mach.amd64.setEntry(thread, loaded.entry, stack_top, boot.handoff_va, 0, 0);

    const base = launch.Image{ .thread = std.mem.asBytes(thread), .mounts = mounts.items };
    var bcfg = boot.BootConfig{
        .scratch_bytes = scratch_bytes,
        .entropy = 0x9e37_79b9_7f4a_7c15,
        .cores = 1,
        .result_phys = ram_top - page_bytes,
        .line_phys = line_phys,
        .line_slots = line_slots,
    };
    try bcfg.addDeviceRegion(.{
        .start = pipe_phys,
        .len = pipe_len,
        .to_device = 0,
        .from_device = 1,
    });
    const configured = try boot.withBootConfig(a, base, bcfg);
    const user_image = try boot.userImage(a, .amd64, configured, boot.handoff_va);

    // Shared guest RAM: the KVM VM and the host Pipe server both map it.
    const ram_fd = std.posix.memfd_create("dnu-native-pipe-test", 0) catch return error.MmapFailed;
    defer _ = std.os.linux.close(ram_fd);
    if (std.os.linux.errno(std.os.linux.ftruncate(ram_fd, @intCast(ram_bytes))) != .SUCCESS) return error.MmapFailed;
    const ram = std.posix.mmap(
        null,
        @intCast(ram_bytes),
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        ram_fd,
        0,
    ) catch return error.MmapFailed;
    defer std.posix.munmap(ram);

    const pipe_region = ram[@intCast(pipe_phys - cfg.ram_base)..][0..pipe_len];
    @memset(pipe_region, 0);
    const line_region = ram[@intCast(line_phys - cfg.ram_base)..][0..page_bytes];
    @memset(line_region, 0);

    // Host view is the mirror of the guest pipe configuration over the same
    // shared bytes.
    const mirror_cfg = try (dev.Pipe.Config{ .lanes = &guest_lanes }).mirror(a);
    const host_pipe = try dev.Pipe.init(pipe_region, mirror_cfg.lanes);
    const lines: [*]u64 = @ptrCast(@alignCast(line_region.ptr));

    var bk = try kvm.Boot.init(a, io, ram, ram_bytes, .{ .cores = 1 });
    defer bk.deinit();
    const boot_entry = try bk.loadElf(boot_image_amd64.elf, true);
    const plan = try launch.encodeLayout(a, user_image);
    try bk.writePhys(cfg.plan_addr, plan);
    for (user_image.mounts) |m| switch (m.src) {
        .seeded => |s| try bk.writePhys(s.phys, s.data),
        else => {},
    };
    try bk.start(boot_entry);

    var notify_pipe: [2]std.os.linux.fd_t = undefined;
    if (std.os.linux.errno(std.os.linux.pipe2(&notify_pipe, .{})) != .SUCCESS) return error.PipeFailed;
    defer _ = std.os.linux.close(notify_pipe[0]);
    defer _ = std.os.linux.close(notify_pipe[1]);
    var wake_pipe: [2]std.os.linux.fd_t = undefined;
    if (std.os.linux.errno(std.os.linux.pipe2(&wake_pipe, .{})) != .SUCCESS) return error.PipeFailed;
    defer _ = std.os.linux.close(wake_pipe[0]);
    defer _ = std.os.linux.close(wake_pipe[1]);

    var wire = LineWire{ .notify_fd = notify_pipe[1], .wait_fd = wake_pipe[0] };
    bk.setLines(.{ .ctx = &wire, .notify = LineWire.notify, .wait = LineWire.wait });

    var host = HostPipe{
        .pipe = host_pipe,
        .lines = lines,
        .notify_fd = notify_pipe[0],
        .wake_fd = wake_pipe[1],
    };
    const host_thread = try std.Thread.spawn(.{}, HostPipe.run, .{&host});
    var serial: std.ArrayListUnmanaged(u8) = .empty;
    const run_result = bk.run(&serial);
    host_thread.join();
    const result = try run_result;

    try std.testing.expect(result.powered_off);
    try std.testing.expect(!host.failed);
    try std.testing.expectEqual(rounds, host.rounds_done);
    try std.testing.expect(std.mem.indexOf(u8, serial.items, "init status = 0x0") != null);
}
