const std = @import("std");
const builtin = @import("builtin");

/// Resource identifies a class of limited resource that Jobs contend for.
/// memory is measured in bytes; cpu in microseconds per second.
pub const Resource = enum {
    memory,
    cpu,
};

/// Cost is a set of resource amounts. It is used both as a Job's
/// spawn-time budget and as the amount an executor claims. A budget is a
/// ceiling: a Job may use less than (but never more than) its budget.
pub const Cost = struct {
    /// memory is a byte ceiling.
    memory: u64 = 0,
    /// cpu is a CPU bandwidth ceiling in microseconds per second, the unit
    /// systemd's CPUQuotaPerSecUSec property and cgroup v2's cpu.max use. One
    /// full core is `cpu_per_core` (1_000_000); values may exceed it, so
    /// 2_000_000 is two cores.
    cpu: u64 = 0,
    /// timeout is a wall-clock ceiling in seconds on how long a Job may
    /// run. A Job running longer than this is cancelled automatically. Zero
    /// means no ceiling: the Job runs until it finishes or is cancelled.
    timeout: u64 = 0,

    /// min returns a new cost which is the dimension-wise minimum.
    pub fn min(a: Cost, b: Cost) Cost {
        // A zero timeout is no ceiling, so it must not win the minimum: only a
        // nonzero timeout narrows the other. Memory and cpu have no "unset"
        // value, so their zero is literal.
        const timeout: u64 = if (a.timeout == 0)
            b.timeout
        else if (b.timeout == 0)
            a.timeout
        else
            @min(a.timeout, b.timeout);
        return .{
            .memory = @min(a.memory, b.memory),
            .cpu = @min(a.cpu, b.cpu),
            .timeout = timeout,
        };
    }
};

/// cpu_per_core is one core's CPU bandwidth (100%) in microseconds per second.
/// It is the unit systemd and the kernel's cpu.max use, and the multiplier
/// that lets a budget span multiple cores.
pub const cpu_per_core: u64 = 1_000_000;

/// hostCost returns the host's total memory and CPU bandwidth. It is a
/// policy-free query: the caller decides what fraction to grant a root job.
/// The CLI applies the 75% default (or a configured `.budget`) in
/// src/cmd/config.zig; tests and embedders that do not need a host-derived
/// budget pass an explicit Cost instead.
pub fn hostCost() !Cost {
    const cpus: u64 = @intCast(try std.Thread.getCpuCount());
    return .{
        .memory = try std.process.totalSystemMemory(),
        .cpu = cpus * cpu_per_core,
    };
}

/// roundCpuQuota rounds a CPU quota up to the next 10_000 microseconds per
/// second (1%). systemd normalizes CPUQuota to whole percentages, so rounding
/// keeps the value the kernel enforces equal to the value we requested.
pub fn roundCpuQuota(quota: u64) u64 {
    return (quota + 9_999) / 10_000 * 10_000;
}

/// host_executor_reserve is the fixed host-scratch allowance an executor keeps
/// under a Job's budget for its own process: spawning the VMM, staging the
/// task's inputs, collecting the output, and cleanup all run on the host, so
/// the container or guest gets the budget minus this reserve.
pub const host_executor_reserve: u64 = 512 << 20;

/// executorClaim returns the resources an executor reserves from a Job's
/// budget for its container or guest. It leaves a fixed host-scratch allowance
/// (`host_executor_reserve`) under the Job budget for Ctx.allocator, capped at
/// half the budget so a small budget still gives the container or guest room;
/// a percentage reserve shrinks to nothing on a small budget, which is exactly
/// when the host still needs room to spawn the VMM and stage inputs. CPU is not
/// host-allocated, so it is passed on whole.
pub fn executorClaim(budget: Cost) Cost {
    const reserve = @min(host_executor_reserve, budget.memory / 2);
    return .{
        .memory = budget.memory -| reserve,
        .cpu = budget.cpu,
        .timeout = budget.timeout,
    };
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
    /// request would not exhaust the budget.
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
/// budget. It tracks how much of that Job's budget its subtree currently holds;
/// a claim walks from the root down, acquiring on every job on the path.
pub const ResourceSet = struct {
    memory: Semaphore,
    cpu: Semaphore,

    pub fn init(io: std.Io, budget: Cost) ResourceSet {
        return .{
            .memory = Semaphore.init(io, budget.memory),
            .cpu = Semaphore.init(io, budget.cpu),
        };
    }

    /// acquire reserves `amount` from every resource pool. Amounts are taken
    /// in a fixed order (memory before cpu), and all acquirers use the same
    /// order, so two contenders for the same pools cannot deadlock. If a later
    /// acquire is cancelled, the earlier reservations are released.
    pub fn acquire(self: *ResourceSet, amount: Cost) std.Io.Cancelable!void {
        try self.memory.acquire(amount.memory);
        errdefer self.memory.release(amount.memory);
        try self.cpu.acquire(amount.cpu);
    }

    /// tryAcquire reserves `amount` from every pool without blocking. It
    /// reports whether the whole amount was reserved; a false return leaves
    /// every pool unchanged.
    pub fn tryAcquire(self: *ResourceSet, amount: Cost) bool {
        if (!self.memory.tryAcquire(amount.memory)) return false;
        if (!self.cpu.tryAcquire(amount.cpu)) {
            self.memory.release(amount.memory);
            return false;
        }
        return true;
    }

    pub fn release(self: *ResourceSet, amount: Cost) void {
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

test "resource set tracks a job's budget" {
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

test "roundCpuQuota rounds up to whole percent" {
    try std.testing.expectEqual(@as(u64, 1_000_000), roundCpuQuota(1_000_000));
    try std.testing.expectEqual(@as(u64, 1_000_000), roundCpuQuota(999_999));
    try std.testing.expectEqual(@as(u64, 10_000), roundCpuQuota(1));
}

test "cost min narrows every dimension with zero timeout meaning no ceiling" {
    const a = Cost{ .memory = 1 << 30, .cpu = 4 * cpu_per_core, .timeout = 60 };
    const b = Cost{ .memory = 1 << 28, .cpu = cpu_per_core, .timeout = 30 };
    try std.testing.expectEqual(Cost{ .memory = 1 << 28, .cpu = cpu_per_core, .timeout = 30 }, a.min(b));

    // A zero timeout is no ceiling: it yields the other timeout, not zero.
    const no_timeout = Cost{ .timeout = 0 };
    try std.testing.expectEqual(@as(u64, 60), no_timeout.min(a).timeout);
    try std.testing.expectEqual(@as(u64, 60), a.min(no_timeout).timeout);
    try std.testing.expectEqual(@as(u64, 0), no_timeout.min(no_timeout).timeout);

    // Memory and cpu zeros are literal.
    const zeroed = Cost{ .memory = 0, .cpu = 0 };
    try std.testing.expectEqual(@as(u64, 0), a.min(zeroed).memory);
    try std.testing.expectEqual(@as(u64, 0), a.min(zeroed).cpu);
}
