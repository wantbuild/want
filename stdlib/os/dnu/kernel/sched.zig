//! sched is the round-robin compute scheduler.
//!
//! A `ThreadSlice` is a span of a core's compute: `[phase, phase + len)` mod
//! 2^8, where the whole round is 2^8 units. The schedule is a plain array of
//! 256 slots, one owner ID per unit; zero marks a free slot (see
//! `Kernel.nextID`, which starts at 1).
//!
//! A schedule run is a maximal non-wrapping stretch of slots with the same
//! owner. Slots 0 and the end of the round are treated as separate runs even
//! when they name the same owner, so a wrapped slice is two runs.
const std = @import("std");
const svc = @import("dnu/svc");

const ID = svc.cap.Identity;
const ThreadSlice = svc.cap.ThreadSlice;

/// slot_count is how many compute units one full round holds.
const slot_count = 256;
/// units_per_round is how many compute units one full round holds.
const units_per_round: u64 = slot_count;

/// Schedule maps each slot in the round to the identity that owns it.
pub const Schedule = struct {
    slots: [slot_count]ID = @splat(0),

    /// round_units is how many compute units one full round holds.
    pub const round_units: u64 = units_per_round;

    /// TimeSlot is a position in the round: the start phase of a run.
    pub const TimeSlot = u8;
    /// TimeSlice is the span type the schedule works in.
    pub const TimeSlice = ThreadSlice;

    /// Entry is what a run holds: who owns it and how long it is.
    pub const Entry = struct {
        iden: ID,
        len: u8,
    };

    /// init returns an empty schedule. The allocator is unused; it remains in
    /// the signature so callers need not special-case the scheduler.
    pub fn init(a: std.mem.Allocator) Schedule {
        _ = a;
        return .{};
    }

    /// deinit clears nothing: the schedule owns no heap state.
    pub fn deinit(self: *Schedule) void {
        _ = self;
    }

    pub fn isEmpty(self: *const Schedule) bool {
        return self.len() == 0;
    }

    /// len is the number of scheduled runs currently held.
    pub fn len(self: *const Schedule) usize {
        var count: usize = 0;
        for (0..slot_count) |i| {
            if (self.isRunStart(@intCast(i))) count += 1;
        }
        return count;
    }

    /// get returns the run starting at `phase`, or null when the slot is free
    /// or belongs to a run that started earlier.
    pub fn get(self: *const Schedule, phase: TimeSlot) ?Entry {
        if (!self.isRunStart(phase)) return null;
        return .{ .iden = self.slots[phase], .len = self.runLen(phase) };
    }

    /// next returns the first run start strictly after `last`, wrapping at the
    /// end of the round. A null `last` starts at the beginning. It reports
    /// `Empty` when nothing is scheduled.
    pub fn next(self: *const Schedule, last: ?TimeSlot) !u8 {
        if (last) |l| {
            var i: u16 = @as(u16, l) + 1;
            while (i < slot_count) : (i += 1) {
                const slot: TimeSlot = @intCast(i);
                if (self.isRunStart(slot)) return slot;
            }
            var j: u16 = 0;
            while (j <= l) : (j += 1) {
                const slot: TimeSlot = @intCast(j);
                if (self.isRunStart(slot)) return slot;
            }
            return error.Empty;
        }
        for (0..slot_count) |i| {
            const slot: TimeSlot = @intCast(i);
            if (self.isRunStart(slot)) return slot;
        }
        return error.Empty;
    }

    /// firstIn returns the identity of the first occupied slot intersecting
    /// `ts`, or null when nothing is scheduled there.
    pub fn firstIn(self: *const Schedule, ts: TimeSlice) ?ID {
        var i: u16 = 0;
        while (i < @as(u16, ts.len)) : (i += 1) {
            const slot: TimeSlot = ts.phase +% @as(TimeSlot, @intCast(i));
            if (self.slots[slot] != 0) return self.slots[slot];
        }
        return null;
    }

    /// sliceOf returns the span of the first run scheduled for `id`, or null
    /// when the identity is not scheduled.
    pub fn sliceOf(self: *const Schedule, id: ID) ?TimeSlice {
        if (id == 0) return null;
        for (0..slot_count) |i| {
            const slot: TimeSlot = @intCast(i);
            if (self.slots[slot] == id) return .{ .phase = slot, .len = self.runLen(slot) };
        }
        return null;
    }

    /// ownedSlice returns the first span owned by `id` that starts at or after
    /// `from`, clamped so a query inside a run returns the remainder. It is how
    /// a caller enumerates every span an identity owns: advance `from` to the
    /// returned slice's end and call again until it reports null.
    pub fn ownedSlice(self: *const Schedule, id: ID, from: TimeSlot) ?TimeSlice {
        if (id == 0) return null;
        if (self.slots[from] == id) {
            return .{ .phase = from, .len = self.runLen(from) };
        }
        var i: u16 = @as(u16, from) + 1;
        while (i < slot_count) : (i += 1) {
            const slot: TimeSlot = @intCast(i);
            if (self.slots[slot] == id) return .{ .phase = slot, .len = self.runLen(slot) };
        }
        return null;
    }

    /// set schedules `id` over `ts`, overwriting any owner already in those
    /// slots.
    pub fn set(self: *Schedule, ts: TimeSlice, id: ID) !void {
        if (id == 0) return error.BadIdentity;
        if (ts.len == 0) return error.BadSlice;
        var i: u16 = 0;
        while (i < @as(u16, ts.len)) : (i += 1) {
            const slot: TimeSlot = ts.phase +% @as(TimeSlot, @intCast(i));
            self.slots[slot] = id;
        }
    }

    /// unset removes `id` from every slot of `ts` it holds.
    pub fn unset(self: *Schedule, ts: TimeSlice, id: ID) !void {
        var i: u16 = 0;
        while (i < @as(u16, ts.len)) : (i += 1) {
            const slot: TimeSlot = ts.phase +% @as(TimeSlot, @intCast(i));
            if (self.slots[slot] == id) self.slots[slot] = 0;
        }
    }

    /// removeAll drops every slot owned by `id`, returning how many were
    /// cleared. It is `unschedule`'s one-pass form.
    pub fn removeAll(self: *Schedule, id: ID) usize {
        if (id == 0) return 0;
        var removed: usize = 0;
        for (&self.slots) |*slot| {
            if (slot.* == id) {
                slot.* = 0;
                removed += 1;
            }
        }
        return removed;
    }

    /// isRunStart reports whether `phase` is the first slot of a non-empty,
    /// non-wrapping run.
    fn isRunStart(self: *const Schedule, phase: TimeSlot) bool {
        if (self.slots[phase] == 0) return false;
        if (phase == 0) return true;
        return self.slots[phase - 1] != self.slots[phase];
    }

    /// runLen is how many consecutive slots from `phase` share its owner,
    /// stopping at the end of the round or at `id`'s full 8-bit width.
    fn runLen(self: *const Schedule, phase: TimeSlot) u8 {
        const id = self.slots[phase];
        var n: usize = 1;
        while (@as(usize, phase) + n < slot_count and self.slots[@as(usize, phase) + n] == id) : (n += 1) {}
        return @intCast(@min(n, std.math.maxInt(u8)));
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

    try std.testing.expectEqual(@as(u8, 10), try s.next(0));
    try std.testing.expectEqual(@as(u8, 20), try s.next(10));
    try std.testing.expectEqual(@as(u8, 0), try s.next(20)); // wraps

    try s.unset(.{ .phase = 10, .len = 10 }, 20);
    try std.testing.expectEqual(@as(?Schedule.Entry, null), s.get(10));
    try std.testing.expectEqual(@as(u8, 20), try s.next(0));

    try std.testing.expectError(error.BadIdentity, s.set(.{ .phase = 30, .len = 10 }, 0));
}

test "set trims an overlapping span and leaves the rest" {
    var s = Schedule.init(std.testing.allocator);
    defer s.deinit();

    // 7 holds [0, 100); scheduling [40, 50) to 8 leaves 7 with two runs.
    try s.set(.{ .phase = 0, .len = 100 }, 7);
    try s.set(.{ .phase = 40, .len = 10 }, 8);

    try std.testing.expectEqual(@as(ID, 7), s.get(0).?.iden);
    try std.testing.expectEqual(@as(u8, 40), s.get(0).?.len);
    try std.testing.expectEqual(@as(ID, 8), s.get(40).?.iden);
    try std.testing.expectEqual(@as(ID, 7), s.get(50).?.iden);
    try std.testing.expectEqual(@as(u8, 50), s.get(50).?.len);

    // firstIn over the whole span finds the earliest identity.
    try std.testing.expectEqual(@as(?ID, 7), s.firstIn(.{ .phase = 0, .len = 100 }));
    try std.testing.expectEqual(@as(?ID, 8), s.firstIn(.{ .phase = 45, .len = 2 }));
}

test "a span that wraps is two segments" {
    var s = Schedule.init(std.testing.allocator);
    defer s.deinit();

    // 9 holds the last 10 units and the first 10: [2^8-10, 2^8) ++ [0, 10).
    const wrap = @as(u8, 0) -% 10;
    try s.set(.{ .phase = wrap, .len = 20 }, 9);
    try std.testing.expectEqual(@as(ID, 9), s.get(wrap).?.iden);
    try std.testing.expectEqual(@as(ID, 9), s.get(0).?.iden);

    // A query over the seam finds it, and next wraps through both segments.
    try std.testing.expectEqual(@as(?ID, 9), s.firstIn(.{ .phase = wrap -% 10, .len = 40 }));
    try std.testing.expectEqual(@as(u8, 0), try s.next(wrap));
    try std.testing.expectEqual(wrap, try s.next(0));
}

test "sliceOf finds the identity's span" {
    var s = Schedule.init(std.testing.allocator);
    defer s.deinit();
    try s.set(.{ .phase = 5, .len = 15 }, 42);
    const found = s.sliceOf(42).?;
    try std.testing.expectEqual(@as(u8, 5), found.phase);
    try std.testing.expectEqual(@as(u8, 15), found.len);
    try std.testing.expectEqual(@as(?ThreadSlice, null), s.sliceOf(7));
}

test "unset removes only the matching identity" {
    var s = Schedule.init(std.testing.allocator);
    defer s.deinit();
    try s.set(.{ .phase = 0, .len = 10 }, 1);
    try s.set(.{ .phase = 10, .len = 10 }, 2);
    try s.unset(.{ .phase = 0, .len = 20 }, 1);
    try std.testing.expectEqual(@as(?ID, 2), s.firstIn(.{ .phase = 0, .len = 20 }));
    try std.testing.expectEqual(@as(u8, 10), try s.next(null));
}

test "removeAll drops every slot of one identity" {
    var s = Schedule.init(std.testing.allocator);
    defer s.deinit();
    try s.set(.{ .phase = 0, .len = 100 }, 3);
    try s.set(.{ .phase = 20, .len = 10 }, 4);
    try s.set(.{ .phase = 40, .len = 10 }, 3);
    try std.testing.expectEqual(@as(usize, 90), s.removeAll(3));
    try std.testing.expectEqual(@as(?ID, 4), s.firstIn(.{ .phase = 0, .len = 100 }));
    try std.testing.expectEqual(@as(usize, 0), s.removeAll(3));
}
