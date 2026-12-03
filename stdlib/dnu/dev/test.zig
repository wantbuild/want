//! Host-side tests for the device layer: the layout rules the two ends of a
//! wire, and a `DynPipe`'s callers, have to agree on.

const std = @import("std");
const dev = @import("root.zig");

const testing = std.testing;
const LaneSpec = dev.Pipe.LaneSpec;

/// lane is one lane spec: a 256-byte ring of 4-byte elements.
fn lane(direction: dev.Pipe.Direction) LaneSpec {
    return .{ .direction = direction, .log_size = 8, .element = 4 };
}

test "DynPipe lays lanes out the way Pipe does" {
    // Comptime so the plain buffer below can be sized from the same layout.
    const specs = comptime [_]LaneSpec{ lane(.producer), lane(.consumer), lane(.producer) };

    var dyn = dev.DynPipe.init(testing.allocator);
    defer dyn.deinit();
    for (specs) |spec| _ = try dyn.addLane(spec);

    // The same specs in a plain buffer, as a device mapping would hold them.
    var buf: [dev.Pipe.size(&specs)]u8 align(4096) = @splat(0);
    const fixed = try dev.Pipe.init(&buf, &specs);

    try testing.expectEqual(@as(usize, specs.len), dyn.laneCount());
    try testing.expectEqual(dev.Pipe.size(&specs), dyn.size());
    const fixed0 = @intFromPtr(fixed.lane(0).head);
    const dyn0 = @intFromPtr(dyn.lane(0).head);
    for (specs, 0..) |_, i| {
        // Lane i's head and tail land at the same offsets in both, so the two
        // ends would agree about where a lane's cursors are.
        try testing.expectEqual(
            @intFromPtr(fixed.lane(i).head) - fixed0,
            @intFromPtr(dyn.lane(i).head) - dyn0,
        );
        try testing.expectEqual(
            @intFromPtr(fixed.lane(i).tail) - fixed0,
            @intFromPtr(dyn.lane(i).tail) - dyn0,
        );
        try testing.expectEqual(@as(usize, 0), @intFromPtr(dyn.lane(i).head) % dev.Pipe.CACHE_LINE_BYTES);
        try testing.expectEqual(@as(usize, 0), @intFromPtr(dyn.lane(i).tail) % dev.Pipe.CACHE_LINE_BYTES);
    }

    // The whole pipe is usable through the fixed view.
    const view = dyn.pipe();
    try testing.expect(view.lane(0).tryProduce("abcd"));
    try testing.expectEqual(@as(usize, 4), dyn.lane(0).peek().?);
}

test "DynPipe keeps a lane's cursors and bytes when the layout moves" {
    var dyn = dev.DynPipe.init(testing.allocator);
    defer dyn.deinit();

    const first = try dyn.addLane(lane(.producer));
    try testing.expect(dyn.lane(first).tryProduce("abcd"));
    try testing.expect(dyn.lane(first).tryProduce("efgh"));

    // A lane of the other direction adds a cursors page, which pushes every
    // buffer along: the first lane's cursors and bytes have to come along.
    const second = try dyn.addLane(lane(.consumer));
    try testing.expectEqual(@as(usize, 2), dyn.laneCount());
    try testing.expectEqual(@as(u64, 2), dyn.lane(first).head.*);
    try testing.expectEqual(@as(usize, 4), dyn.lane(first).peek().?);

    var out: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 4), dyn.lane(first).tryConsume(&out).?);
    try testing.expectEqualStrings("abcd", &out);
    try testing.expectEqual(@as(usize, 4), dyn.lane(first).tryConsume(&out).?);
    try testing.expectEqualStrings("efgh", &out);
    try testing.expectEqual(@as(?usize, null), dyn.lane(first).peek());

    // The new lane is empty, whatever the block it landed in held before.
    try testing.expectEqual(@as(?usize, null), dyn.lane(second).peek());
    try testing.expectEqual(@as(u64, 0), dyn.lane(second).head.*);
    try testing.expectEqual(@as(u64, 0), dyn.lane(second).tail.*);
}

test "DynPipe only drops the lane at the end" {
    var dyn = dev.DynPipe.init(testing.allocator);
    defer dyn.deinit();

    const specs = [_]LaneSpec{ lane(.producer), lane(.consumer), lane(.producer) };
    for (specs) |spec| _ = try dyn.addLane(spec);

    // Dropping anything but the last lane would move the others, which their
    // peers cannot follow.
    try testing.expectError(error.NotLastLane, dyn.dropLane(0));
    try testing.expectError(error.NotLastLane, dyn.dropLane(1));

    const last = specs.len - 1;
    try dyn.dropLane(last);
    try testing.expectEqual(@as(usize, 2), dyn.laneCount());
    try testing.expectEqual(dev.Pipe.size(specs[0..2]), dyn.size());

    // Re-adding the same lane restores the layout the drop took apart.
    try testing.expectEqual(last, try dyn.addLane(lane(.producer)));
    try testing.expectEqual(dev.Pipe.size(&specs), dyn.size());
    try testing.expectEqual(@as(?usize, null), dyn.lane(last).peek());
}

test "DynPipe grows by doubling and keeps every lane" {
    var dyn = dev.DynPipe.init(testing.allocator);
    defer dyn.deinit();

    // More lanes than the first blocks hold, so the layout moves several times.
    const specs = comptime blk: {
        var s: [40]LaneSpec = undefined;
        for (&s, 0..) |*spec, i| spec.* = lane(if (i % 2 == 0) .producer else .consumer);
        break :blk s;
    };
    for (specs, 0..) |spec, i| {
        const index = try dyn.addLane(spec);
        try testing.expectEqual(i, index);

        // Write a marker in each lane's buffer as it is added, so a later move
        // that loses bytes shows up.
        const buf = dyn.lane(index).buffer();
        std.mem.writeInt(u32, buf[0..4], @intCast(i), .little);
    }

    try testing.expectEqual(specs.len, dyn.laneCount());
    try testing.expectEqual(dev.Pipe.size(&specs), dyn.size());

    // A fixed pipe over the same specs lays its regions out identically, so a
    // peer that holds the fixed view sees the same cursors and bytes.
    var buf: [dev.Pipe.size(&specs)]u8 align(4096) = @splat(0);
    const fixed = try dev.Pipe.init(&buf, &specs);
    const fixed0 = @intFromPtr(fixed.lane(0).head);
    const dyn0 = @intFromPtr(dyn.lane(0).head);
    for (specs, 0..) |_, i| {
        try testing.expectEqual(@as(u32, @intCast(i)), std.mem.readInt(u32, dyn.lane(i).buffer()[0..4], .little));
        try testing.expectEqual(
            @intFromPtr(fixed.lane(i).head) - fixed0,
            @intFromPtr(dyn.lane(i).head) - dyn0,
        );
        try testing.expectEqual(
            @intFromPtr(fixed.lane(i).tail) - fixed0,
            @intFromPtr(dyn.lane(i).tail) - dyn0,
        );
        try testing.expectEqual(
            @intFromPtr(fixed.lane(i).buffer().ptr) - fixed0,
            @intFromPtr(dyn.lane(i).buffer().ptr) - dyn0,
        );
    }
}

test "cursors group by the end that writes them" {
    // Producers at 0 and 2 with a consumer between them. Lane 0 is a producer,
    // so the left end is the caller: lane 0's head and lane 2's head are on the
    // left page, and the consumer's head is on the right page with the tails.
    const specs = comptime [_]LaneSpec{
        .{ .direction = .producer, .log_size = 8, .element = 4 },
        .{ .direction = .consumer, .log_size = 8, .element = 4 },
        .{ .direction = .producer, .log_size = 8, .element = 4 },
    };
    try testing.expectEqual(@as(usize, 2), dev.Pipe.cursorsPages(&specs));

    // The left end's cursors share a page; the right end's share the other.
    try testing.expectEqual(dev.Pipe.cursorAddr(&specs, 0).head.page, dev.Pipe.cursorAddr(&specs, 2).head.page);
    try testing.expectEqual(dev.Pipe.cursorAddr(&specs, 0).tail.page, dev.Pipe.cursorAddr(&specs, 2).tail.page);
    try testing.expectEqual(dev.Pipe.cursorAddr(&specs, 1).head.page, dev.Pipe.cursorAddr(&specs, 0).tail.page);
    try testing.expectEqual(dev.Pipe.cursorAddr(&specs, 1).tail.page, dev.Pipe.cursorAddr(&specs, 0).head.page);

    // A lane's head and tail are on different pages.
    try testing.expect(dev.Pipe.cursorAddr(&specs, 0).head.page != dev.Pipe.cursorAddr(&specs, 0).tail.page);
    try testing.expect(dev.Pipe.cursorAddr(&specs, 1).head.page != dev.Pipe.cursorAddr(&specs, 1).tail.page);
}

test "a cursors page fills before it spills" {
    const n = dev.Pipe.cursors_per_page;
    var specs: [n + 1]dev.Pipe.LaneSpec = undefined;
    for (&specs) |*spec| spec.* = .{ .direction = .producer, .log_size = 8, .element = 4 };

    // Every lane is a producer, so every head is on the left pages and every
    // tail on the right: one page each fills at n cursors and spills to a second.
    try testing.expectEqual(@as(usize, 4), dev.Pipe.cursorsPages(&specs));
    try testing.expectEqual(@as(usize, 0), dev.Pipe.cursorAddr(&specs, n - 1).head.page);
    try testing.expectEqual(@as(usize, n - 1), dev.Pipe.cursorAddr(&specs, n - 1).head.slot);
    try testing.expectEqual(@as(usize, 1), dev.Pipe.cursorAddr(&specs, n).head.page);
    try testing.expectEqual(@as(usize, 0), dev.Pipe.cursorAddr(&specs, n).head.slot);
    try testing.expectEqual(@as(usize, 2), dev.Pipe.cursorAddr(&specs, n - 1).tail.page);
    try testing.expectEqual(@as(usize, 3), dev.Pipe.cursorAddr(&specs, n).tail.page);
}

test "regions are whole pages and cursors split head from tail" {
    const specs = comptime [_]LaneSpec{
        .{ .direction = .producer, .log_size = 12, .element = 4 },
        .{ .direction = .producer, .log_size = 8, .element = 4 },
        .{ .direction = .consumer, .log_size = 12, .element = 4 },
    };

    var buf: [dev.Pipe.size(&specs)]u8 align(4096) = @splat(0);
    const pipe = try dev.Pipe.init(&buf, &specs);

    // Every region is whole pages, so an embedder can map it with a page's
    // permission without touching a neighbour.
    try testing.expectEqual(@as(usize, 0), dev.Pipe.size(&specs) % dev.Pipe.PAGE_BYTES);
    for (specs, 0..) |spec, i| {
        const l = pipe.lane(i);
        // Each cursor is a cache line of its own, so no two lanes share one,
        // and buffers start on pages.
        try testing.expectEqual(@as(usize, 0), @intFromPtr(l.head) % dev.Pipe.CACHE_LINE_BYTES);
        try testing.expectEqual(@as(usize, 0), @intFromPtr(l.tail) % dev.Pipe.CACHE_LINE_BYTES);
        try testing.expectEqual(dev.Pipe.CACHE_LINE_BYTES, @sizeOf(dev.Pipe.CursorLine));
        try testing.expectEqual(@as(usize, 0), @intFromPtr(l.buffer().ptr) % dev.Pipe.PAGE_BYTES);
        try testing.expectEqual(spec.size(), l.buffer().len);
        try testing.expectEqual(@as(usize, 0), dev.Pipe.bufferSize(spec) % dev.Pipe.PAGE_BYTES);

        // A lane's head and tail are on different pages, so a write to one
        // never invalidates the other's line.
        try testing.expect(@intFromPtr(l.head) / dev.Pipe.PAGE_BYTES != @intFromPtr(l.tail) / dev.Pipe.PAGE_BYTES);
    }

    // The regions iterator reports the cursors pages first, then the buffers.
    var regions = pipe.regions();
    var cursors: usize = 0;
    var buffers: usize = 0;
    while (regions.next()) |region| switch (region) {
        .cursors => cursors += 1,
        .buf => buffers += 1,
    };
    try testing.expectEqual(dev.Pipe.cursorsPages(&specs), cursors);
    try testing.expectEqual(specs.len, buffers);
}

test "Pipe.init requires at least the lane footprint" {
    const lanes = [_]dev.Pipe.LaneSpec{
        .{ .direction = .producer, .log_size = 8, .element = 4 },
        .{ .direction = .consumer, .log_size = 8, .element = -4 },
    };
    const need = comptime dev.Pipe.size(&lanes);

    // Too small is rejected; a larger buffer is accepted (the extra bytes are
    // unused, so a host can size a shared queue generously).
    var buf: [need + 8]u8 align(4096) = @splat(0);
    try std.testing.expectError(error.BadStorageSize, dev.Pipe.init(buf[0 .. need - 1], &lanes));
    _ = try dev.Pipe.init(buf[0 .. need + 8], &lanes);

    // The exact footprint is accepted, whether it is a mutable buffer or a
    // read-only view of a device mapping.
    const pipe = try dev.Pipe.init(buf[0..need], &lanes);
    try std.testing.expectEqual(@as(usize, need), dev.Pipe.size(pipe.lanes));
    const view: []const u8 = buf[0..need];
    _ = try dev.Pipe.init(view, &lanes);

    // Right length, wrong alignment.
    try std.testing.expectError(error.MisalignedStorage, dev.Pipe.init(buf[1..][0..need], &lanes));
}

test "Uart registers lay out as the SiFive device" {
    // The offsets are the hardware's, so a caller can point a `Uart` at the
    // device mapping and reach the register it names.
    try testing.expectEqual(@as(usize, 0x00), @offsetOf(dev.UART, "txdata"));
    try testing.expectEqual(@as(usize, 0x04), @offsetOf(dev.UART, "rxdata"));
    try testing.expectEqual(@as(usize, 0x08), @offsetOf(dev.UART, "txctrl"));
    try testing.expectEqual(@as(usize, 0x0c), @offsetOf(dev.UART, "rxctrl"));
    try testing.expectEqual(@as(usize, 0x10), @offsetOf(dev.UART, "ie"));
    try testing.expectEqual(@as(usize, 0x14), @offsetOf(dev.UART, "ip"));
    try testing.expectEqual(@as(usize, 0x18), @offsetOf(dev.UART, "div"));
    try testing.expectEqual(@as(usize, 7 * 4), @sizeOf(dev.UART));
    try testing.expectEqual(@as(u32, 1 << 31), dev.UART.tx_full);
    try testing.expectEqual(@as(u32, 1 << 31), dev.UART.rx_empty);
}

test "UART putc writes the byte to txdata" {
    var regs: [7]u32 align(4) = @splat(0);
    const UART = dev.UART.initAt(&regs);
    UART.putc('h');
    try testing.expectEqual(@as(u32, 'h'), regs[0]);
    UART.putc('i');
    try testing.expectEqual(@as(u32, 'i'), regs[0]);
    UART.write("ok");
    try testing.expectEqual(@as(u32, 'k'), regs[0]);
}
