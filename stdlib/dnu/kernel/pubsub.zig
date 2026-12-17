//! pubsub is a fixed-size publish/subscribe log keyed by hardware addresses.
//!
//! A PubSub owns a fixed array of buckets. Each bucket has its own spin lock,
//! a wrapping u64 sequence counter, a fixed sliding-window ring of
//! `(hardware address, source, remaining wakeups)`, and an intrusive list of
//! fixed waiter nodes. Nothing in a PubSub allocates or grows.
//!
//! Waiters live in the VMEnv control blocks, so linking one costs no kernel
//! allocation and no memory beyond the fixed watcher slot. Publishers walk only
//! the waiter list of a bucket to build an exact core wake mask; they never
//! walk the environment table.
//!
//! Readers keep a per-subscription u64 sequence cursor. Sequence arithmetic is
//! modular: a reader computes `seq -% cursor`; if that distance exceeds the
//! ring length (including after a sequence wrap), the reader is considered to
//! have fallen behind and must re-check its actual watched values and retrack
//! the current sequence.

const std = @import("std");
const mach = @import("dnu/mach");

pub const max_cores = 8;
pub const default_bucket_count = 256;
pub const default_ring_len = 8;

const Spin = struct {
    mu: std.atomic.Mutex = .unlocked,

    fn lock(self: *Spin) void {
        while (!self.mu.tryLock()) {
            mach.serviceTlbShootdown();
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *Spin) void {
        self.mu.unlock();
    }
};

pub fn PubSub(comptime bucket_count: usize, comptime ring_len: usize) type {
    comptime {
        if (bucket_count == 0 or !std.math.isPowerOfTwo(bucket_count))
            @compileError("PubSub bucket_count must be a power of two");
        if (bucket_count > 65536)
            @compileError("PubSub bucket_count must fit in a waiter bucket index");
        if (ring_len == 0 or !std.math.isPowerOfTwo(ring_len))
            @compileError("PubSub ring_len must be a power of two");
    }

    return struct {
        const Self = @This();
        const ring_mask: u64 = ring_len - 1;
        const bucket_mask: u64 = bucket_count - 1;

        /// Waiter is one intrusive subscription node. The kernel embeds one in
        /// each fixed watcher slot (and one for an ecall dependency), so the
        /// node's lifetime is the environment control page's lifetime.
        pub const Waiter = struct {
            next: ?*Waiter = null,
            addr: u64 = 0,
            bucket: u16 = 0,
            wake_mask: u16 = 0,
        };

        const Bucket = struct {
            mu: Spin = .{},
            seq: u64 = 0,
            addrs: [ring_len]u64 = @splat(0),
            sources: [ring_len]u32 = @splat(0),
            wake_limits: [ring_len]u32 = @splat(0),
            head: ?*Waiter = null,
        };

        buckets: [bucket_count]Bucket = @splat(.{}),

        pub fn init(self: *Self) void {
            self.* = .{};
        }

        pub const PublishResult = struct {
            wake_mask: u16 = 0,
            max_cores: u8 = 0,
        };

        pub const PeekResult = enum {
            none,
            hit,
            overflow,
        };

        fn bucketIndex(addr: u64) usize {
            return @intCast(hashAddr(addr) & bucket_mask);
        }

        fn hashAddr(addr: u64) u64 {
            var x = addr;
            x ^= x >> 30;
            x *%= 0xbf58_476d_1ce4_e5b9;
            x ^= x >> 27;
            x *%= 0x94d0_49bb_1331_11eb;
            x ^= x >> 31;
            return x;
        }

        /// subscribe inserts `node` into the bucket for `addr`, recording which
        /// cores should be interrupted when the address is published. The mask
        /// can name several cores because an environment may run as a cause on
        /// a core other than the one holding its schedule slot.
        pub fn subscribe(self: *Self, node: *Waiter, addr: u64, wake_mask: u16) void {
            const idx = bucketIndex(addr);
            node.addr = addr;
            node.bucket = @intCast(idx);
            node.wake_mask = wake_mask & @as(u16, (@as(u32, 1) << max_cores) - 1);
            const b = &self.buckets[idx];
            b.mu.lock();
            defer b.mu.unlock();
            node.next = b.head;
            b.head = node;
        }

        /// unsubscribe removes `node` from its bucket's waiter list. The caller
        /// owns the node and keeps it alive until this returns.
        pub fn unsubscribe(self: *Self, node: *Waiter) void {
            const b = &self.buckets[node.bucket];
            b.mu.lock();
            defer b.mu.unlock();
            var link: *?*Waiter = &b.head;
            while (link.*) |cur| {
                if (cur == node) {
                    link.* = cur.next;
                    node.next = null;
                    return;
                }
                link = &cur.next;
            }
        }

        /// seqOf snapshots the current sequence for `addr`'s bucket.
        pub fn seqOf(self: *Self, addr: u64) u64 {
            const b = &self.buckets[bucketIndex(addr)];
            b.mu.lock();
            defer b.mu.unlock();
            return b.seq;
        }

        /// lastSource returns the most recent publisher identity for `addr`
        /// still in the ring, or zero when none is known.
        pub fn lastSource(self: *Self, addr: u64) u32 {
            const b = &self.buckets[bucketIndex(addr)];
            b.mu.lock();
            defer b.mu.unlock();
            const seq = b.seq;
            var n: u64 = 0;
            while (n < ring_len and n < seq) : (n += 1) {
                const idx: usize = @intCast((seq - n) & ring_mask);
                if (b.addrs[idx] == addr) return b.sources[idx];
            }
            return 0;
        }

        /// publish appends one event for `addr` and returns which cores have a
        /// waiter on the exact address. The event keeps `max_wake` wake claims;
        /// a blocked environment claims one when it services its watches.
        pub fn publish(self: *Self, addr: u64, max_wake: u32, source: u32) PublishResult {
            if (max_wake == 0) return .{};
            const core_cap: u8 = @intCast(@min(max_wake, @as(u32, max_cores)));
            const b = &self.buckets[bucketIndex(addr)];
            b.mu.lock();
            defer b.mu.unlock();
            b.seq +%= 1;
            const idx: usize = @intCast(b.seq & ring_mask);
            b.addrs[idx] = addr;
            b.sources[idx] = source;
            b.wake_limits[idx] = max_wake;

            // Exact core wake mask from the intrusive waiter list. This is
            // bounded by the fixed waiter slots in this bucket and never scans
            // unrelated environments.
            var wake_mask: u16 = 0;
            var node = b.head;
            while (node) |n| : (node = n.next) {
                if (n.addr == addr) wake_mask |= n.wake_mask;
            }
            return .{ .wake_mask = wake_mask, .max_cores = core_cap };
        }

        fn claimAt(self: *Self, idx: usize, addr: u64, cursor: *u64, source: *u32) PeekResult {
            const b = &self.buckets[idx];
            b.mu.lock();
            defer b.mu.unlock();
            const seq = b.seq;
            const delta = seq -% cursor.*;
            if (delta == 0) return .none;
            if (delta > ring_len) {
                cursor.* = seq;
                source.* = 0;
                return .overflow;
            }
            var hit = false;
            var s: u64 = cursor.* +% 1;
            while (s != seq +% 1) : (s +%= 1) {
                const slot: usize = @intCast(s & ring_mask);
                if (b.addrs[slot] != addr) continue;
                if (b.wake_limits[slot] == 0) continue;
                b.wake_limits[slot] -= 1;
                source.* = b.sources[slot];
                hit = true;
                break;
            }
            cursor.* = seq;
            return if (hit) .hit else .none;
        }

        /// claim consumes (via `cursor`) all events currently in the bucket's
        /// window. If one matches `addr` and still has wakeups left, it claims
        /// one and reports `.hit` with its source. Falling behind the window
        /// reports `.overflow` so the reader re-checks its watches and retracks.
        pub fn claim(self: *Self, addr: u64, cursor: *u64, source: *u32) PeekResult {
            return self.claimAt(bucketIndex(addr), addr, cursor, source);
        }

        /// claimNode is claim using the bucket index already cached in a
        /// waiter node by subscribe, avoiding a rehash on the hot path.
        pub fn claimNode(self: *Self, node: *const Waiter, cursor: *u64, source: *u32) PeekResult {
            return self.claimAt(node.bucket, node.addr, cursor, source);
        }

        /// syncCursor reports the bucket's current sequence without scanning
        /// its ring. Used when a reader must retrack after an overflow.
        pub fn syncCursor(self: *Self, addr: u64, cursor: *u64) void {
            cursor.* = self.seqOf(addr);
        }

        pub fn bucketCount() usize {
            return bucket_count;
        }

        pub fn ringLen() usize {
            return ring_len;
        }
    };
}

test "PubSub ring, sequence wrap, and subscription masks" {
    const testing = std.testing;
    var ps = PubSub(256, 4){};
    ps.init();

    var n3 = @TypeOf(ps).Waiter{};
    var n5 = @TypeOf(ps).Waiter{};
    ps.subscribe(&n3, 0x1000, 1 << 3);
    ps.subscribe(&n5, 0x1000, 1 << 5);
    try testing.expectEqual(@as(u64, 0), ps.seqOf(0x1000));

    var cursor: u64 = ps.seqOf(0x1000);
    var cursor2 = cursor;
    var cursor3 = cursor;
    var source: u32 = 0;

    const r = ps.publish(0x1000, 2, 77);
    try testing.expectEqual(@as(u8, 2), r.max_cores);
    try testing.expectEqual(@as(u16, (1 << 3) | (1 << 5)), r.wake_mask);
    try testing.expectEqual(@as(u64, 1), ps.seqOf(0x1000));
    try testing.expectEqual(@as(@TypeOf(ps.claim(0x1000, &cursor, &source)), .hit), ps.claim(0x1000, &cursor, &source));
    try testing.expectEqual(@as(u32, 77), source);
    try testing.expectEqual(@as(@TypeOf(cursor), 1), cursor);
    try testing.expectEqual(@as(@TypeOf(ps.claimNode(&n3, &cursor2, &source)), .hit), ps.claimNode(&n3, &cursor2, &source));
    // No wakeups remain on the event for a third waiter.
    try testing.expectEqual(@as(@TypeOf(ps.claim(0x1000, &cursor3, &source)), .none), ps.claim(0x1000, &cursor3, &source));
    try testing.expectEqual(@as(@TypeOf(cursor3), 1), cursor3);
    try testing.expectEqual(@as(u32, 77), ps.lastSource(0x1000));

    // Fill past the window: reader falls behind.
    var i: usize = 0;
    while (i < 5) : (i += 1) _ = ps.publish(0x2000, 1, 9);
    var c2: u64 = 0;
    try testing.expectEqual(@as(@TypeOf(ps.claim(0x2000, &c2, &source)), .overflow), ps.claim(0x2000, &c2, &source));
    try testing.expectEqual(@as(u64, 5), c2);

    ps.unsubscribe(&n3);
    ps.unsubscribe(&n5);
}

test "PubSub wakes only cores waiting on the exact address" {
    const testing = std.testing;
    var ps = PubSub(256, 4){};
    ps.init();
    var target = @TypeOf(ps).Waiter{};
    var other = @TypeOf(ps).Waiter{};
    ps.subscribe(&target, 0x2000, 1 << 1);
    // Find a second address in the same bucket in order to exercise the
    // collision case.
    var addr: u64 = 0x2004;
    while (@TypeOf(ps).bucketIndex(addr) != @TypeOf(ps).bucketIndex(0x2000)) : (addr += 4) {}
    ps.subscribe(&other, addr, 1 << 2);
    const r = ps.publish(0x2000, 1, 5);
    try testing.expectEqual(@as(u16, 1 << 1), r.wake_mask);
    ps.unsubscribe(&target);
    ps.unsubscribe(&other);
}

test "PubSub sequence wrap behaves like falling behind" {
    const testing = std.testing;
    var ps = PubSub(256, 4){};
    ps.init();
    const idx = @TypeOf(ps).bucketIndex(0xface);
    ps.buckets[idx].seq = std.math.maxInt(u64) - 1;
    var cursor: u64 = ps.buckets[idx].seq;
    var source: u32 = 0;
    _ = ps.publish(0xface, 1, 3);
    _ = ps.publish(0xface, 1, 3);
    try testing.expectEqual(@as(@TypeOf(ps.claim(0xface, &cursor, &source)), .hit), ps.claim(0xface, &cursor, &source));
    try testing.expectEqual(@as(u64, 0), cursor);
}

test "PubSub behind overflow reports overflow after wrap" {
    const testing = std.testing;
    var ps = PubSub(256, 4){};
    ps.init();
    const idx = @TypeOf(ps).bucketIndex(0xbeef);
    ps.buckets[idx].seq = std.math.maxInt(u64) - 1;
    var cursor: u64 = ps.buckets[idx].seq;
    var source: u32 = 0;
    var i: usize = 0;
    while (i < 5) : (i += 1) _ = ps.publish(0xbeef, 1, 0);
    try testing.expectEqual(@as(@TypeOf(ps.claim(0xbeef, &cursor, &source)), .overflow), ps.claim(0xbeef, &cursor, &source));
}
