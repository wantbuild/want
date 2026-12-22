//! test exercises the kernel directly, with a fake runner and no QEMU: it
//! covers identity creation, scheduling, address-space mounts, minting, and the
//! futex park/wake path. Anything that needs a real guest belongs in the QEMU
//! harness (`stdlib/os/dnu/test.zig`).

const std = @import("std");
const kernel = @import("dnu/kernel");
const svc = @import("dnu/svc");
const dev = @import("dnu/dev");
const mach = @import("dnu/mach");
const faayn = @import("dnu/faayn");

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

fn testIdle(core_id: u32) void {
    _ = core_id;
}

fn testWakeCore(core_id: u32) void {
    _ = core_id;
}

fn testKernel(a: std.mem.Allocator) !Kernel {
    return testKernelN(a, 1);
}

/// block_buf backs every control block the tests hand to `create`: the kernel
/// no longer allocates one, so the test does. It is reset for each kernel, and
/// the lock makes the concurrent create test safe.
var block_buf: [256 * @as(usize, @intCast(Space.PAGE_BYTES))]u8 align(Space.PAGE_BYTES) = undefined;
var block_fba: std.heap.FixedBufferAllocator = undefined;
var block_mu: std.atomic.Mutex = .unlocked;

/// resetBlocks points the block pool at the whole buffer, a fresh arena for one
/// kernel's environments.
fn resetBlocks() void {
    block_fba = std.heap.FixedBufferAllocator.init(&block_buf);
}

/// testBlock allocates one page for an environment's state.
fn testBlock() !u64 {
    while (!block_mu.tryLock()) {}
    defer block_mu.unlock();
    const bytes = try block_fba.allocator().alignedAlloc(u8, .fromByteUnits(Space.PAGE_BYTES), Space.PAGE_BYTES);
    return @intFromPtr(bytes.ptr);
}

/// testCreate is `create` with a page from the test block pool. `create`
/// requires the page to be referenced exactly once, so the pool takes that one
/// reference first.
fn testCreate(k: *Kernel, parent: kernel.ID, config: ?svc.kernel.ECallConfig) !kernel.ID {
    const block = try testBlock();
    try k.reserve(block);
    return k.create(parent, block, null, config);
}

/// serviceOnce schedules `id` on core 0 and services one slot, which is where
/// a blocked environment claims PubSub updates.
fn serviceOnce(k: *Kernel, id: kernel.ID) !void {
    try k.schedSet(.{ .core = 0, .slice = .{ .phase = 0, .len = 1 << 29 } }, id);
    try k.runOnce(0, testEcallRunner);
}

/// testKernelN is `testKernel` with a chosen core count, for the concurrency
/// tests below.
fn testKernelN(a: std.mem.Allocator, num_cores: u32) !Kernel {
    resetBlocks();
    return Kernel.init(.{
        .random = testRandom,
        .allocator = a,
        .sleep = testSleep,
        .idle = &testIdle,
        .wake_core = &testWakeCore,
        .runner = testEcallRunner,
        .mount = &testMount,
        .unmount = &testUnmount,
        .resolve = &testResolve,
    }, num_cores, .{
        .round_cycles = 100_000,
        .slot_min_cycles = 1000,
    });
}

/// testMount and testUnmount are the kernel-side hooks; the host tests drive
/// guest mapping through `Space`, and the kernel addresses memory directly.
fn testMount(space: ?*Space, hw: u64, bytes: u64) anyerror!u64 {
    _ = space;
    _ = bytes;
    return hw;
}

/// testUnmount is the inverse of `testMount`; see there.
fn testUnmount(space: ?*Space, at: u64, len: u64) anyerror!void {
    _ = space;
    _ = at;
    _ = len;
}

/// testResolve is the identity: the host addresses memory directly.
fn testResolve(space: ?*Space, va: u64) anyerror!u64 {
    _ = space;
    return va;
}

/// test_ctx is the kernel-side caller every create uses in these tests.
fn ctx() kernel.ID {
    return 0;
}

test "create, schedule, read back, and unschedule an identity" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    const id = try testCreate(&k, ctx(), null);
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

test "computeIn returns only the identity's owned spans inside the window" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    const a = try testCreate(&k, ctx(), null);
    const b = try testCreate(&k, ctx(), null);
    try k.schedSet(.{ .core = 0, .slice = .{ .phase = 0, .len = 1 << 29 } }, a);
    try k.schedSet(.{ .core = 0, .slice = .{ .phase = 1 << 29, .len = 1 << 29 } }, b);

    // b's compute is found only when b is the identity named.
    const b_slice = try k.computeIn(b, 0, 0, std.math.maxInt(u32));
    try testing.expectEqual(@as(u32, 0), b_slice.core);
    try testing.expectEqual(@as(u32, 1 << 29), b_slice.slice.phase);
    try testing.expectEqual(@as(u32, 1 << 29), b_slice.slice.len);

    // a does not own b's span: a query for a inside b's window finds nothing.
    try testing.expectError(error.NoComputeFound, k.computeIn(a, 0, 1 << 29, 1 << 20));

    // a owns [0, 2^29): enumerating from 0 returns exactly that span, and
    // advancing past it finds nothing more.
    const a_slice = try k.computeIn(a, 0, 0, std.math.maxInt(u32));
    try testing.expectEqual(@as(u32, 0), a_slice.slice.phase);
    try testing.expectEqual(@as(u32, 1 << 29), a_slice.slice.len);
    try testing.expectError(error.NoComputeFound, k.computeIn(a, 0, a_slice.slice.len, std.math.maxInt(u32)));

    // A window that only clips the owned span returns just the clip.
    const clip = try k.computeIn(a, 0, 1 << 20, 1 << 20);
    try testing.expectEqual(@as(u32, 1 << 20), clip.slice.phase);
    try testing.expectEqual(@as(u32, 1 << 20), clip.slice.len);
}

test "a slice shorter than slot_min_cycles is refused" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try testCreate(&k, ctx(), null);
    // round_cycles * 2^24 / 2^32 = 390 < 1000.
    try testing.expectError(error.SliceTooShort, k.schedSet(.{ .core = 0, .slice = .{ .phase = 0, .len = 1 << 24 } }, id));
}

test "mount maps a page and mintSpace resolves it" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try testCreate(&k, ctx(), null);

    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const va: u64 = 0x1_0000_0000;
    try k.mount(id, va, @intFromPtr(&page), Space.PAGE_BYTES);

    const prefix = try k.mintSpace(id, va, Space.PAGE_BYTES);
    try testing.expectEqual(@as(u58, @intCast(@intFromPtr(&page))), prefix.start);
    try testing.expectEqual(@as(u64, Space.PAGE_BYTES), prefix.bytes());
}

test "destroy removes an identity and releases its page references" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try testCreate(&k, ctx(), null);

    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const va: u64 = 0x1_0000_0000;
    try k.mount(id, va, @intFromPtr(&page), Space.PAGE_BYTES);
    try testing.expectEqual(@as(i64, 1), k.refcounts.countOf(@intFromPtr(&page)));

    k.exit(id, 0x77);
    const block = try k.destroy(id);
    try testing.expectEqual(@as(u64, Space.PAGE_BYTES), block.bytes());
    // The environment is gone: nothing answers for the identity any more.
    try testing.expect(!k.isHalted(id));
    try testing.expectError(error.NotMapped, k.getState(id));
    try testing.expectError(error.EnvNotFound, k.mount(id, va, @intFromPtr(&page), Space.PAGE_BYTES));
    // Destroy released the mount's reference.
    try testing.expectEqual(@as(i64, 0), k.refcounts.countOf(@intFromPtr(&page)));
}

test "a control block page is kernel-owned and cannot be mounted" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const parent = try testCreate(&k, ctx(), null);

    // A page still referenced by userspace cannot be taken as a control block.
    var shared: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const shared_va: u64 = 0x1_0000_0000;
    try k.mount(parent, shared_va, @intFromPtr(&shared), Space.PAGE_BYTES);
    try testing.expectError(error.NotEmpty, k.create(parent, @intFromPtr(&shared), null, null));
    try testing.expectEqual(@as(i64, 1), k.refcounts.countOf(@intFromPtr(&shared)));

    // A free page can become a kernel-owned control block.
    var block: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const child = try k.create(parent, @intFromPtr(&block), null, null);
    try testing.expect(child != 0);
    try testing.expectEqual(@as(i64, -1), k.refcounts.countOf(@intFromPtr(&block)));
    // A kernel page cannot be mounted into a guest.
    try testing.expectError(error.NotMapped, k.mount(parent, 0x3_0000_0000, @intFromPtr(&block), Space.PAGE_BYTES));
    // Destroying the child hands the page back as free.
    _ = try k.destroy(child);
    try testing.expectEqual(@as(i64, 0), k.refcounts.countOf(@intFromPtr(&block)));
}

test "spaceRefcount reports a frame's mounts" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const parent = try testCreate(&k, ctx(), null);

    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const hw = @intFromPtr(&page);
    const frame: svc.cap.MemPrefix = .{ .start = @intCast(hw), .log_size = Space.PAGE_LOG_BYTES };
    try testing.expectEqual(@as(i64, 0), try k.spaceRefcount(frame));

    const va: u64 = 0x1_0000_0000;
    try k.mount(parent, va, hw, Space.PAGE_BYTES);
    try testing.expectEqual(@as(i64, 1), try k.spaceRefcount(frame));

    try k.unmount(parent, va, Space.PAGE_BYTES);
    try testing.expectEqual(@as(i64, 0), try k.spaceRefcount(frame));
}

test "exit halts the env and leaves its status in a0" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try testCreate(&k, ctx(), null);

    try testing.expect(!k.isHalted(id));
    k.exit(id, 0x42);
    try testing.expect(k.isHalted(id));
    try testing.expectEqual(@as(u64, 0x42), (try k.getState(id)).ret());
}

test "waitFor reports a live status and Destroyed once the identity is gone" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const parent = try testCreate(&k, ctx(), null);
    const child = try testCreate(&k, parent, null);

    // Not halted yet: the server holds the request.
    try testing.expect((try k.waitFor(parent, child)) == null);

    k.exit(child, 0x11);
    const stop = (try k.waitFor(parent, child)).?;
    try testing.expectEqual(svc.kernel.StopKind.exited, stop.kind);
    try testing.expectEqual(@as(u64, 0x11), stop.code);

    // Once destroyed there is no status left to report.
    _ = try k.destroy(child);
    try testing.expectError(error.Destroyed, k.waitFor(parent, child));
}

test "ptnode create, put, get, list, delete, destroy" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    var node_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    var frame_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    const node_hw = @intFromPtr(&node_buf);
    const frame_hw = @intFromPtr(&frame_buf);

    const node: svc.cap.PttNode = .{ .base = @intCast(node_hw), .count = 1, .level = 0 };
    const mem: svc.cap.MemPrefix = .{ .start = @intCast(node_hw), .log_size = Space.PAGE_LOG_BYTES };
    const info = try k.ptnodeCreate(ctx(), mem, 1, 0);
    try testing.expectEqual(@as(u64, node_hw), info.base);

    const frame: svc.cap.MemPrefix = .{ .start = @intCast(frame_hw), .log_size = Space.PAGE_LOG_BYTES };
    try k.ptnodePutEntry(ctx(), node, 0, 3, frame, 0, .{ .read = true, .write = false, .execute = true });

    const e = try k.ptnodeGet(ctx(), node, 0, 3);
    try testing.expect(e.kind == .frame);
    try testing.expectEqual(@as(u64, frame_hw), e.phys);
    try testing.expect(e.read and !e.write and e.execute);

    const list = try k.ptnodeList(ctx(), node, 0, 3, 1);
    try testing.expectEqual(@as(u32, 1), list.len);
    try testing.expect(Space.entryPresent(list.entries[0]));

    try k.ptnodeDelete(ctx(), node, 0, 3);
    try testing.expectError(error.NotMounted, k.ptnodeGet(ctx(), node, 0, 3));

    const back = try k.ptnodeDestroy(ctx(), node);
    try testing.expectEqual(@as(u64, node_hw), back.start);
}

test "ptnodeCreate zeroes node pages lazily before exposure" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    var parent_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0xaa);
    var child_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0xaa);
    const parent_mem: svc.cap.MemPrefix = .{ .start = @intCast(@intFromPtr(&parent_buf)), .log_size = Space.PAGE_LOG_BYTES };
    const child_mem: svc.cap.MemPrefix = .{ .start = @intCast(@intFromPtr(&child_buf)), .log_size = Space.PAGE_LOG_BYTES };
    const parent_info = try k.ptnodeCreate(ctx(), parent_mem, 1, 1);
    const child_info = try k.ptnodeCreate(ctx(), child_mem, 1, 0);
    const parent: svc.cap.PttNode = .{ .base = @intCast(parent_info.base), .count = 1, .level = 1 };
    const child: svc.cap.PttNode = .{ .base = @intCast(child_info.base), .count = 1, .level = 0 };

    // Reading a fresh node clears the dirty page before reporting entries.
    const list = try k.ptnodeList(ctx(), child, 0, 0, 1);
    try testing.expect(!Space.entryPresent(list.entries[0]));
    for (std.mem.bytesAsSlice(u64, &child_buf)) |entry| try testing.expectEqual(@as(u64, 0), entry);

    // Linking a still-dirty child into a parent must clear it first, because
    // hardware may walk the child as soon as the parent entry is installed.
    var child2_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0xaa);
    const child2_mem: svc.cap.MemPrefix = .{ .start = @intCast(@intFromPtr(&child2_buf)), .log_size = Space.PAGE_LOG_BYTES };
    const child2_info = try k.ptnodeCreate(ctx(), child2_mem, 1, 0);
    const child2: svc.cap.PttNode = .{ .base = @intCast(child2_info.base), .count = 1, .level = 0 };
    try k.ptnodePutIndex(ctx(), parent, 0, 0, child2, 0);
    for (std.mem.bytesAsSlice(u64, &child2_buf)) |entry| try testing.expectEqual(@as(u64, 0), entry);

    try k.ptnodeDelete(ctx(), parent, 0, 0);
    _ = try k.ptnodeDestroy(ctx(), child2);
    _ = try k.ptnodeDestroy(ctx(), child);
    _ = try k.ptnodeDestroy(ctx(), parent);
}

test "ptnode index links a child and refuses a non-empty destroy" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    var parent_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    var child_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    const parent_hw = @intFromPtr(&parent_buf);
    const child_hw = @intFromPtr(&child_buf);

    const parent_mem: svc.cap.MemPrefix = .{ .start = @intCast(parent_hw), .log_size = Space.PAGE_LOG_BYTES };
    const child_mem: svc.cap.MemPrefix = .{ .start = @intCast(child_hw), .log_size = Space.PAGE_LOG_BYTES };
    const parent_info = try k.ptnodeCreate(ctx(), parent_mem, 1, 1);
    const child_info = try k.ptnodeCreate(ctx(), child_mem, 1, 0);
    const parent: svc.cap.PttNode = .{ .base = @intCast(parent_info.base), .count = 1, .level = 1 };
    const child: svc.cap.PttNode = .{ .base = @intCast(child_info.base), .count = 1, .level = 0 };

    try k.ptnodePutIndex(ctx(), parent, 0, 7, child, 0);
    const e = try k.ptnodeGet(ctx(), parent, 0, 7);
    try testing.expect(e.kind == .node);
    try testing.expectEqual(@as(u64, child_hw), e.phys);

    // The child is referenced by the parent's index entry, so it cannot be
    // turned back into a frame.
    try testing.expectError(error.NotEmpty, k.ptnodeDestroy(ctx(), child));

    try k.ptnodeDelete(ctx(), parent, 0, 7);
    _ = try k.ptnodeDestroy(ctx(), child);
    _ = try k.ptnodeDestroy(ctx(), parent);
}

/// makeNode turns a page-aligned buffer into a page-table node at `level`.
fn makeNode(k: *Kernel, buf: []align(Space.PAGE_BYTES) u8, level: u4) !svc.cap.PttNode {
    const mem: svc.cap.MemPrefix = .{ .start = @intCast(@intFromPtr(buf.ptr)), .log_size = Space.PAGE_LOG_BYTES };
    const info = try k.ptnodeCreate(ctx(), mem, 1, level);
    return .{ .base = @intCast(info.base), .count = 1, .level = level };
}

test "create accepts a caller-built page-table root" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    var n3: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    var n2: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    var n1: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    var n0: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    var frame: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    const l3 = try makeNode(&k, &n3, 3);
    const l2 = try makeNode(&k, &n2, 2);
    const l1 = try makeNode(&k, &n1, 1);
    const l0 = try makeNode(&k, &n0, 0);
    try k.ptnodePutIndex(ctx(), l3, 0, 0, l2, 0);
    try k.ptnodePutIndex(ctx(), l2, 0, 0, l1, 0);
    try k.ptnodePutIndex(ctx(), l1, 0, 0, l0, 0);

    const block = try testBlock();
    try k.reserve(block);
    const child = try k.create(ctx(), block, l3, null);

    // The kernel walks the caller-built tree without allocating a table.
    try k.mount(child, 0, @intFromPtr(&frame), Space.PAGE_BYTES);
    const span = try k.mintSpace(child, 0, Space.PAGE_BYTES);
    try testing.expectEqual(@as(u58, @intCast(@intFromPtr(&frame))), span.start);
}

test "await parks on a watched word and notify wakes it" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try testCreate(&k, ctx(), null);

    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const base: u64 = 0x1_0000_2000;
    try k.mount(id, base, @intFromPtr(&page), Space.PAGE_BYTES);

    // The watched word is the page's first u32; the watch set (one 16-byte
    // WatchAny) sits at +16. Guest addresses are the kernel's here, so the
    // watch's tagged address is `base` and the belief is 0.
    const watch = faayn.Watch32.init(@ptrFromInt(base), 0).any();
    @memcpy(page[16..32], std.mem.asBytes(&watch));

    k.await(id, 1, base + 16);
    try testing.expect(k.isWaiting(id));

    // Move the word and notify; the waiter wakes when its slot is serviced.
    std.mem.writeInt(u32, page[0..4], 0xfeed, .little);
    k.notify(id, base, 1);
    try testing.expect(k.isWaiting(id));
    try serviceOnce(&k, id);
    try testing.expect(!k.isWaiting(id));
}

test "await wakes on a word that changed before the park" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try testCreate(&k, ctx(), null);

    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const base: u64 = 0x1_0000_3000;
    try k.mount(id, base, @intFromPtr(&page), Space.PAGE_BYTES);

    // The word is already changed when the env parks: the re-check must wake it
    // and leave no stale park entry behind.
    std.mem.writeInt(u32, page[0..4], 0xfeed, .little);
    const watch = faayn.Watch32.init(@ptrFromInt(base), 0).any();
    @memcpy(page[16..32], std.mem.asBytes(&watch));

    k.await(id, 1, base + 16);
    try testing.expect(!k.isWaiting(id));
}

test "await re-parks on the same word after a notify" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try testCreate(&k, ctx(), null);

    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const base: u64 = 0x1_0000_5000;
    try k.mount(id, base, @intFromPtr(&page), Space.PAGE_BYTES);

    try k.schedSet(.{ .core = 0, .slice = .{ .phase = 0, .len = 1 << 29 } }, id);
    var i: u32 = 1;
    while (i <= 4) : (i += 1) {
        const belief: u32 = i - 1;
        const watch = faayn.Watch32.init(@ptrFromInt(base), belief).any();
        @memcpy(page[16..32], std.mem.asBytes(&watch));
        k.await(id, 1, base + 16);
        try testing.expect(k.isWaiting(id));

        std.mem.writeInt(u32, page[0..4], i, .little);
        k.notify(id, base, 1);
        try testing.expect(k.isWaiting(id));
        try k.runOnce(0, testEcallRunner);
        try testing.expect(!k.isWaiting(id));
    }
}

test "notify claim wakes only the requested number of waiters" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const a = try testCreate(&k, ctx(), null);
    const b = try testCreate(&k, ctx(), null);

    const base: u64 = 0x1_0000_8000;
    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    try k.mount(a, base, @intFromPtr(&page), Space.PAGE_BYTES);
    try k.mount(b, base, @intFromPtr(&page), Space.PAGE_BYTES);
    const watch = faayn.Watch32.init(@ptrFromInt(base), 0).any();
    @memcpy(page[16..32], std.mem.asBytes(&watch));
    k.await(a, 1, base + 16);
    k.await(b, 1, base + 16);
    try testing.expect(k.isWaiting(a));
    try testing.expect(k.isWaiting(b));

    std.mem.writeInt(u32, page[0..4], 9, .little);
    k.notify(a, base, 1);
    try serviceOnce(&k, a);
    try serviceOnce(&k, b);
    // One wakeup was available; only one waiter may claim it.
    try testing.expect(!k.isWaiting(a) or !k.isWaiting(b));
    try testing.expect(k.isWaiting(a) or k.isWaiting(b));

    // A fresh notify lets the remaining waiter wake.
    k.notify(a, base, 1);
    if (k.isWaiting(a)) try serviceOnce(&k, a);
    if (k.isWaiting(b)) try serviceOnce(&k, b);
    try testing.expect(!k.isWaiting(a));
    try testing.expect(!k.isWaiting(b));
}

test "getState/setState round-trip through the env mutex" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try testCreate(&k, ctx(), null);

    var state: Thread = .{};
    state.setPC(0xdead_beef);
    state.setRet(7);
    try k.setState(id, state);
    const got = try k.getState(id);
    try testing.expectEqual(@as(u64, 0xdead_beef), got.getPC());
    try testing.expectEqual(@as(u64, 7), got.ret());
}

/// test_ecall_server is the parent's queue server the fake runner drives. It is
/// a global because `Env.Runner` has no context parameter.
var test_ecall_server: ?*svc.ecall.Server = null;

/// VM is the kernel's guest type, derived from its public `Runner` so the test
/// need not name a private declaration.
const RunnerFn = @typeInfo(kernel.Env.Runner).pointer.child;
const VM = @typeInfo(@typeInfo(RunnerFn).@"fn".param_types[1].?).pointer.child;

/// testEcallRunner stands in for a guest: the parent it runs is really running
/// its ecall server, so a forwarded request is answered here.
fn testEcallRunner(context: kernel.Ctx, vm: *VM, max_cycles: u64) u64 {
    _ = context;
    _ = vm;
    _ = max_cycles;
    if (test_ecall_server) |server| {
        while (server.serveReady(std.Io.failing) catch false) {}
    }
    return 1;
}

/// EchoService answers every arity the same way: the operation plus the first
/// argument. The kernel always sends the widest request, so `ecall6` is the one
/// that runs.
const EchoService = struct {
    fn ecall0(userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64) ?svc.ecall.RespBody {
        _ = userdata;
        _ = io;
        _ = req_id;
        return svc.ecall.RespBody.init(&.{op});
    }
    fn ecall1(userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64) ?svc.ecall.RespBody {
        _ = userdata;
        _ = io;
        _ = req_id;
        return svc.ecall.RespBody.init(&.{op + a0});
    }
    fn ecall2(userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64) ?svc.ecall.RespBody {
        _ = userdata;
        _ = io;
        _ = req_id;
        _ = a1;
        return svc.ecall.RespBody.init(&.{op + a0});
    }
    fn ecall3(userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64) ?svc.ecall.RespBody {
        _ = userdata;
        _ = io;
        _ = req_id;
        _ = a1;
        _ = a2;
        return svc.ecall.RespBody.init(&.{op + a0});
    }
    fn ecall4(userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64) ?svc.ecall.RespBody {
        _ = userdata;
        _ = io;
        _ = req_id;
        _ = a1;
        _ = a2;
        _ = a3;
        return svc.ecall.RespBody.init(&.{op + a0});
    }
    fn ecall5(userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) ?svc.ecall.RespBody {
        _ = userdata;
        _ = io;
        _ = req_id;
        _ = a1;
        _ = a2;
        _ = a3;
        _ = a4;
        return svc.ecall.RespBody.init(&.{op + a0});
    }
    fn ecall6(userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) ?svc.ecall.RespBody {
        _ = userdata;
        _ = io;
        _ = req_id;
        _ = a1;
        _ = a2;
        _ = a3;
        _ = a4;
        _ = a5;
        return svc.ecall.RespBody.init(&.{op + a0});
    }
    const vtable = svc.ecall.Service.VTable{
        .ecall0 = ecall0,
        .ecall1 = ecall1,
        .ecall2 = ecall2,
        .ecall3 = ecall3,
        .ecall4 = ecall4,
        .ecall5 = ecall5,
        .ecall6 = ecall6,
    };
};

test "a forwarded ecall is answered by the parent and resumes the child" {
    const a = testing.allocator;
    var k = try testKernel(a);
    defer k.deinit();

    // The parent owns the queue; the kernel requires it mapped in the parent
    // and physically contiguous, which an aligned host buffer gives it.
    const parent = try testCreate(&k, ctx(), null);

    const req_len: u32 = 4;
    const resp_len: u32 = 4;
    const size = svc.ecall.pipeSize(req_len, resp_len);
    const page: usize = @intCast(Space.PAGE_BYTES);
    var run = page;
    while (run < size) run <<= 1;
    const buf = try a.alignedAlloc(u8, .fromByteUnits(page), run);
    defer a.free(buf);
    @memset(buf, 0);

    const queue_va: u64 = 0x1_0000_0000;
    try k.mount(parent, queue_va, @intFromPtr(buf.ptr), run);

    // The parent's server side, over the same memory the kernel just grasped.
    const lanes = svc.ecall.serverLanes(req_len, resp_len);
    const pipe = dev.Pipe.init(buf[0..size], &lanes) catch unreachable;
    var server = svc.ecall.Server.initOn(pipe, svc.ecall.Service.init(null, &EchoService.vtable));
    test_ecall_server = &server;
    defer test_ecall_server = null;

    const child = try testCreate(&k, parent, .{
        .addr = queue_va,
        .req_queue_len = req_len,
        .resp_queue_len = resp_len,
    });

    // The child traps: the call number is the operation and arg 0 the value.
    var state: Thread = .{};
    state.setPC(0x1000);
    state.setEcallNo(0x42);
    state.setArg(0, 0x7);
    try k.setState(child, state);
    k.captureEcall(child);

    // Only the child is scheduled. The parent is not: the scheduler reaches it
    // transitively because it is what blocks the child, which is the point.
    try k.schedSet(.{ .core = 0, .slice = .{ .phase = 0, .len = 1 << 29 } }, child);
    try k.runOnce(0, testEcallRunner);

    // The reply was `op + a0`, and the kernel advanced the guest past the ecall.
    const got = try k.getState(child);
    try testing.expectEqual(@as(u64, 0x49), got.ret());
    try testing.expectEqual(@as(u64, 0x1000 + Thread.ecall_len), got.getPC());
}

test "create rejects a bad forwarded-ecall queue" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const parent = try testCreate(&k, ctx(), null);

    // An address the parent never mapped.
    try testing.expectError(error.NotMapped, testCreate(&k, parent, .{
        .addr = 0xdead_0000,
        .req_queue_len = 4,
        .resp_queue_len = 4,
    }));
    // Queue lengths that name no queue.
    try testing.expectError(error.NotMapped, testCreate(&k, parent, .{
        .addr = 0x1_0000_0000,
        .req_queue_len = 0,
        .resp_queue_len = 4,
    }));
}

// testConcurrentCreate exercises the envs, allocator, and per-core schedule
// locks from several host threads at once. IDs are issued atomically, so the
// live count is exact no matter how the threads interleave.
test "many threads create and schedule environments" {
    const num_cores: u32 = 4;
    const num_threads: usize = 4;
    const per_thread: usize = 32;
    const total: u32 = @intCast(num_threads * per_thread);

    var k = try testKernelN(testing.allocator, num_cores);
    defer k.deinit();

    const Worker = struct {
        fn run(kern: *Kernel, first: u32, count: u32, cores: u32) void {
            for (0..count) |i| {
                const id = testCreate(kern, 0, null) catch return;
                const c = (first + @as(u32, @intCast(i))) % cores;
                kern.schedSet(.{
                    .core = c,
                    .slice = .{ .phase = c * (1 << 29), .len = 1 << 28 },
                }, id) catch {};
            }
        }
    };

    var threads: [num_threads]std.Thread = undefined;
    for (&threads, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ &k, @as(u32, @intCast(i)), @as(u32, @intCast(per_thread)), num_cores });
    }
    for (&threads) |t| t.join();

    // IDs are dense from 1: every one was created, and none past the count.
    var live: u32 = 0;
    var id: u32 = 1;
    while (k.getState(id)) |_| : (id += 1) {
        live += 1;
    } else |_| {}
    try testing.expectEqual(total, live);
    try testing.expectError(error.NotMapped, k.getState(total + 1));
}

test "getRoot and setRoot move an identity's page-table root" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const parent = try testCreate(&k, ctx(), null);
    const child = try testCreate(&k, parent, null);

    // The child was created kernel-managed, so it has no ptnode root.
    try testing.expectError(error.NotMounted, k.getRoot(child));

    var root_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    const root_mem: svc.cap.MemPrefix = .{ .start = @intCast(@intFromPtr(&root_buf)), .log_size = Space.PAGE_LOG_BYTES };
    const info = try k.ptnodeCreate(ctx(), root_mem, 1, 3);
    const root_node: svc.cap.PttNode = .{ .base = @intCast(info.base), .count = 1, .level = 3 };
    try k.setRoot(child, root_node);

    const got = try k.getRoot(child);
    try testing.expectEqual(@as(u64, info.base), got.base);
    try testing.expectEqual(@as(u8, 3), got.level);
}

test "ptnode block mapping covers a run and refcounts it once" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    var node_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    var frame_buf: [2 * 1024 * 1024]u8 align(2 * 1024 * 1024) = undefined;
    const node_hw = @intFromPtr(&node_buf);
    const frame_hw = @intFromPtr(&frame_buf);
    const node_mem: svc.cap.MemPrefix = .{ .start = @intCast(node_hw), .log_size = Space.PAGE_LOG_BYTES };
    const info = try k.ptnodeCreate(ctx(), node_mem, 1, 1);
    const node: svc.cap.PttNode = .{ .base = @intCast(info.base), .count = 1, .level = 1 };
    const frame: svc.cap.MemPrefix = .{ .start = @intCast(frame_hw), .log_size = 21 };

    // A 2 MiB block is one entry and one reference covering the whole run.
    try k.ptnodePutBlock(ctx(), node, 0, 5, frame, 0, 1, .{ .read = true, .write = true, .execute = false });
    try testing.expectEqual(@as(i64, 1), k.refcounts.coveringCount(frame_hw));
    try testing.expectEqual(@as(i64, 1), k.refcounts.coveringCount(frame_hw + 4096));
    try testing.expectEqual(@as(i64, 1), k.refcounts.coveringCount(frame_hw + 1024 * 1024));

    // The covered pages cannot be claimed as control blocks.
    try testing.expectError(error.NotEmpty, k.refcounts.takeKernel(frame_hw + 8192));

    try k.ptnodeDelete(ctx(), node, 0, 5);
    try testing.expectEqual(@as(i64, 0), k.refcounts.coveringCount(frame_hw));
    _ = try k.ptnodeDestroy(ctx(), node);
}

test "create refuses to reuse a live control block" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    var block: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const id = try k.create(ctx(), @intFromPtr(&block), null, null);
    try testing.expectError(error.NotEmpty, k.create(ctx(), @intFromPtr(&block), null, null));
    _ = try k.destroy(id);
    try testing.expectEqual(@as(i64, 0), k.refcounts.countOf(@intFromPtr(&block)));
}

test "ptnodeCreate refuses to recycle a live node page" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    var node_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    const node_mem: svc.cap.MemPrefix = .{ .start = @intCast(@intFromPtr(&node_buf)), .log_size = Space.PAGE_LOG_BYTES };
    _ = try k.ptnodeCreate(ctx(), node_mem, 1, 0);
    try testing.expectError(error.NotEmpty, k.ptnodeCreate(ctx(), node_mem, 1, 3));
}

test "ptnodePut validates frame ranges and overwrites release old refs" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    var node_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    var frame_a: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    var frame_b: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    const node_mem: svc.cap.MemPrefix = .{ .start = @intCast(@intFromPtr(&node_buf)), .log_size = Space.PAGE_LOG_BYTES };
    const info = try k.ptnodeCreate(ctx(), node_mem, 1, 0);
    const node: svc.cap.PttNode = .{ .base = @intCast(info.base), .count = 1, .level = 0 };
    const fa: svc.cap.MemPrefix = .{ .start = @intCast(@intFromPtr(&frame_a)), .log_size = Space.PAGE_LOG_BYTES };
    const fb: svc.cap.MemPrefix = .{ .start = @intCast(@intFromPtr(&frame_b)), .log_size = Space.PAGE_LOG_BYTES };
    const prot: svc.pagetable.Prot = .{ .read = true, .write = true, .execute = false };

    // Out-of-range offsets and runs are rejected before touching the node.
    try testing.expectError(error.BadIndex, k.ptnodePutEntry(ctx(), node, 0, 0, fa, 1, prot));
    try testing.expectError(error.BadIndex, k.ptnodePutRange(ctx(), node, 0, 0, fa, 0, 2, prot));
    try testing.expectError(error.BadIndex, k.ptnodePutBlock(ctx(), .{ .base = node.base, .count = 1, .level = 1 }, 0, 0, fa, 0, 1, prot));
    try testing.expectError(error.NotMounted, k.ptnodeGet(ctx(), node, 0, 0));

    try k.ptnodePutEntry(ctx(), node, 0, 0, fa, 0, prot);
    try testing.expectEqual(@as(i64, 1), k.refcounts.countOf(@intFromPtr(&frame_a)));
    // Replacing the leaf drops the old frame's reference.
    try k.ptnodePutEntry(ctx(), node, 0, 0, fb, 0, prot);
    try testing.expectEqual(@as(i64, 0), k.refcounts.countOf(@intFromPtr(&frame_a)));
    try testing.expectEqual(@as(i64, 1), k.refcounts.countOf(@intFromPtr(&frame_b)));
    try k.ptnodeDelete(ctx(), node, 0, 0);
    try testing.expectEqual(@as(i64, 0), k.refcounts.countOf(@intFromPtr(&frame_b)));
    _ = try k.ptnodeDestroy(ctx(), node);
}

test "ptnodePutRange rolls back when one page is kernel-owned" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    var node_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    var frame_buf: [2 * Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const frame_hw = @intFromPtr(&frame_buf);
    const block_hw = frame_hw + Space.PAGE_BYTES;

    const child = try k.create(ctx(), block_hw, null, null);
    const node_mem: svc.cap.MemPrefix = .{ .start = @intCast(@intFromPtr(&node_buf)), .log_size = Space.PAGE_LOG_BYTES };
    const info = try k.ptnodeCreate(ctx(), node_mem, 1, 0);
    const node: svc.cap.PttNode = .{ .base = @intCast(info.base), .count = 1, .level = 0 };
    const frame: svc.cap.MemPrefix = .{ .start = @intCast(frame_hw), .log_size = Space.PAGE_LOG_BYTES + 1 };

    try testing.expectError(error.NotEmpty, k.ptnodePutRange(ctx(), node, 0, 0, frame, 0, 2, .{ .read = true, .write = true, .execute = false }));
    try testing.expectEqual(@as(i64, 0), k.refcounts.countOf(frame_hw));
    try testing.expectError(error.NotMounted, k.ptnodeGet(ctx(), node, 0, 0));

    _ = try k.destroy(child);
    _ = try k.ptnodeDestroy(ctx(), node);
}

test "ptnodePutBlock refuses a run covering a kernel page" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    const two_mb = 2 * 1024 * 1024;
    var frame_buf: [two_mb]u8 align(two_mb) = @splat(0);
    const frame_hw = @intFromPtr(&frame_buf);
    const block_hw = frame_hw + 2 * Space.PAGE_BYTES;
    const child = try k.create(ctx(), block_hw, null, null);

    var node_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    const node_mem: svc.cap.MemPrefix = .{ .start = @intCast(@intFromPtr(&node_buf)), .log_size = Space.PAGE_LOG_BYTES };
    const info = try k.ptnodeCreate(ctx(), node_mem, 1, 1);
    const node: svc.cap.PttNode = .{ .base = @intCast(info.base), .count = 1, .level = 1 };
    const frame: svc.cap.MemPrefix = .{ .start = @intCast(frame_hw), .log_size = 21 };
    const prot: svc.pagetable.Prot = .{ .read = true, .write = true, .execute = false };

    try testing.expectError(error.NotEmpty, k.ptnodePutBlock(ctx(), node, 0, 0, frame, 0, 1, prot));
    try testing.expectEqual(@as(i64, 0), k.refcounts.coveringCount(frame_hw));

    _ = try k.destroy(child);
    try k.ptnodePutBlock(ctx(), node, 0, 0, frame, 0, 1, prot);
    try testing.expectEqual(@as(i64, 1), k.refcounts.coveringCount(frame_hw + 1024 * 1024));
    try k.ptnodeDelete(ctx(), node, 0, 0);
    _ = try k.ptnodeDestroy(ctx(), node);
}

test "a destroyed node capability cannot be used again" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    var node_buf: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = undefined;
    const node_mem: svc.cap.MemPrefix = .{ .start = @intCast(@intFromPtr(&node_buf)), .log_size = Space.PAGE_LOG_BYTES };
    const info = try k.ptnodeCreate(ctx(), node_mem, 1, 0);
    const node: svc.cap.PttNode = .{ .base = @intCast(info.base), .count = 1, .level = 0 };
    _ = try k.ptnodeDestroy(ctx(), node);
    try testing.expectError(error.NotMapped, k.ptnodeGet(ctx(), node, 0, 0));
    try testing.expectError(error.NotMapped, k.ptnodeDelete(ctx(), node, 0, 0));
}

test "notify wakes one waiter and drops all of its watch registrations" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try testCreate(&k, ctx(), null);

    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const base: u64 = 0x1_0000_6000;
    try k.mount(id, base, @intFromPtr(&page), Space.PAGE_BYTES);

    const watch0 = faayn.Watch32.init(@ptrFromInt(base), 0).any();
    const watch1 = faayn.Watch32.init(@ptrFromInt(base + 4), 0).any();
    @memcpy(page[64..80], std.mem.asBytes(&watch0));
    @memcpy(page[80..96], std.mem.asBytes(&watch1));

    k.await(id, 2, base + 64);
    try testing.expect(k.isWaiting(id));

    std.mem.writeInt(u32, page[0..4], 7, .little);
    k.notify(id, base, 1);
    try testing.expect(k.isWaiting(id));
    try serviceOnce(&k, id);
    try testing.expect(!k.isWaiting(id));
    // No stale registration remains at the second address.
    k.notify(id, base + 4, 1);
    try serviceOnce(&k, id);
    try testing.expect(!k.isWaiting(id));
}

var cause_runner_counts: [8]u32 = @splat(0);
var cause_runner_budget: u64 = 0;

fn causeRunner(context: kernel.Ctx, vm: *VM, max_cycles: u64) u64 {
    _ = vm;
    if (context.identity < cause_runner_counts.len) {
        cause_runner_counts[context.identity] += 1;
    }
    cause_runner_budget = max_cycles;
    return max_cycles;
}

fn parkEnvOnWord(k: *Kernel, id: kernel.ID, base: u64, page: *[Space.PAGE_BYTES]u8) !void {
    @memset(page, 0);
    const watch = faayn.Watch32.init(@ptrFromInt(base), 0).any();
    @memcpy(page[16..32], std.mem.asBytes(&watch));
    try k.mount(id, base, @intFromPtr(page), Space.PAGE_BYTES);
    k.await(id, 1, base + 16);
    try testing.expect(k.isWaiting(id));
}

test "a blocked slot round-robins across child causes and spends the slice there" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    const parent = try testCreate(&k, ctx(), null);
    const child_a = try testCreate(&k, parent, null);
    const child_b = try testCreate(&k, parent, null);

    const base: u64 = 0x1_0000_7000;
    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    try parkEnvOnWord(&k, parent, base, &page);

    // Only the parent is scheduled. Its slot must be handed to one of the
    // children that can make its I/O watch change.
    const slice: svc.cap.ComputeSlice = .{ .core = 0, .slice = .{ .phase = 0, .len = 1 << 29 } };
    try k.schedSet(slice, parent);

    var a_runs: u32 = 0;
    var b_runs: u32 = 0;
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        cause_runner_counts = @splat(0);
        try k.runOnce(0, causeRunner);
        a_runs += cause_runner_counts[child_a];
        b_runs += cause_runner_counts[child_b];
        try testing.expectEqual(@as(u32, 0), cause_runner_counts[parent]);
    }
    try testing.expect(a_runs > 0);
    try testing.expect(b_runs > 0);
    try testing.expectEqual(@as(u32, 64), a_runs + b_runs);
}

test "blocked cause recursion carries the remaining slice to a runnable descendant" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    const parent = try testCreate(&k, ctx(), null);
    const child = try testCreate(&k, parent, null);
    const grandchild = try testCreate(&k, child, null);

    var page_p: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    var page_c: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    try parkEnvOnWord(&k, parent, 0x1_0000_8000, &page_p);
    try parkEnvOnWord(&k, child, 0x1_0000_9000, &page_c);

    const slice: svc.cap.ComputeSlice = .{ .core = 0, .slice = .{ .phase = 0, .len = 1 << 29 } };
    try k.schedSet(slice, parent);

    cause_runner_counts = @splat(0);
    cause_runner_budget = 0;
    try k.runOnce(0, causeRunner);

    try testing.expectEqual(@as(u32, 0), cause_runner_counts[parent]);
    try testing.expectEqual(@as(u32, 0), cause_runner_counts[child]);
    try testing.expectEqual(@as(u32, 1), cause_runner_counts[grandchild]);
    // The full remaining slot reaches the runnable descendant.
    try testing.expectEqual(@as(u64, 100_000 * (@as(u64, 1) << 29) / (1 << 32)), cause_runner_budget);
}

test "a blocked cause cycle terminates without running either VM" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();

    const parent = try testCreate(&k, ctx(), null);
    const child = try testCreate(&k, parent, null);

    var page_p: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    var page_c: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    try parkEnvOnWord(&k, parent, 0x1_0000_a000, &page_p);
    try parkEnvOnWord(&k, child, 0x1_0000_b000, &page_c);

    const slice: svc.cap.ComputeSlice = .{ .core = 0, .slice = .{ .phase = 0, .len = 1 << 29 } };
    try k.schedSet(slice, parent);

    cause_runner_counts = @splat(0);
    try k.runOnce(0, causeRunner);
    try testing.expectEqual(@as(u32, 0), cause_runner_counts[parent]);
    try testing.expectEqual(@as(u32, 0), cause_runner_counts[child]);
}

test "await rejects a watch set larger than the fixed watcher array" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const id = try testCreate(&k, ctx(), null);

    // Make the trap path see `id` as the current environment on core 0.
    k.cores[0].local.ctx = .{ .identity = id, .core = 0 };

    var state: Thread = .{};
    state.setPC(0x1000);
    state.setEcallNo(65);
    state.setArg(0, 0x1234);
    k.trap(0, &state, mach.ecall_cause, 0);

    try testing.expectEqual(@as(u64, faayn.await_too_many), state.ret());
    try testing.expectEqual(@as(u64, 0x1000 + Thread.ecall_len), state.getPC());
    try testing.expect(!k.isWaiting(id));
}

const FakeLines = struct {
    notified: u32 = 0,
    last_line: u32 = 0,
    polls: u32 = 0,
    pending: [4]bool = .{ false, false, false, false },

    fn notify(line_ctx: ?*anyopaque, line: u32) void {
        const self: *FakeLines = @ptrCast(@alignCast(line_ctx.?));
        self.notified += 1;
        self.last_line = line;
    }

    fn poll(line_ctx: ?*anyopaque, line: u32) bool {
        const self: *FakeLines = @ptrCast(@alignCast(line_ctx.?));
        self.polls += 1;
        if (line >= self.pending.len or !self.pending[line]) return false;
        self.pending[line] = false;
        return true;
    }
};

fn testKernelWithDeviceRegions(a: std.mem.Allocator, regions: []const kernel.DeviceRegion, lines: *FakeLines) !Kernel {
    resetBlocks();
    return Kernel.init(.{
        .random = testRandom,
        .allocator = a,
        .sleep = testSleep,
        .idle = &testIdle,
        .wake_core = &testWakeCore,
        .runner = testEcallRunner,
        .mount = &testMount,
        .unmount = &testUnmount,
        .resolve = &testResolve,
        .device_regions = regions,
        .line_ops = .{ .ctx = lines, .notify = FakeLines.notify, .poll = FakeLines.poll },
    }, 1, .{
        .round_cycles = 100_000,
        .slot_min_cycles = 1000,
    });
}

test "device regions route notify and incoming line epochs" {
    const alloc = testing.allocator;
    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    var outside: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const hw = @intFromPtr(&page);
    var regions = [_]kernel.DeviceRegion{.{
        .start = hw,
        .len = Space.PAGE_BYTES,
        .to_device = 1,
        .from_device = 2,
    }};
    var lines: FakeLines = .{};
    var k = try testKernelWithDeviceRegions(alloc, &regions, &lines);
    defer k.deinit();

    const id = try testCreate(&k, ctx(), null);
    const base: u64 = 0x1_0000_0000;
    try k.mount(id, base, hw, Space.PAGE_BYTES);
    try k.mount(id, base + 0x1000, @intFromPtr(&outside), Space.PAGE_BYTES);

    // A notify on a page in the region signals the outgoing line.
    _ = @atomicRmw(u32, @as(*u32, @ptrCast(&page)), .Add, 1, .release);
    k.notify(id, base, 1);
    try testing.expectEqual(@as(u32, 1), lines.notified);
    try testing.expectEqual(@as(u32, 1), lines.last_line);

    // A notify outside every region is local only.
    _ = @atomicRmw(u32, @as(*u32, @ptrCast(&outside)), .Add, 1, .release);
    k.notify(id, base + 0x1000, 1);
    try testing.expectEqual(@as(u32, 1), lines.notified);

    // An incoming line advances the device epoch so a changed watch wakes,
    // while a spurious line with an unchanged word leaves it parked.
    const park = struct {
        fn at(kk: *Kernel, env_id: kernel.ID, addr: u64, p: *[Space.PAGE_BYTES]u8) !void {
            @memset(p, 0);
            const watch = faayn.Watch32.init(@ptrFromInt(addr), 0).any();
            @memcpy(p[16..32], std.mem.asBytes(&watch));
            kk.await(env_id, 1, addr + 16);
            try testing.expect(kk.isWaiting(env_id));
        }
    }.at;
    try park(&k, id, base, &page);
    lines.pending[2] = true;
    try testing.expect(k.pollDeviceLines());
    try serviceOnce(&k, id);
    try testing.expect(k.isWaiting(id)); // spurious: word did not change

    page[0] = 1;
    lines.pending[2] = true;
    try testing.expect(k.pollDeviceLines());
    try serviceOnce(&k, id);
    try testing.expect(!k.isWaiting(id));

    // A changed word alone (local notify) still works with regions present.
    try park(&k, id, base, &page);
    page[0] = 2;
    k.notify(id, base, 1);
    try serviceOnce(&k, id);
    try testing.expect(!k.isWaiting(id));
}

test "device regions reject overlap and empty ranges" {
    const alloc = testing.allocator;
    var lines: FakeLines = .{};
    var regions = [_]kernel.DeviceRegion{
        .{ .start = 0x1000, .len = 0x2000, .to_device = 0, .from_device = 1 },
        .{ .start = 0x2000, .len = 0x1000, .to_device = 2, .from_device = 3 },
    };
    try testing.expectError(error.InvalidDeviceRegion, testKernelWithDeviceRegions(alloc, &regions, &lines));
    var empty = [_]kernel.DeviceRegion{.{ .start = 0x1000, .len = 0, .to_device = 0, .from_device = 1 }};
    try testing.expectError(error.InvalidDeviceRegion, testKernelWithDeviceRegions(alloc, &empty, &lines));
}
