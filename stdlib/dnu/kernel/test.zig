//! test exercises the kernel directly, with a fake runner and no QEMU: it
//! covers identity creation, scheduling, address-space mounts, minting, and the
//! futex park/wake path. Anything that needs a real guest belongs in the QEMU
//! harness (`stdlib/dnu/test.zig`).

const std = @import("std");
const kernel = @import("dnu/kernel");
const svc = @import("dnu/svc");
const dev = @import("dnu/dev");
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
fn testCreate(k: *Kernel, parent: kernel.ID, config: ?svc.cap.ECallConfig) !kernel.ID {
    const block = try testBlock();
    try k.reserve(block);
    return k.create(parent, block, config);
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
    try testing.expectEqual(@as(u32, 1), k.refcounts.countOf(@intFromPtr(&page)));

    k.exit(id, 0x77);
    const block = try k.destroy(id);
    try testing.expectEqual(@as(u64, Space.PAGE_BYTES), block.bytes());
    // The environment is gone: nothing answers for the identity any more.
    try testing.expect(!k.isHalted(id));
    try testing.expectError(error.NotMapped, k.getState(id));
    try testing.expectError(error.EnvNotFound, k.mount(id, va, @intFromPtr(&page), Space.PAGE_BYTES));
    // Destroy released the mount's reference.
    try testing.expectEqual(@as(u32, 0), k.refcounts.countOf(@intFromPtr(&page)));
}

test "a control block page is kernel-owned and cannot be mounted" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const parent = try testCreate(&k, ctx(), null);

    // A page mounted twice is shared, so `create` refuses it: taking it would
    // mean unmapping it from every environment first.
    var shared: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const shared_va: u64 = 0x1_0000_0000;
    try k.mount(parent, shared_va, @intFromPtr(&shared), Space.PAGE_BYTES);
    try k.mount(parent, shared_va + Space.PAGE_BYTES, @intFromPtr(&shared), Space.PAGE_BYTES);
    try testing.expectError(error.NotMapped, k.create(parent, @intFromPtr(&shared), null));
    try testing.expectEqual(@as(u32, 2), k.refcounts.countOf(@intFromPtr(&shared)));

    // A page referenced exactly once can become a control block.
    var block: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const block_va: u64 = 0x2_0000_0000;
    try k.mount(parent, block_va, @intFromPtr(&block), Space.PAGE_BYTES);
    const child = try k.create(parent, @intFromPtr(&block), null);
    try testing.expect(child != 0);
    try testing.expectEqual(std.math.maxInt(u32), k.refcounts.countOf(@intFromPtr(&block)));
    // A capability naming the page is still valid, but it cannot be mounted.
    try testing.expectError(error.NotMapped, k.mount(parent, 0x3_0000_0000, @intFromPtr(&block), Space.PAGE_BYTES));
    // Destroying the child hands the page back as free.
    _ = try k.destroy(child);
    try testing.expectEqual(@as(u32, 0), k.refcounts.countOf(@intFromPtr(&block)));
}

test "spaceRefcount reports a frame's mounts" {
    var k = try testKernel(testing.allocator);
    defer k.deinit();
    const parent = try testCreate(&k, ctx(), null);

    var page: [Space.PAGE_BYTES]u8 align(Space.PAGE_BYTES) = @splat(0);
    const hw = @intFromPtr(&page);
    const frame: svc.cap.MemPrefix = .{ .start = @intCast(hw), .log_size = Space.PAGE_LOG_BYTES };
    try testing.expectEqual(@as(u32, 0), try k.spaceRefcount(frame));

    const va: u64 = 0x1_0000_0000;
    try k.mount(parent, va, hw, Space.PAGE_BYTES);
    try testing.expectEqual(@as(u32, 1), try k.spaceRefcount(frame));

    try k.unmount(parent, va, Space.PAGE_BYTES);
    try testing.expectEqual(@as(u32, 0), try k.spaceRefcount(frame));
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
    try testing.expectEqual(@as(?u64, null), try k.waitFor(parent, child));

    k.exit(child, 0x11);
    try testing.expectEqual(@as(u64, 0x11), (try k.waitFor(parent, child)).?);

    // Once destroyed there is no status left to report.
    _ = try k.destroy(child);
    try testing.expectError(error.Destroyed, k.waitFor(parent, child));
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

    // Move the word and wake the waiter; the page is the host backing store.
    std.mem.writeInt(u32, page[0..4], 0xfeed, .little);
    k.notify(id, base, 1);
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

    var i: u32 = 1;
    while (i <= 4) : (i += 1) {
        const belief: u32 = i - 1;
        const watch = faayn.Watch32.init(@ptrFromInt(base), belief).any();
        @memcpy(page[16..32], std.mem.asBytes(&watch));
        k.await(id, 1, base + 16);
        try testing.expect(k.isWaiting(id));

        std.mem.writeInt(u32, page[0..4], i, .little);
        k.notify(id, base, 1);
        try testing.expect(!k.isWaiting(id));
    }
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
