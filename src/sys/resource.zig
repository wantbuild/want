const std = @import("std");
const builtin = @import("builtin");

/// Resource identifies a class of limited resource that Jobs contend for.
/// memory is measured in bytes.
pub const Resource = enum {
    memory,
};

/// Resources is a set of resource amounts. It is used both as a Job's
/// spawn-time limit and as the amount an executor claims. A limit is a
/// ceiling: a Job may use less than (but never more than) its limit.
pub const Resources = struct {
    memory: u64 = 0,
};

/// systemLimit returns about 75% of the host's total memory, used as the
/// ceiling for a root job. It is read from the system rather than hard-coded,
/// so a root build may use most of the machine without exhausting it.
pub fn systemLimit() !Resources {
    const total = try std.process.totalSystemMemory();
    return .{ .memory = total / 4 * 3 };
}

/// Semaphore is a weighted counting semaphore. Unlike std.Io.Semaphore, which
/// grants exactly one permit per wait, it reserves an arbitrary `amount`
/// atomically, which memory (bytes) requires: a claim must hold its entire
/// amount or none of it. Waiters block until `used + amount` fits within
/// `capacity`. Permits are fungible, so release broadcasts rather than signals:
/// a single signal could wake a waiter whose larger request still does not fit,
/// leaving a ready waiter asleep.
pub const Semaphore = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    capacity: u64,
    used: u64 = 0,

    pub fn init(io: std.Io, capacity: u64) Semaphore {
        return .{ .io = io, .capacity = capacity };
    }

    /// acquire blocks until `amount` can be reserved, then reserves it.
    /// Cancellation is a wait cancellation and leaves `used` unchanged: no
    /// partial reservation is ever held. An `amount` larger than the whole
    /// pool is clamped to the pool so a single claim can still make progress.
    pub fn acquire(self: *Semaphore, amount: u64) std.Io.Cancelable!void {
        const want = self.clamp(amount);
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        while (self.used + want > self.capacity) try self.cond.wait(self.io, &self.mutex);
        self.used += want;
    }

    /// release returns `amount` to the pool and wakes waiters. It locks
    /// uncancelably so a reservation is never leaked while the releasing Job is
    /// itself being cancelled.
    pub fn release(self: *Semaphore, amount: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.used -= @min(self.clamp(amount), self.used);
        self.cond.broadcast(self.io);
    }

    fn clamp(self: Semaphore, amount: u64) u64 {
        if (amount <= self.capacity) return amount;
        if (comptime !builtin.is_test) {
            std.log.warn("resource: request {d} exceeds capacity {d}; clamping", .{ amount, self.capacity });
        }
        return self.capacity;
    }
};

/// ResourceSet is one Semaphore per Resource, with capacity equal to a Job's
/// limit. It tracks how much of that Job's budget its subtree currently holds;
/// a claim walks from the root down, acquiring on every job on the path.
pub const ResourceSet = struct {
    memory: Semaphore,

    pub fn init(io: std.Io, limit: Resources) ResourceSet {
        return .{ .memory = Semaphore.init(io, limit.memory) };
    }

    pub fn acquire(self: *ResourceSet, amount: Resources) std.Io.Cancelable!void {
        try self.memory.acquire(amount.memory);
    }

    pub fn release(self: *ResourceSet, amount: Resources) void {
        self.memory.release(amount.memory);
    }
};

test "weighted acquire and release track capacity" {
    var sem = Semaphore.init(std.testing.io, 1000);
    try sem.acquire(600);
    try std.testing.expectEqual(@as(u64, 600), sem.used);
    try sem.acquire(400);
    try std.testing.expectEqual(@as(u64, 1000), sem.used);
    sem.release(400);
    try std.testing.expectEqual(@as(u64, 600), sem.used);
    sem.release(600);
    try std.testing.expectEqual(@as(u64, 0), sem.used);
}

test "acquire blocks until capacity is released" {
    const io = std.testing.io;
    var sem = Semaphore.init(io, 100);

    // Hold most of the pool so a second 80-byte request cannot fit.
    try sem.acquire(80);

    const Worker = struct {
        sem: *Semaphore,
        acquired: *std.atomic.Value(bool),

        fn run(self: @This()) anyerror!void {
            try self.sem.acquire(80);
            self.acquired.store(true, .release);
            self.sem.release(80);
        }
    };

    var acquired = std.atomic.Value(bool).init(false);
    var future = std.Io.async(io, Worker.run, .{Worker{ .sem = &sem, .acquired = &acquired }});
    defer future.cancel(io) catch {};

    // Let the worker run until it parks in acquire, then confirm it is blocked.
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    try std.testing.expect(!acquired.load(.acquire));

    // Releasing the held amount lets the waiter reserve and finish.
    sem.release(80);
    try future.await(io);
    try std.testing.expect(acquired.load(.acquire));
}

test "resource set tracks a job's limit" {
    var set = ResourceSet.init(std.testing.io, .{ .memory = 1 << 20 });
    try set.acquire(.{ .memory = 4096 });
    try std.testing.expectEqual(@as(u64, 4096), set.memory.used);
    set.release(.{ .memory = 4096 });
    try std.testing.expectEqual(@as(u64, 0), set.memory.used);
}
