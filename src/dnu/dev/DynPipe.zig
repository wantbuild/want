//! DynPipe is a resizable `Pipe` whose lane list is chosen at runtime.
//!
//! A `Pipe`'s memory is a sequence of regions whose layout depends on the lane
//! list: cursors are packed onto shared pages and buffers follow. Appending a
//! lane can therefore move the buffers — a new cursors page pushes them along —
//! so `addLane` re-seats every lane into the new layout rather than copying the
//! memory verbatim. The abandoned block is left in the arena, which keeps growth
//! amortized: a block is only doubled when the layout outgrows it.
//!
//! Lanes may only be dropped from the end: the peers that already hold a lane
//! would otherwise find it somewhere else.
//!
//! This file is the type: `DynPipe` is the file struct itself, so importing
//! `DynPipe.zig` yields the type directly.

const std = @import("std");

const Pipe = @import("Pipe.zig");

const DynPipe = @This();

/// min_capacity is the smallest block `addLane` allocates: one lane's regions,
/// two cursors pages (one per end) and a buffer page.
const min_capacity: usize = 3 * Pipe.PAGE_BYTES;

/// arena backs the lane list and every block the regions have lived in. A block
/// is abandoned, not freed, when the layout moves, so a lane's bytes are valid
/// until the copy out of them finishes.
arena: std.heap.ArenaAllocator,
/// lanes is the lane list. The regions' positions are computed from it, so
/// nothing else has to be kept in step with the layout.
lanes: std.ArrayList(Pipe.LaneSpec) = .empty,
/// base is the block the current regions live in, `capacity` bytes long. Only
/// the first `used` bytes are in use.
base: [*]u8 = undefined,
used: usize = 0,
capacity: usize = 0,

/// init returns an empty pipe that allocates from `a`.
pub fn init(a: std.mem.Allocator) DynPipe {
    return .{ .arena = std.heap.ArenaAllocator.init(a) };
}

/// deinit releases the arena and everything allocated from it.
pub fn deinit(self: *DynPipe) void {
    self.arena.deinit();
    self.* = undefined;
}

/// addLane appends `spec` and returns its index. The new lane starts empty:
/// zeroed cursors and a zeroed buffer.
pub fn addLane(self: *DynPipe, spec: Pipe.LaneSpec) !usize {
    const old_len = self.lanes.items.len;
    const old_pages = Pipe.cursorsPages(self.lanes.items);

    try self.lanes.append(self.arena.allocator(), spec);
    const need = Pipe.size(self.lanes.items);

    // A new cursors page shifts every buffer, so the lanes have to be re-seated
    // even when the block is already big enough. Otherwise the new lane's
    // regions fit in the space the old ones left.
    if (need > self.capacity or Pipe.cursorsPages(self.lanes.items) != old_pages) {
        try self.reseat(old_len, need);
    }

    // Arena memory is not zeroed, so a lane that was dropped and re-added would
    // otherwise inherit its old cursors and bytes.
    const fresh = self.lane(self.lanes.items.len - 1);
    @memset(fresh.buffer(), 0);
    fresh.head.* = 0;
    fresh.tail.* = 0;
    self.used = need;
    return self.lanes.items.len - 1;
}

/// dropLane removes the lane at the end. Only the last lane may be dropped: the
/// others' positions would move under the peers that hold them.
pub fn dropLane(self: *DynPipe, i: usize) !void {
    if (i + 1 != self.lanes.items.len) return error.NotLastLane;
    const old_lanes = self.lanes.items;
    _ = self.lanes.pop();
    const new_lanes = self.lanes.items;

    // Dropping the last lane can remove a cursors page, which pulls the
    // remaining cursors and buffers down. The copy runs low to high, so each
    // destination is finished before its source is needed again.
    if (Pipe.cursorsPages(new_lanes) != Pipe.cursorsPages(old_lanes)) {
        for (new_lanes, 0..) |_, j| {
            const src = Pipe.laneAt(self.base, old_lanes, j);
            const dst = Pipe.laneAt(self.base, new_lanes, j);
            dst.head.* = src.head.*;
            dst.tail.* = src.tail.*;
            std.mem.copyForwards(u8, dst.buffer(), src.buffer());
        }
    }
    self.used = Pipe.size(new_lanes);
}

/// laneCount is how many lanes the pipe has.
pub fn laneCount(self: DynPipe) usize {
    return self.lanes.items.len;
}

/// size is the footprint of the current regions.
pub fn size(self: DynPipe) usize {
    return self.used;
}

/// lane views one lane. It stays valid until the next `addLane`, which may move
/// the regions.
pub fn lane(self: DynPipe, i: usize) Pipe.Lane {
    return Pipe.laneAt(self.base, self.lanes.items, i);
}

/// pipe views the lanes as the fixed `Pipe` type. The view stays valid until the
/// next `addLane`.
pub fn pipe(self: DynPipe) Pipe {
    return .{ .base = self.base, .lanes = self.lanes.items };
}

/// reseat moves the lanes into a block large enough for `need` bytes, copying
/// each lane's cursors and buffer to wherever the new layout puts them. The lane
/// list already holds the new lane, so only the first `old_len` lanes are copied.
fn reseat(self: *DynPipe, old_len: usize, need: usize) !void {
    const capacity = if (need > self.capacity) @max(need, self.capacity * 2) else self.capacity;
    const block = try self.arena.allocator().alignedAlloc(
        u8,
        .fromByteUnits(Pipe.PAGE_BYTES),
        @max(capacity, min_capacity),
    );

    const old_lanes = self.lanes.items[0..old_len];
    const new_lanes = self.lanes.items;
    for (0..old_len) |j| {
        const src = Pipe.laneAt(self.base, old_lanes, j);
        const dst = Pipe.laneAt(block.ptr, new_lanes, j);
        dst.head.* = src.head.*;
        dst.tail.* = src.tail.*;
        @memcpy(dst.buffer(), src.buffer());
    }

    self.base = block.ptr;
    self.capacity = block.len;
}
