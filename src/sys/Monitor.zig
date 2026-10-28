const std = @import("std");
const sys = @import("root.zig");
const jobs = @import("job.zig");

const Self = @This();

/// refresh_interval_ms is how often a poller walks its subtree while Monitor
/// is still polling-based. The walk is a stand-in for the per-job change
/// notifications sys will eventually push, so subscribers see the same Change
/// stream either way.
const refresh_interval_ms = 10;

/// Subscriber is one registered change callback and its opaque context.
const Subscriber = struct {
    userdata: *anyopaque,
    cb: *const OnChange,
};

/// Change is one observed job-state transition: the job, its current info, and
/// the status it held at the previous observation (null the first time the job
/// is seen, so a subscriber can replay every transition the job has reached).
pub const Change = struct {
    job: *sys.Job,
    info: sys.JobInfo,
    from: ?jobs.JobState,
};

/// OnChange is the callback a subscriber registers. It runs on Monitor's poll
/// fiber (or eventually the job system's notification fiber), so it must not
/// block for long and must synchronize its own state.
pub const OnChange = fn (userdata: *anyopaque, change: Change) void;

io: std.Io,
/// alloc backs on_change, pollers, and statuses. It is owned by Monitor and
/// freed in deinit. The collections below are unmanaged on purpose: their
/// allocators are supplied at each call (self.alloc.allocator()), so the arena
/// copy stored here is the one that actually owns the memory.
alloc: std.heap.ArenaAllocator,
on_change: std.ArrayListUnmanaged(Subscriber) = .empty,
pollers: std.AutoHashMapUnmanaged(*sys.Job, std.Io.Future(void)) = .empty,
/// statuses remembers the last status emitted per job so a poll only fires a
/// Change when the job actually advanced.
statuses: std.AutoHashMapUnmanaged(*sys.Job, jobs.JobState) = .empty,
mutex: std.Io.Mutex = .init,

pub fn init(io: std.Io, a: std.heap.ArenaAllocator) Self {
    return .{ .io = io, .alloc = a };
}

/// deinit stops every poller and waits for it to return before releasing the
/// arena. After deinit returns no callback will be called again.
pub fn deinit(self: *Self) void {
    var it = self.pollers.valueIterator();
    while (it.next()) |fut| {
        fut.cancel(self.io);
        fut.await(self.io);
    }
    self.alloc.deinit();
}

/// addJob starts monitoring this Job and all of its children. Call onChange
/// before addJob: the subscriber list is not mutated while pollers run.
pub fn addJob(self: *Self, job: *sys.Job) !void {
    var fut = self.io.async(poller, .{ self, job });
    self.pollers.put(self.alloc.allocator(), job, fut) catch |err| {
        fut.cancel(self.io);
        fut.await(self.io);
        return err;
    };
}

fn poller(self: *Self, root: *sys.Job) void {
    while (true) {
        std.Io.checkCancel(self.io) catch return;
        var scratch = std.heap.ArenaAllocator.init(self.alloc.child_allocator);
        defer scratch.deinit();
        self.walk(scratch.allocator(), root);
        std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(refresh_interval_ms), .awake) catch return;
    }
}

/// walk visits `job` then its descendants. The child list is copied under the
/// children lock into the per-tick scratch arena, so the walk never races a
/// concurrent append.
fn walk(self: *Self, scratch: std.mem.Allocator, job: *sys.Job) void {
    self.emitIfChanged(job);
    const kids = childrenOf(scratch, self.io, job) catch return;
    for (kids) |kid| self.walk(scratch, kid);
}

/// emitIfChanged fires the registered callbacks once for a job whose lifecycle
/// status advanced since the last poll. A job seen for the first time reports
/// from = null with its current state, letting the subscriber replay every
/// transition the job has already reached.
fn emitIfChanged(self: *Self, job: *sys.Job) void {
    const info = job.info();
    const status: jobs.JobState = std.meta.activeTag(info.state);

    self.mutex.lockUncancelable(self.io);
    const prior = self.statuses.get(job);
    if (prior != null and prior.? == status) {
        self.mutex.unlock(self.io);
        return;
    }
    self.statuses.put(self.alloc.allocator(), job, status) catch {
        self.mutex.unlock(self.io);
        return;
    };
    self.mutex.unlock(self.io);

    const change = Change{ .job = job, .info = info, .from = prior };
    for (self.on_change.items) |sub| sub.cb(sub.userdata, change);
}

fn childrenOf(alloc: std.mem.Allocator, io: std.Io, job: *sys.Job) ![]*sys.Job {
    job.children_lock.lockUncancelable(io);
    defer job.children_lock.unlock(io);
    const ch = job.children orelse return &.{};
    const n = ch.jobs.items.len;
    if (n == 0) return &.{};
    const kids = try alloc.alloc(*sys.Job, n);
    @memcpy(kids, ch.jobs.items);
    return kids;
}

/// onChange registers a callback with its opaque context. The callback fires
/// whenever a monitored job changes state.
pub fn onChange(self: *Self, userdata: *anyopaque, cb: *const OnChange) !void {
    try self.on_change.append(self.alloc.allocator(), .{ .userdata = userdata, .cb = cb });
}

// -- tests ---------------------------------------------------------------

const testing = std.testing;

test "registering a subscriber and deinitializing is clean" {
    const m = try testing.allocator.create(Self);
    defer testing.allocator.destroy(m);

    m.* = Self.init(sys.testIo(), std.heap.ArenaAllocator.init(testing.allocator));
    try m.onChange(@ptrCast(m), struct {
        fn cb(_: *anyopaque, _: Change) void {}
    }.cb);

    // Force addJob (and therefore poller) to be analyzed.
    _ = &Self.addJob;

    m.deinit();
}
