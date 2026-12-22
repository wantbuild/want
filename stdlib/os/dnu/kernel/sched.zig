//! sched is the round-robin compute scheduler.
//!
//! A `ThreadSlice` is a span of a core's compute: `[phase, phase + len)` mod
//! 2^32, where the whole round is 2^32 units. The scheduler stores its
//! assignments in an ordered map keyed by each span's start phase. Spans
//! never overlap: `set` trims whatever the new span lands on to the parts it
//! does not cover, so one identity may end up holding several disjoint spans.
//!
//! A span that wraps past the end of the round is stored as two segments,
//! `[phase, 2^32)` and `[0, end - 2^32)`, so every key in the map names a
//! non-wrapping range. Zero is not a real identity (see `Kernel.nextID`, which
//! starts at 1), so a zero entry would be free; the map only ever holds real
//! identities.
//!
//! The map is the kernel's AVL map (O(log n) worst-case, allocation-free
//! ordered traversal), so next/firstIn/range trimming do not scan every
//! scheduled segment and do not allocate temporary lists.
const std = @import("std");
const svc = @import("dnu/svc");
const Map = @import("map.zig").Map;

const ID = svc.cap.Identity;
const ThreadSlice = svc.cap.ThreadSlice;

/// units_per_round is how many compute units one full round holds.
const units_per_round: u64 = @as(u64, 1) << 32;

/// Segment is one non-wrapping span `[start, start + len)`, with
/// `start + len <= 2^32`. It is deliberately a distinct type from
/// `ThreadSlice`: every `Segment` is a valid `ThreadSlice` but not every
/// `ThreadSlice` is a `Segment` (it may wrap), and the map's keys are only
/// meaningful under the non-wrapping invariant. Keeping the two types apart
/// makes that invariant visible at every use.
const Segment = struct {
    start: u32,
    len: u32,

    /// end is the exclusive end, widened to `u64` so it can name `2^32`.
    fn end(self: Segment) u64 {
        return @as(u64, self.start) + self.len;
    }

    /// overlaps reports whether the two non-wrapping spans share a unit.
    fn overlaps(self: Segment, other: Segment) bool {
        return @as(u64, self.start) < other.end() and @as(u64, other.start) < self.end();
    }
};

/// segments splits `ts` into the one or two non-wrapping segments it covers.
/// An empty slice yields no segments.
fn segments(ts: ThreadSlice, buf: *[2]Segment) []Segment {
    if (ts.len == 0) return buf[0..0];
    const end = @as(u64, ts.phase) + ts.len;
    if (end <= units_per_round) {
        buf[0] = .{ .start = ts.phase, .len = ts.len };
        return buf[0..1];
    }
    buf[0] = .{ .start = ts.phase, .len = @intCast(units_per_round - ts.phase) };
    buf[1] = .{ .start = 0, .len = @intCast(end - units_per_round) };
    return buf[0..2];
}

fn phaseLess(a: u32, b: u32) std.math.Order {
    return std.math.order(a, b);
}

/// Schedule maps span starts to the identity that owns the span.
pub const Schedule = struct {
    tree: Tree,

    const Tree = Map(u32, Entry, phaseLess);

    /// round_units is how many compute units one full round holds.
    pub const round_units: u64 = units_per_round;

    /// TimeSlot is a position in the round: the start phase of a segment.
    pub const TimeSlot = u32;
    /// TimeSlice is the span type the schedule works in.
    pub const TimeSlice = ThreadSlice;

    /// Entry is what a segment holds: who owns it and how long it is.
    pub const Entry = struct {
        iden: ID,
        len: u32,
    };

    /// init returns an empty schedule backed by `a`.
    pub fn init(a: std.mem.Allocator) Schedule {
        return .{ .tree = Tree.init(a) };
    }

    /// deinit frees every node of the tree.
    pub fn deinit(self: *Schedule) void {
        self.tree.deinit();
        self.* = undefined;
    }

    pub fn isEmpty(self: *const Schedule) bool {
        return self.tree.count() == 0;
    }

    /// len is the number of scheduled segments currently held.
    pub fn len(self: *const Schedule) usize {
        return self.tree.count();
    }

    /// get returns the segment starting at `phase`, or null when free.
    pub fn get(self: *const Schedule, phase: TimeSlot) ?Entry {
        const v = self.tree.get(phase) orelse return null;
        return v.*;
    }

    /// next returns the first segment start strictly after `last`, wrapping at
    /// the end of the round. A null `last` starts at the beginning. It reports
    /// `Empty` when nothing is scheduled.
    pub fn next(self: *const Schedule, last: ?TimeSlot) !u32 {
        if (self.tree.count() == 0) return error.Empty;
        if (last) |l| {
            if (self.tree.upperBound(l)) |n| return n.key;
            return self.tree.firstNode().?.key;
        }
        return self.tree.firstNode().?.key;
    }

    /// firstIn returns the identity of the first segment intersecting `ts`, or
    /// null when nothing is scheduled there.
    pub fn firstIn(self: *const Schedule, ts: TimeSlice) ?ID {
        var qbuf: [2]Segment = undefined;
        for (segments(ts, &qbuf)) |q| {
            if (self.tree.predecessor(q.start)) |p| {
                const cur = Segment{ .start = p.key, .len = p.value.len };
                if (cur.overlaps(q)) return p.value.iden;
            }
            if (self.tree.lowerBound(q.start)) |n| {
                if (@as(u64, n.key) < q.end()) return n.value.iden;
            }
        }
        return null;
    }

    /// sliceOf returns the span of the first segment scheduled for `id`, or
    /// null when the identity is not scheduled.
    pub fn sliceOf(self: *const Schedule, id: ID) ?TimeSlice {
        var node = self.tree.firstNode();
        while (node) |n| : (node = Tree.nextNode(n)) {
            if (n.value.iden == id) return .{ .phase = n.key, .len = n.value.len };
        }
        return null;
    }

    /// ownedSlice returns the first span owned by `id` that starts at or after
    /// `from`, clamped so a query inside a span returns the remainder. It is how
    /// a caller enumerates every span an identity owns: advance `from` to the
    /// returned slice's end and call again until it reports null.
    pub fn ownedSlice(self: *const Schedule, id: ID, from: u32) ?TimeSlice {
        if (self.tree.predecessor(from)) |p| {
            if (p.value.iden == id and @as(u64, p.key) + p.value.len > from) {
                return .{ .phase = from, .len = @intCast(@as(u64, p.key) + p.value.len - from) };
            }
        }
        var node = self.tree.lowerBound(from);
        while (node) |n| : (node = Tree.nextNode(n)) {
            if (n.value.iden == id) return .{ .phase = n.key, .len = n.value.len };
        }
        return null;
    }

    /// set schedules `id` over `ts`. It overwrites overlapping segments only as
    /// much as needed: an existing segment keeps its non-overlapping prefix and
    /// suffix, so one identity may be left holding two spans.
    pub fn set(self: *Schedule, ts: TimeSlice, id: ID) !void {
        if (id == 0) return error.BadIdentity;
        if (ts.len == 0) return error.BadSlice;
        var buf: [2]Segment = undefined;
        for (segments(ts, &buf)) |seg| {
            try self.clearSegment(seg);
            try self.tree.put(seg.start, .{ .iden = id, .len = seg.len });
        }
    }

    /// unset removes every segment for `id` that intersects `ts`.
    pub fn unset(self: *Schedule, ts: TimeSlice, id: ID) !void {
        var qbuf: [2]Segment = undefined;
        const qsegs = segments(ts, &qbuf);
        for (qsegs) |q| {
            var node = self.firstOverlap(q);
            while (node) |n| {
                if (@as(u64, n.key) >= q.end()) break;
                const cur = Segment{ .start = n.key, .len = n.value.len };
                if (cur.overlaps(q) and n.value.iden == id) {
                    const next_key: ?u32 = if (Tree.nextNode(n)) |nx| nx.key else null;
                    _ = self.tree.remove(n.key);
                    node = if (next_key) |k| self.tree.lowerBound(k) else null;
                } else {
                    node = Tree.nextNode(n);
                }
            }
        }
    }

    /// removeAll drops every segment owned by `id`, returning how many were
    /// removed. It is `unschedule`'s one-pass form.
    pub fn removeAll(self: *Schedule, id: ID) usize {
        var removed: usize = 0;
        var node = self.tree.firstNode();
        while (node) |n| {
            const next_key: ?u32 = if (Tree.nextNode(n)) |nx| nx.key else null;
            if (n.value.iden == id) {
                _ = self.tree.remove(n.key);
                removed += 1;
            }
            node = if (next_key) |k| self.tree.lowerBound(k) else null;
        }
        return removed;
    }

    /// firstOverlap returns the first segment intersecting `seg`, or null.
    fn firstOverlap(self: *const Schedule, seg: Segment) ?*Tree.Node {
        if (self.tree.predecessor(seg.start)) |p| {
            const cur = Segment{ .start = p.key, .len = p.value.len };
            if (cur.overlaps(seg)) return p;
        }
        const lb = self.tree.lowerBound(seg.start) orelse return null;
        if (@as(u64, lb.key) < seg.end()) return lb;
        return null;
    }

    /// clearSegment trims every segment overlapping `seg` to the parts `seg`
    /// does not cover. A segment wholly inside `seg` disappears; one that
    /// straddles it keeps a prefix, a suffix, or both.
    fn clearSegment(self: *Schedule, seg: Segment) !void {
        while (self.firstOverlap(seg)) |n| {
            const key = n.key;
            const cur = Segment{ .start = key, .len = n.value.len };
            const ent = n.value;
            _ = self.tree.remove(key);
            if (key < seg.start) {
                try self.tree.put(key, .{ .iden = ent.iden, .len = seg.start - key });
            }
            if (cur.end() > seg.end()) {
                const suffix_start: u32 = @intCast(seg.end());
                try self.tree.put(suffix_start, .{
                    .iden = ent.iden,
                    .len = @intCast(cur.end() - seg.end()),
                });
            }
        }
    }
};

test "set, get, next, and unset a single span" {
    var s = Schedule.init(std.testing.allocator);
    defer s.deinit();

    try std.testing.expectError(error.Empty, s.next(null));

    try s.set(.{ .phase = 0, .len = 10 }, 10);
    try s.set(.{ .phase = 10, .len = 10 }, 20);
    try s.set(.{ .phase = 20, .len = 10 }, 30);
    try std.testing.expectEqual(@as(ID, 10), s.get(0).?.iden);
    try std.testing.expectEqual(@as(ID, 20), s.get(10).?.iden);
    try std.testing.expectEqual(@as(ID, 30), s.get(20).?.iden);

    try std.testing.expectEqual(@as(u32, 10), try s.next(0));
    try std.testing.expectEqual(@as(u32, 20), try s.next(10));
    try std.testing.expectEqual(@as(u32, 0), try s.next(20)); // wraps

    try s.unset(.{ .phase = 10, .len = 10 }, 20);
    try std.testing.expectEqual(@as(?Schedule.Entry, null), s.get(10));
    try std.testing.expectEqual(@as(u32, 20), try s.next(0));

    try std.testing.expectError(error.BadIdentity, s.set(.{ .phase = 30, .len = 10 }, 0));
}

test "set trims an overlapping span and leaves the rest" {
    var s = Schedule.init(std.testing.allocator);
    defer s.deinit();

    // 7 holds [0, 100); scheduling [40, 50) to 8 leaves 7 with two spans.
    try s.set(.{ .phase = 0, .len = 100 }, 7);
    try s.set(.{ .phase = 40, .len = 10 }, 8);

    try std.testing.expectEqual(@as(ID, 7), s.get(0).?.iden);
    try std.testing.expectEqual(@as(u32, 40), s.get(0).?.len);
    try std.testing.expectEqual(@as(ID, 8), s.get(40).?.iden);
    try std.testing.expectEqual(@as(ID, 7), s.get(50).?.iden);
    try std.testing.expectEqual(@as(u32, 50), s.get(50).?.len);

    // firstIn over the whole span finds the earliest identity.
    try std.testing.expectEqual(@as(?ID, 7), s.firstIn(.{ .phase = 0, .len = 100 }));
    try std.testing.expectEqual(@as(?ID, 8), s.firstIn(.{ .phase = 45, .len = 2 }));
}

test "a span that wraps is two segments" {
    var s = Schedule.init(std.testing.allocator);
    defer s.deinit();

    // 9 holds the last 10 units and the first 10: [2^32-10, 2^32) ++ [0, 10).
    const wrap = @as(u32, 0) -% 10;
    try s.set(.{ .phase = wrap, .len = 20 }, 9);
    try std.testing.expectEqual(@as(ID, 9), s.get(wrap).?.iden);
    try std.testing.expectEqual(@as(ID, 9), s.get(0).?.iden);

    // A query over the seam finds it, and next wraps through both segments.
    try std.testing.expectEqual(@as(?ID, 9), s.firstIn(.{ .phase = wrap -% 10, .len = 40 }));
    try std.testing.expectEqual(@as(u32, 0), try s.next(wrap));
    try std.testing.expectEqual(wrap, try s.next(0));
}

test "sliceOf finds the identity's span" {
    var s = Schedule.init(std.testing.allocator);
    defer s.deinit();
    try s.set(.{ .phase = 5, .len = 15 }, 42);
    const found = s.sliceOf(42).?;
    try std.testing.expectEqual(@as(u32, 5), found.phase);
    try std.testing.expectEqual(@as(u32, 15), found.len);
    try std.testing.expectEqual(@as(?ThreadSlice, null), s.sliceOf(7));
}

test "unset removes only the matching identity" {
    var s = Schedule.init(std.testing.allocator);
    defer s.deinit();
    try s.set(.{ .phase = 0, .len = 10 }, 1);
    try s.set(.{ .phase = 10, .len = 10 }, 2);
    try s.unset(.{ .phase = 0, .len = 20 }, 1);
    try std.testing.expectEqual(@as(?ID, 2), s.firstIn(.{ .phase = 0, .len = 20 }));
    try std.testing.expectEqual(@as(u32, 10), try s.next(null));
}

test "removeAll drops every span of one identity" {
    var s = Schedule.init(std.testing.allocator);
    defer s.deinit();
    try s.set(.{ .phase = 0, .len = 100 }, 3);
    try s.set(.{ .phase = 20, .len = 10 }, 4);
    try s.set(.{ .phase = 40, .len = 10 }, 3);
    try std.testing.expectEqual(@as(usize, 4), s.removeAll(3));
    try std.testing.expectEqual(@as(?ID, 4), s.firstIn(.{ .phase = 0, .len = 100 }));
    try std.testing.expectEqual(@as(usize, 0), s.removeAll(3));
}
