const std = @import("std");
const sys = @import("sys.zig");
const jobs = @import("job.zig");
const myc = @import("mycelium");

/// Outcome is the shared, race-free result of computing one Task: either the
/// Job's Result (ok, or a marshalled application error) or a system error that
/// bubbled out of the executor. It is a plain union rather than an error union
/// so that `Entry.wait` can itself return `Cancelable!Outcome`; Zig forbids
/// nesting an error union inside an error union.
pub const Outcome = union(enum) {
    result: jobs.Result,
    failure: anyerror,

    /// from lifts a `anyerror!jobs.Result` returned by an executor into the
    /// shared Outcome form.
    pub fn from(r: anyerror!jobs.Result) Outcome {
        return if (r) |v| .{ .result = v } else |e| .{ .failure = e };
    }

    /// toResult lowers an Outcome back into the `anyerror!jobs.Result` shape an
    /// executor returns.
    pub fn toResult(self: Outcome) anyerror!jobs.Result {
        return switch (self) {
            .result => |v| v,
            .failure => |e| e,
        };
    }
};

/// SingleFlight collapses concurrent computations of the same Task into one.
/// The first caller for a Task is its leader: it computes the outcome and
/// publishes it. Later callers are followers: they block until the leader
/// publishes, then receive the identical outcome. Distinct Tasks are
/// independent; they contend only for the brief global map lock, never for the
/// duration of a computation.
pub const SingleFlight = struct {
    alloc: std.mem.Allocator,
    // mutex guards `inflight` and every Call.refs. It is held only across O(1)
    // map/refcount operations, never while a leader computes.
    mutex: std.Io.Mutex = .init,
    inflight: std.HashMapUnmanaged(jobs.Task, *Call, KeyContext, 80) = .{},

    /// KeyContext hashes and compares Tasks by `myc.asBytes`, the same
    /// canonical image the persistent Cache uses as its LMDB key, so
    /// single-flight and caching agree on what "the same Task" means. That
    /// image excludes the trailing padding `@sizeOf(Task)` carries, so two
    /// independently built identical Tasks key the same.
    const KeyContext = struct {
        pub fn hash(_: KeyContext, key: jobs.Task) u64 {
            var k = key;
            return std.hash.Wyhash.hash(0, myc.asBytes(jobs.Task, &k));
        }

        pub fn eql(_: KeyContext, a: jobs.Task, b: jobs.Task) bool {
            var aa = a;
            var bb = b;
            return std.mem.eql(u8, myc.asBytes(jobs.Task, &aa), myc.asBytes(jobs.Task, &bb));
        }
    };

    /// Call is the rendezvous for one in-flight Task. It is reference-counted:
    /// `refs` counts every caller (leader and followers) currently holding it.
    /// The last holder to call `release` removes it from the map and frees it,
    /// so a follower that joined before the leader finished never observes a
    /// freed Call.
    const Call = struct {
        flight: *SingleFlight,
        key: jobs.Task,
        // refs is guarded by flight.mutex.
        refs: usize = 1,
        // event is one-shot: once the leader publishes, it stays set and every
        // waiter (current or future) observes the outcome. Its release/acquire
        // ordering publishes `outcome` to the waiters.
        event: std.Io.Event = .unset,
        // outcome is valid only once `event` is set.
        outcome: Outcome = undefined,
    };

    /// Entry is a caller's handle on an in-flight Task. Every path that calls
    /// `begin` must eventually call `release` exactly once (typically via
    /// `defer`). A leader must additionally call `publish` exactly once.
    pub const Entry = struct {
        call: *Call,
        leader: bool,

        /// wait blocks until the leader publishes, then returns the shared
        /// outcome. If the waiting caller's own task is canceled, it returns
        /// error.Canceled without disturbing the leader or other followers.
        pub fn wait(self: Entry, io: std.Io) std.Io.Cancelable!Outcome {
            try self.call.event.wait(io);
            return self.call.outcome;
        }

        /// publish records the leader's outcome and wakes all followers. Must
        /// be called exactly once, by the leader only, before release.
        pub fn publish(self: Entry, io: std.Io, outcome: Outcome) void {
            self.call.outcome = outcome;
            self.call.event.set(io);
        }

        /// release drops this caller's reference. The last reference removes
        /// the Call from the map and frees it. Any holder may release in any
        /// order: a follower that wakes first can remove the entry, and the
        /// leader's later release then just drops the final reference.
        pub fn release(self: Entry, io: std.Io) void {
            const flight = self.call.flight;
            flight.mutex.lockUncancelable(io);
            defer flight.mutex.unlock(io);

            if (flight.inflight.get(self.call.key)) |c| {
                if (c == self.call) _ = flight.inflight.remove(self.call.key);
            }
            self.call.refs -= 1;
            if (self.call.refs == 0) flight.alloc.destroy(self.call);
        }
    };

    pub fn init(alloc: std.mem.Allocator) SingleFlight {
        return .{ .alloc = alloc };
    }

    /// deinit frees the map. All in-flight calls must have completed (every
    /// begin released) before this is called; the executor guarantees this by
    /// deinitializing only after all jobs have finished.
    pub fn deinit(self: *SingleFlight) void {
        std.debug.assert(self.inflight.count() == 0);
        self.inflight.deinit(self.alloc);
    }

    /// begin joins the in-flight computation for `key`, or starts one. The
    /// returned Entry is a leader when it created the computation and a
    /// follower when it joined an existing one.
    pub fn begin(self: *SingleFlight, io: std.Io, key: jobs.Task) !Entry {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.inflight.get(key)) |call| {
            call.refs += 1;
            return .{ .call = call, .leader = false };
        }

        const call = try self.alloc.create(Call);
        errdefer self.alloc.destroy(call);
        call.* = .{ .flight = self, .key = key };
        try self.inflight.put(self.alloc, key, call);
        return .{ .call = call, .leader = true };
    }
};

/// testTask builds a distinct Task for a given tag. Only the op name's low
/// byte varies, which is enough for the byte-keyed map to distinguish tasks.
fn testTask(tag: u256) jobs.Task {
    var t = std.mem.zeroes(jobs.Task);
    t.op_name.buf.slots = @truncate(tag);
    t.op_name.len = 1;
    return t;
}

fn testOk() Outcome {
    return .{ .result = .{ .ok = .{ .value = std.mem.zeroes(myc.AnyValue) } } };
}

test "leader publishes; follower receives the same outcome" {
    const io = std.testing.io;
    var sf = SingleFlight.init(std.testing.allocator);
    defer sf.deinit();

    const key = testTask(1);

    const leader = try sf.begin(io, key);
    try std.testing.expect(leader.leader);

    const follower = try sf.begin(io, key);
    try std.testing.expect(!follower.leader);

    // The leader may release before the follower wakes; the follower still
    // holds a reference so the Call stays alive.
    leader.publish(io, testOk());
    leader.release(io);

    const out = try follower.wait(io);
    switch (out) {
        .result => {},
        .failure => return error.UnexpectedFailure,
    }
    follower.release(io);
}

test "distinct keys are independent leaders" {
    const io = std.testing.io;
    var sf = SingleFlight.init(std.testing.allocator);
    defer sf.deinit();

    const a = try sf.begin(io, testTask(1));
    const b = try sf.begin(io, testTask(2));
    defer a.release(io);
    defer b.release(io);

    try std.testing.expect(a.leader);
    try std.testing.expect(b.leader);
}

test "a later begin after completion starts a new leader" {
    const io = std.testing.io;
    var sf = SingleFlight.init(std.testing.allocator);
    defer sf.deinit();

    const key = testTask(7);

    const first = try sf.begin(io, key);
    try std.testing.expect(first.leader);
    first.publish(io, testOk());
    first.release(io);

    const second = try sf.begin(io, key);
    try std.testing.expect(second.leader);
    second.publish(io, testOk());
    second.release(io);
}

test "leader failure is shared with followers" {
    const io = std.testing.io;
    var sf = SingleFlight.init(std.testing.allocator);
    defer sf.deinit();

    const key = testTask(9);
    const leader = try sf.begin(io, key);
    const follower = try sf.begin(io, key);
    defer follower.release(io);

    leader.publish(io, .{ .failure = error.Canceled });
    leader.release(io);

    const out = try follower.wait(io);
    switch (out) {
        .result => return error.UnexpectedResult,
        .failure => |e| try std.testing.expectEqual(error.Canceled, e),
    }
}

// WorkerCtx drives one caller of a shared key: the leader increments `runs`,
// waits for every follower to join (via `gate`), then publishes; followers
// count themselves and the last one opens the gate.
const WorkerCtx = struct {
    sf: *SingleFlight,
    key: jobs.Task,
    io: std.Io,
    runs: *std.atomic.Value(u32),
    joined: *std.atomic.Value(u32),
    gate: *std.Io.Event,
    total: u32,

    fn run(ctx: WorkerCtx) anyerror!void {
        const entry = try ctx.sf.begin(ctx.io, ctx.key);
        defer entry.release(ctx.io);

        if (!entry.leader) {
            const n = ctx.joined.fetchAdd(1, .acq_rel) + 1;
            if (n == ctx.total - 1) ctx.gate.set(ctx.io);
            _ = try entry.wait(ctx.io);
            return;
        }

        _ = ctx.runs.fetchAdd(1, .acq_rel);
        try ctx.gate.wait(ctx.io);
        entry.publish(ctx.io, testOk());
    }
};

test "concurrent callers of one key compute once" {
    const io = std.testing.io;
    var sf = SingleFlight.init(std.testing.allocator);
    defer sf.deinit();

    const total = 8;
    var runs = std.atomic.Value(u32).init(0);
    var joined = std.atomic.Value(u32).init(0);
    var gate: std.Io.Event = .unset;

    var futures: [total]std.Io.Future(anyerror!void) = undefined;
    const ctx = WorkerCtx{
        .sf = &sf,
        .key = testTask(42),
        .io = io,
        .runs = &runs,
        .joined = &joined,
        .gate = &gate,
        .total = total,
    };
    for (&futures) |*f| f.* = std.Io.async(io, WorkerCtx.run, .{ctx});
    for (&futures) |*f| try f.await(io);

    try std.testing.expectEqual(@as(u32, 1), runs.load(.acquire));
}
