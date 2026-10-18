const std = @import("std");
const builtin = @import("builtin");

/// Resource identifies a class of limited resource that Jobs contend for.
/// memory is measured in bytes; cpu in microseconds per second.
pub const Resource = enum {
    memory,
    cpu,
};

/// Resources is a set of resource amounts. It is used both as a Job's
/// spawn-time limit and as the amount an executor claims. A limit is a
/// ceiling: a Job may use less than (but never more than) its limit.
pub const Resources = struct {
    /// memory is a byte ceiling.
    memory: u64 = 0,
    /// cpu is a CPU bandwidth ceiling in microseconds per second, the unit
    /// systemd's CPUQuotaPerSecUSec property and cgroup v2's cpu.max use. One
    /// full core is `cpu_per_core` (1_000_000); values may exceed it, so
    /// 2_000_000 is two cores.
    cpu: u64 = 0,
    /// max_duration is a wall-clock ceiling in seconds on how long a Job may
    /// run. A Job running longer than this is cancelled automatically. Zero
    /// means no ceiling: the Job runs until it finishes or is cancelled.
    max_duration: u64 = 0,
};

/// cpu_per_core is one core's CPU bandwidth (100%) in microseconds per second.
/// It is the unit systemd and the kernel's cpu.max use, and the multiplier
/// that lets a limit span multiple cores.
pub const cpu_per_core: u64 = 1_000_000;

/// root_num/root_den is the share of each host resource a root job may use.
/// Memory and CPU both derive from this one rule, so changing it moves both.
const root_num: u64 = 3;
const root_den: u64 = 4;

/// rootShare returns root_num/root_den of `total`. It is the single place the
/// root allocation rule is applied, so memory and CPU stay in step.
fn rootShare(total: u64) u64 {
    return total / root_den * root_num;
}

/// systemLimit returns about 75% of the host's total memory and CPU, used as
/// the ceiling for a root job. It is read from the system rather than
/// hard-coded, so a root build may use most of the machine without exhausting
/// it.
pub fn systemLimit() !Resources {
    const cpus: u64 = @intCast(try std.Thread.getCpuCount());
    return .{
        .memory = rootShare(try std.process.totalSystemMemory()),
        .cpu = rootShare(cpus * cpu_per_core),
    };
}

/// roundCpuQuota rounds a CPU quota up to the next 10_000 microseconds per
/// second (1%). systemd normalizes CPUQuota to whole percentages, so rounding
/// keeps the value the kernel enforces equal to the value we requested.
pub fn roundCpuQuota(quota: u64) u64 {
    return (quota + 9_999) / 10_000 * 10_000;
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

    /// tryAcquire reserves `amount` if it fits, without blocking. It reports
    /// whether the reservation succeeded; a false return leaves `used`
    /// unchanged. The queue uses it to admit a job only when its declared
    /// request would not exhaust the limit.
    pub fn tryAcquire(self: *Semaphore, amount: u64) bool {
        const want = self.clamp(amount);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.used + want > self.capacity) return false;
        self.used += want;
        return true;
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
    cpu: Semaphore,

    pub fn init(io: std.Io, limit: Resources) ResourceSet {
        return .{
            .memory = Semaphore.init(io, limit.memory),
            .cpu = Semaphore.init(io, limit.cpu),
        };
    }

    /// acquire reserves `amount` from every resource pool. Resources are taken
    /// in a fixed order (memory before cpu), and all acquirers use the same
    /// order, so two contenders for the same pools cannot deadlock. If a later
    /// acquire is cancelled, the earlier reservations are released.
    pub fn acquire(self: *ResourceSet, amount: Resources) std.Io.Cancelable!void {
        try self.memory.acquire(amount.memory);
        errdefer self.memory.release(amount.memory);
        try self.cpu.acquire(amount.cpu);
    }

    /// tryAcquire reserves `amount` from every pool without blocking. It
    /// reports whether the whole amount was reserved; a false return leaves
    /// every pool unchanged.
    pub fn tryAcquire(self: *ResourceSet, amount: Resources) bool {
        if (!self.memory.tryAcquire(amount.memory)) return false;
        if (!self.cpu.tryAcquire(amount.cpu)) {
            self.memory.release(amount.memory);
            return false;
        }
        return true;
    }

    pub fn release(self: *ResourceSet, amount: Resources) void {
        self.memory.release(amount.memory);
        self.cpu.release(amount.cpu);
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
    var set = ResourceSet.init(std.testing.io, .{ .memory = 1 << 20, .cpu = 4 * cpu_per_core });
    try set.acquire(.{ .memory = 4096, .cpu = cpu_per_core });
    try std.testing.expectEqual(@as(u64, 4096), set.memory.used);
    try std.testing.expectEqual(@as(u64, cpu_per_core), set.cpu.used);
    set.release(.{ .memory = 4096, .cpu = cpu_per_core });
    try std.testing.expectEqual(@as(u64, 0), set.memory.used);
    try std.testing.expectEqual(@as(u64, 0), set.cpu.used);
}

test "cpu reservations are tracked independently of memory" {
    var set = ResourceSet.init(std.testing.io, .{ .memory = 1 << 20, .cpu = 2 * cpu_per_core });
    try set.acquire(.{ .memory = 512, .cpu = 2 * cpu_per_core });
    try std.testing.expectEqual(@as(u64, 512), set.memory.used);
    try std.testing.expectEqual(@as(u64, 2 * cpu_per_core), set.cpu.used);
    set.release(.{ .memory = 512, .cpu = 2 * cpu_per_core });
    try std.testing.expectEqual(@as(u64, 0), set.memory.used);
    try std.testing.expectEqual(@as(u64, 0), set.cpu.used);
}

test "systemLimit shares one 75% rule across memory and cpu" {
    const limit = try systemLimit();
    const cpus: u64 = @intCast(try std.Thread.getCpuCount());
    const total_mem = try std.process.totalSystemMemory();
    try std.testing.expectEqual(total_mem / 4 * 3, limit.memory);
    try std.testing.expectEqual(cpus * cpu_per_core / 4 * 3, limit.cpu);
}

test "roundCpuQuota rounds up to whole percent" {
    try std.testing.expectEqual(@as(u64, 1_000_000), roundCpuQuota(1_000_000));
    try std.testing.expectEqual(@as(u64, 1_000_000), roundCpuQuota(999_999));
    try std.testing.expectEqual(@as(u64, 10_000), roundCpuQuota(1));
}
