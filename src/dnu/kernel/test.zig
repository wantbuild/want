//! test exercises the kernel directly, with a fake runner and no QEMU: it
//! covers identity creation, scheduling, address-space mounts, minting, and the
//! futex park/wake path. Anything that needs a real guest belongs in the QEMU
//! harness (`src/dnu/test.zig`).

const std = @import("std");
const kernel = @import("kernel");
const svc = @import("svc");
const faayn = @import("faayn");

const Kernel = kernel.Kernel;
const Space = kernel.Space;
const Thread = kernel.Thread;
const testing = std.testing;

/// testRandom is a fixed secret, so the kernel needs no entropy source.
fn testRandom(buf: []u8) error{NoEntropy}!void {
    for (buf, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);
}

fn testSleep(cycles: u64) void {
    _ = cycles;
}

fn testKernel(a: std.mem.Allocator) !Kernel {
    return Kernel.init(.{ .random = testRandom, .allocator = a, .sleep = testSleep }, 1, .{
        .round_cycles = 100_000,
        .slot_min_cycles = 1000,
    });
}

/// test_ctx is the kernel-side caller every create uses in these tests.
var test_ctx: kernel.Ctx = .{ .identity = 0, .deadline = 0 };

fn ctx() *kernel.Ctx {
    return &test_ctx;
}

test "create, schedule, read back, and unschedule an identity" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    const id = try k.create(ctx());
    try testing.expect(id != 0);

    const slice: svc.cap.ComputeSlice = .{ .core = 0, .slice = .{ .phase = 0, .len = 1 << 29 } };
    try k.schedSet(slice, id);
    try testing.expectEqual(@as(?kernel.ID, id), try k.schedGet(slice));

    const current = try k.currentSlice(id);
    try testing.expectEqual(@as(u32, 0), current.core);
    try testing.expectEqual(@as(u32, 0), current.slice.phase);
    try testing.expectEqual(@as(u32, 1 << 29), current.slice.len);

    try k.schedUnset(slice, id);
    try testing.expectEqual(@as(?kernel.ID, null), try k.schedGet(slice));
}

test "a slice shorter than slot_min_cycles is refused" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try k.create(ctx());
    // round_cycles * 2^24 / 2^32 = 390 < 1000.
    try testing.expectError(error.SliceTooShort, k.schedSet(.{ .core = 0, .slice = .{ .phase = 0, .len = 1 << 24 } }, id));
}

test "mount maps a page and mintSpace resolves it" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try k.create(ctx());

    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const va: u64 = 0x1_0000_0000;
    try k.mount(id, va, .{ .start = @intCast(@intFromPtr(&page)), .log_size = 12 });

    const prefix = try k.mintSpace(id, va, Space.PAGE_BYTES);
    try testing.expectEqual(@as(u58, @intCast(@intFromPtr(&page))), prefix.start);
    try testing.expectEqual(@as(u64, Space.PAGE_BYTES), prefix.bytes());
}

test "exit halts the env and leaves its status in a0" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try k.create(ctx());

    try testing.expect(!k.isHalted(id));
    k.exit(id, 0x42);
    try testing.expect(k.isHalted(id));
    try testing.expectEqual(@as(u64, 0x42), (try k.getState(id)).regs[10]);
}

test "await parks on a watched word and notify wakes it" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try k.create(ctx());

    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const base: u64 = 0x1_0000_2000;
    try k.mount(id, base, .{ .start = @intCast(@intFromPtr(&page)), .log_size = 12 });

    // The watched word is the page's first u32; the watch set (one 16-byte
    // WatchAny) sits at +16. Guest addresses are the kernel's here, so the
    // watch's tagged address is `base` and the belief is 0.
    const watch = faayn.Watch32.init(@ptrFromInt(base), 0).any();
    @memcpy(page[16..32], std.mem.asBytes(&watch));

    k.await(id, 1, base + 16);
    try testing.expect(k.isWaiting(id));

    // Move the word and wake the waiter; the page is the host backing store.
    std.mem.writeInt(u32, page[0..4], 0xfeed, .little);
    k.notify(id, base, 1);
    try testing.expect(!k.isWaiting(id));
}

test "getState/setState round-trip through the env mutex" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try k.create(ctx());

    var state: Thread = .{};
    state.pc = 0xdead_beef;
    state.regs[10] = 7;
    try k.setState(id, state);
    const got = try k.getState(id);
    try testing.expectEqual(@as(u64, 0xdead_beef), got.pc);
    try testing.expectEqual(@as(u64, 7), got.regs[10]);
}
