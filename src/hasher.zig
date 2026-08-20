const std = @import("std");
const builtin = @import("builtin");
const os = std.os;

/// Hashing is stateless and matches `stores.hash` exactly.
pub const CID = u256;

pub fn hashCompute(data: []const u8) CID {
    @setEvalBranchQuota(1_000_000);
    const salt: [32]u8 = @splat(0);
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(data, &digest, .{ .key = salt });
    return @bitCast(digest);
}

const State = enum(u32) {
    /// Job enqueued, worker not yet done. The caller fiber parks on this futex word.
    pending = 0,
    /// Worker has computed and stored `cid`.
    done = 1,
};

/// Hashes a blob on a pool of CPU threads and returns a future for the CID.
///
/// The caller side of the pool speaks `std.Io`: `hash` enqueues work and
/// returns a `std.Io.Future`; the calling fiber parks with `io.futexWait`
/// (which, on the io_uring backend, enqueues a futex2 SQE and yields so the
/// ring is never blocked). The pool workers are plain OS threads. They cannot
/// touch the ring, so they signal completion with a raw `futex2_wake` using the
/// same U32|private flags the backend's `FUTEX_WAIT` SQE uses. Pool blocking
/// (idle workers) uses plain v1 futex, fully off the ring.
pub const Hasher = struct {
    allocator: std.mem.Allocator,
    num_threads: usize,
    threads: []std.Thread,
    ctx: *Ctx,

    pub const Job = struct {
        data: []const u8,
        /// Aligned u32 futex word (State), waited on by the caller fiber.
        state: u32,
        cid: CID,
        next: ?*Job,
    };

    const Ctx = struct {
        /// Lockfree intrusive stack of arrived jobs.
        head: std.atomic.Value(?*Job),
        /// Gate word used to park idle workers; bumped+WOKEN on work / shutdown.
        gate: std.atomic.Value(u32),
        shutdown: std.atomic.Value(bool),
        threads: ?[]std.Thread,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, num_threads: ?usize) !Hasher {
        const n = num_threads orelse (std.Thread.getCpuCount() catch 1);
        _ = io;

        const threads = try allocator.alloc(std.Thread, n);
        errdefer allocator.free(threads);

        const ctx = try allocator.create(Ctx);
        errdefer allocator.destroy(ctx);
        ctx.* = .{
            .head = .init(null),
            .gate = .init(0),
            .shutdown = .init(false),
            .threads = null,
        };

        var spawned: usize = 0;
        errdefer {
            // Ensure *all* workers are released even if a spawn fails midway.
            ctx.shutdown.store(true, .release);
            _ = ctx.gate.fetchAdd(1, .acq_rel);
            rawFutexWake(&ctx.gate.raw, @intCast(n));
            for (threads[0..spawned]) |t| t.join();
        }
        for (threads) |*t| {
            t.* = try std.Thread.spawn(.{}, worker, .{ctx});
            spawned += 1;
        }

        return .{
            .allocator = allocator,
            .num_threads = n,
            .threads = threads,
            .ctx = ctx,
        };
    }

    pub fn deinit(self: *Hasher) void {
        self.ctx.shutdown.store(true, .release);
        _ = self.ctx.gate.fetchAdd(1, .acq_rel);
        rawFutexWake(&self.ctx.gate.raw, @intCast(self.num_threads));
        for (self.threads) |t| {
            t.join();
        }
        self.allocator.free(self.threads);
        self.allocator.destroy(self.ctx);
    }

    /// Submit `data` for hashing. Returns a future that resolves once a worker
    /// has computed the CID. `data` must remain valid until the future is
    /// awaited (or the pool deinited).
    pub fn hash(self: *Hasher, io: std.Io, data: []const u8) std.Io.Future(CID) {
        const job = self.allocator.create(Job) catch @panic("OOM");
        job.* = .{
            .data = data,
            .state = @intFromEnum(State.pending),
            .cid = undefined,
            .next = null,
        };
        self.enqueue(job);
        return std.Io.async(io, awaitHash, .{ io, self, job });
    }

    fn enqueue(self: *Hasher, job: *Job) void {
        // Lock-free push onto the intrusive stack.
        var head = self.ctx.head.load(.monotonic);
        while (true) {
            job.next = head;
            head = (self.ctx.head.cmpxchgWeak(head, job, .release, .monotonic) orelse break);
        }
        // Nudge one idle worker.
        _ = self.ctx.gate.fetchAdd(1, .acq_rel);
        rawFutexWake(&self.ctx.gate.raw, 1);
    }

    fn awaitHash(io: std.Io, self: *Hasher, job: *Job) CID {
        // Park the calling fiber until the worker stores State.done. Because
        // `io.futexWait` blocks only the fiber (yielding the ring), hanging
        // here is safe even on the single-issuer io_uring backend.
        //
        // The worker publishes `cid` (a plain write) before its release-store
        // of State.done; the acquire-load of `done` below establishes a
        // happens-before so the plain read of `cid` is safe.
        while (@atomicLoad(u32, &job.state, .acquire) != @intFromEnum(State.done)) {
            io.futexWait(u32, &job.state, @intFromEnum(State.pending)) catch {};
            // Loop to re-check; spurious wakeups are harmless.
        }
        const cid = job.cid;
        // The worker does not touch the Job after storing `done`, and
        // `self.allocator` is only reached once the result is published.
        self.allocator.destroy(job);
        return cid;
    }

    fn worker(ctx: *Ctx) void {
        while (true) {
            if (popJob(ctx)) |job| {
                const cid = hashCompute(job.data);
                // Publish CID, then flag done and wake the waiting fiber.
                // Plain `cid` write Ordered before the State.done release-store.
                job.cid = cid;
                @atomicStore(u32, &job.state, @intFromEnum(State.done), .release);
                futex2WakeJob(&job.state);
                continue;
            }
            if (ctx.shutdown.load(.acquire)) break;
            park(ctx);
        }
    }

    fn popJob(ctx: *Ctx) ?*Job {
        var head = ctx.head.load(.acquire);
        while (true) {
            const h = head orelse return null;
            const next = h.next;
            head = (ctx.head.cmpxchgWeak(head, next, .acquire, .monotonic) orelse return h);
        }
    }

    fn park(ctx: *Ctx) void {
        const g = ctx.gate.load(.acquire);
        // Give the woken state a chance to produce work; if gate changed, the
        // wait returns immediately and the worker re-checks for jobs.
        if (ctx.gate.load(.acquire) == g) {
            rawFutexWait(&ctx.gate.raw, g);
        }
    }
};

fn rawFutexWake(ptr: *const u32, max_waiters: u32) void {
    _ = os.linux.futex_4arg(ptr, .{ .cmd = .WAKE, .private = true }, max_waiters, null);
}

fn rawFutexWait(ptr: *const u32, expected: u32) void {
    // Spurious wakeups (EINTR/EAGAIN) are fine: callers re-check their
    // predicate in a loop afterwards.
    _ = os.linux.futex_4arg(ptr, .{ .cmd = .WAIT, .private = true }, expected, null);
}

/// Wake the fiber waiting on a Job's `state` word. Different `Io` backends
/// park `io.futexWait` differently:
///   * io_uring (`Io.Evented`) enqueues a futex2 `.FUTEX_WAIT` SQE with
///     `U32|private` flags, so we must emit a futex2 wake with the same flags.
///   * the Threaded backend (also used by `std.testing.io`) parks with the
///     plain v1 `FUTEX.WAIT` syscall, so we also emit a v1 wake.
/// Issuing both is safe: waking a spot with no parked waiter is a no-op, and a
/// wake reaches only the matching wait that appeared at the same address.
fn futex2WakeJob(ptr: *const u32) void {
    const flags = os.linux.FUTEX2_FLAGS{ .size = .U32, .private = true };
    _ = os.linux.futex2_wake(ptr, std.math.maxInt(u32), 1, flags);
    _ = os.linux.futex_3arg(ptr, .{ .cmd = .WAKE, .private = true }, 1);
}

test "hash computes the same CID as hashCompute" {
    if (builtin.single_threaded) return error.SkipZigTest;
    if (std.Io.Evented == void) return error.SkipZigTest;

    var ev: std.Io.Evented = undefined;
    try ev.init(std.testing.allocator, .{});
    defer ev.deinit();
    const io = ev.io();

    const allocator = std.testing.allocator;
    var h = try Hasher.init(allocator, io, 2);
    defer h.deinit();

    const data = "want want want";
    const expected = hashCompute(data);

    var f = h.hash(io, data);
    const got = f.await(io);
    try std.testing.expectEqual(expected, got);
}

test "hash handles many concurrent submissions" {
    if (builtin.single_threaded) return error.SkipZigTest;
    if (std.Io.Evented == void) return error.SkipZigTest;

    // Use a real io_uring (Io.Evented) backend directly: the Threaded test
    // backend (std.testing.io) mis-handles futures whose result is u256 (a
    // 32-byte aligned CID) on Zig 0.17. Evented is what the application uses.
    var ev: std.Io.Evented = undefined;
    try ev.init(std.testing.allocator, .{});
    defer ev.deinit();
    const io = ev.io();

    const allocator = std.testing.allocator;
    var pool = std.heap.ArenaAllocator.init(allocator);
    defer pool.deinit();
    const a = pool.allocator();

    var h = try Hasher.init(a, io, 4);
    defer h.deinit();

    const datas = [_][]const u8{ "a", "bb", "ccc", "dddd", "eeeee" };
    var futures: [datas.len]std.Io.Future(CID) = undefined;
    for (datas, 0..) |d, i| futures[i] = h.hash(io, d);
    var results: [datas.len]CID = undefined;
    for (&futures, 0..) |*f, i| results[i] = f.await(io);
    for (datas, 0..) |d, i| {
        try std.testing.expectEqual(hashCompute(d), results[i]);
    }
}