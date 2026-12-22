//! prog26 exercises save and load inside a real dnu environment.
//!
//! It builds a small Image, loads it into a fresh identity, checks the restored
//! hart state and memory through save, then reloads the saved Image and checks
//! that a second save matches the first. It needs the DynMem heap so load can
//! allocate page-table nodes and backing pages through the loader's own page
//! table.

const std = @import("std");
const user = @import("dnu/user");
const launch = @import("dnu/launch");
const svc = @import("dnu/svc");
const cap = svc.cap;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

const page_bytes: u64 = 4096;
const page0: u64 = 0x2_0000_0000;
const page1: u64 = 0x2_0000_1000;
const protect0 = launch.Protect{ .read = true, .write = true, .execute = false };
const protect1 = launch.Protect{ .read = true, .write = false, .execute = true };

fn patternByte(i: usize) u8 {
    return @truncate((i *% 29) +% 0x31);
}

fn check(cond: bool, code: u64) void {
    if (!cond) user.exit(code);
}

fn checkSaved(saved: launch.Image, state: svc.Thread, seed: []const u8) void {
    check(std.mem.eql(u8, saved.thread, std.mem.asBytes(&state)), 0x72);

    var saw0 = false;
    var saw1 = false;
    for (saved.mounts) |m| {
        if (m.dst == page0) {
            saw0 = true;
            check(m.len == 1, 0x73);
            check(m.protect.read == protect0.read and m.protect.write == protect0.write and m.protect.execute == protect0.execute, 0x76);
            check(m.src == .seeded, 0x77);
            const d0 = m.src.seeded.data;
            check(d0.len == page_bytes, 0x78);
            check(std.mem.eql(u8, d0, seed), 0x79);
        } else if (m.dst == page1) {
            saw1 = true;
            check(m.len == 1, 0x74);
            check(m.protect.read == protect1.read and m.protect.write == protect1.write and m.protect.execute == protect1.execute, 0x7b);
            check(m.src == .seeded, 0x7c);
            const d1 = m.src.seeded.data;
            check(d1.len == page_bytes, 0x7d);
            for (d1) |b| check(b == 0x5a, 0x7a);
        }
    }
    check(saw0, 0x75);
    check(saw1, 0x7e);
}

fn main(init: user.Init) !void {
    const caps = init.caps orelse user.exit(0x51);
    const io = init.io;
    const a = init.alloc;
    const me = try caps.whoami(io);
    const root = try caps.getRoot(io, me.cap);
    var own_table = svc.pagetable.PageTable.init(&caps.page_table, io, root, 4);

    var state: svc.Thread = .{};
    state.setPC(0x1234_5000);
    state.setRet(0x55);
    state.setArg(1, 0xabc);

    var seed: [page_bytes]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = patternByte(i);

    var mounts = [_]launch.Mount{
        .{ .dst = page0, .len = 1, .protect = protect0, .src = .{ .seeded = .{ .phys = 0, .data = &seed } } },
        .{ .dst = page1, .len = 1, .protect = protect1, .src = .{ .fill = .{ .byte = 0x5a } } },
    };
    const img = launch.Image{ .thread = std.mem.asBytes(&state), .mounts = &mounts };

    var launcher = user.Launcher.Client.fromClient(caps, io) catch |err| user.exit(0x5f + @as(u64, @intFromError(err) & 0x1f));
    const loader = launch.Loader{ .service = launcher.service(), .a = a };
    _ = loader.load(img) catch |err| user.exit(0x61 + @as(u64, @intFromError(err) & 0x1f));
    const child = launcher.last_child orelse user.exit(0x60);
    const got = caps.getState(io, child.cap) catch |err| user.exit(0x62 + @as(u64, @intFromError(err) & 0x1f));
    check(std.mem.eql(u8, std.mem.asBytes(&got), std.mem.asBytes(&state)), 0x63);

    const scratch1 = try a.alignedAlloc(u8, .fromByteUnits(page_bytes), page_bytes);
    var saver1 = launch.Saver{
        .caps = caps,
        .io = io,
        .a = a,
        .table = &own_table,
        .scratch_va = @intFromPtr(scratch1.ptr),
        .scratch_bytes = page_bytes,
    };
    const saved1 = saver1.save(child) catch |err| user.exit(0x64 + @as(u64, @intFromError(err) & 0x1f));
    checkSaved(saved1, state, &seed);

    // Reload the saved image and save it again: the second image must match.
    _ = loader.load(saved1) catch |err| user.exit(0x65 + @as(u64, @intFromError(err) & 0x1f));
    const child2 = launcher.last_child orelse user.exit(0x5e);
    const scratch2 = try a.alignedAlloc(u8, .fromByteUnits(page_bytes), page_bytes);
    var saver2 = launch.Saver{
        .caps = caps,
        .io = io,
        .a = a,
        .table = &own_table,
        .scratch_va = @intFromPtr(scratch2.ptr),
        .scratch_bytes = page_bytes,
    };
    const saved2 = saver2.save(child2) catch |err| user.exit(0x66 + @as(u64, @intFromError(err) & 0x1f));
    checkSaved(saved2, state, &seed);

    // The identities are never scheduled; exit cleanly.
    user.exit(0x99);
}

comptime {
    user.entrypoint(&main);
}
