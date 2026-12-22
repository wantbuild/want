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

test "virtio split ring has the spec's layout" {
    const virtio = dev.virtio;

    // The device reads descriptors and used elements out of the ring, so their
    // byte layout is fixed.
    try testing.expectEqual(@as(usize, 16), @sizeOf(virtio.Desc));
    try testing.expectEqual(@as(usize, 0), @offsetOf(virtio.Desc, "addr"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(virtio.Desc, "len"));
    try testing.expectEqual(@as(usize, 12), @offsetOf(virtio.Desc, "flags"));
    try testing.expectEqual(@as(usize, 14), @offsetOf(virtio.Desc, "next"));
    try testing.expectEqual(@as(usize, 8), @sizeOf(virtio.UsedElem));
    try testing.expectEqual(@as(usize, 0), @offsetOf(virtio.UsedElem, "id"));
    try testing.expectEqual(@as(usize, 4), @offsetOf(virtio.UsedElem, "len"));

    // The regions are descriptor table, available ring, used ring, each
    // aligned as its fields require. For 8 entries: the 128-byte descriptor
    // table, a 22-byte available ring rounded up to 152, then a 70-byte used
    // ring.
    try testing.expectEqual(@as(usize, 152), virtio.Queue.size(8) - 70);
    try testing.expectEqual(@as(usize, 222), virtio.Queue.size(8));

    const addrs = virtio.Queue.addrs(8, 0x1000);
    try testing.expectEqual(@as(u64, 0x1000), addrs.desc);
    try testing.expectEqual(@as(u64, 0x1080), addrs.driver);
    try testing.expectEqual(@as(u64, 0x1098), addrs.device);
}

test "virtio Queue moves a chain through the ring" {
    const virtio = dev.virtio;
    const num = 8;

    var ring: [virtio.Queue.size(num)]u8 align(16) = @splat(0);
    var q = try virtio.Queue.init(&ring, num);
    try testing.expectEqual(@as(u16, num), q.free_count);

    // A two-buffer chain: a device-readable address, then a device-writable
    // payload the test uses as the device's destination.
    var payload: [4]u8 = @splat(0);
    const bufs = [_]virtio.Buf{
        .{ .addr = 0x1000, .len = 4 },
        .{ .addr = @intFromPtr(&payload), .len = payload.len, .device_writes = true },
    };
    const head = q.add(&bufs).?;
    try testing.expectEqual(@as(u16, 0), head);
    try testing.expectEqual(@as(u16, num - 2), q.free_count);
    q.publish(head);
    try testing.expectEqual(@as(u16, 1), q.availIdx());

    // The device end: take the head from the available ring, walk the chain,
    // fill the writable buffer, and post the used element.
    const dev_head = q.availRing()[0];
    try testing.expectEqual(head, dev_head);
    const first = q.descAt(dev_head);
    try testing.expectEqual(@as(u64, 0x1000), first.addr);
    try testing.expectEqual(@as(u32, 4), first.len);
    try testing.expectEqual(@as(u16, virtio.DescFlag.next), first.flags);

    const second = q.descAt(first.next);
    try testing.expectEqual(@intFromPtr(&payload), second.addr);
    try testing.expect(second.flags & virtio.DescFlag.write != 0);
    try testing.expect(second.flags & virtio.DescFlag.next == 0);
    @memset(payload[0..second.len], 0xab);

    q.usedRing()[0] = .{ .id = head, .len = second.len };
    const used_idx: *u16 = @ptrCast(@alignCast(q.used + 2));
    used_idx.* = 1;

    // The driver end: pop the completion, check the payload landed, and put
    // the chain back on the free list.
    const elem = q.pop().?;
    try testing.expectEqual(@as(u32, head), elem.id);
    try testing.expectEqual(@as(u32, payload.len), elem.len);
    try testing.expectEqual(@as(?virtio.UsedElem, null), q.pop());
    try testing.expectEqual(@as(u16, num - 2), q.free_count);

    q.reclaim(@intCast(elem.id));
    try testing.expectEqual(@as(u16, num), q.free_count);
    try testing.expectEqualStrings(&[_]u8{ 0xab, 0xab, 0xab, 0xab }, &payload);
}

test "virtio Queue refuses a chain that does not fit" {
    const virtio = dev.virtio;
    const num = 2;

    var ring: [virtio.Queue.size(num)]u8 align(16) = @splat(0);
    var q = try virtio.Queue.init(&ring, num);

    // One descriptor short of a three-segment chain.
    const too_long = [_]virtio.Buf{
        .{ .addr = 1, .len = 1 },
        .{ .addr = 2, .len = 1 },
        .{ .addr = 3, .len = 1 },
    };
    try testing.expectEqual(@as(?u16, null), q.add(&too_long));
    try testing.expectEqual(@as(u16, num), q.free_count);

    // A single-buffer chain takes one descriptor; the second is still free.
    const one = [_]virtio.Buf{.{ .addr = 1, .len = 1 }};
    _ = q.add(&one).?;
    try testing.expectEqual(@as(u16, 1), q.free_count);
    try testing.expectEqual(@as(u16, 1), q.add(&one).?);
    try testing.expectEqual(@as(u16, 0), q.free_count);
    try testing.expectEqual(@as(?u16, null), q.add(&one));
}

test "virtio Queue.init checks size and alignment" {
    const virtio = dev.virtio;
    const need = comptime virtio.Queue.size(4);

    var buf: [need + 8]u8 align(32) = @splat(0);
    try testing.expectError(error.BadQueueSize, virtio.Queue.init(buf[0..need], 0));
    try testing.expectError(error.BadStorageSize, virtio.Queue.init(buf[0 .. need - 1], 4));
    try testing.expectError(error.MisalignedStorage, virtio.Queue.init(buf[1..][0..need], 4));

    // The exact footprint is accepted, and extra bytes are ignored.
    _ = try virtio.Queue.init(buf[0..need], 4);
    const q = try virtio.Queue.init(buf[0 .. need + 8], 4);
    try testing.expectEqual(@as(usize, 0), @intFromPtr(q.desc) % virtio.desc_align);
}

test "virtio Mmio registers lay out as the transport" {
    const virtio = dev.virtio;
    try testing.expectEqual(@as(usize, 0x000), @offsetOf(virtio.Mmio, "magic"));
    try testing.expectEqual(@as(usize, 0x004), @offsetOf(virtio.Mmio, "version"));
    try testing.expectEqual(@as(usize, 0x008), @offsetOf(virtio.Mmio, "device_id"));
    try testing.expectEqual(@as(usize, 0x00c), @offsetOf(virtio.Mmio, "vendor_id"));
    try testing.expectEqual(@as(usize, 0x010), @offsetOf(virtio.Mmio, "device_features"));
    try testing.expectEqual(@as(usize, 0x014), @offsetOf(virtio.Mmio, "device_features_sel"));
    try testing.expectEqual(@as(usize, 0x020), @offsetOf(virtio.Mmio, "driver_features"));
    try testing.expectEqual(@as(usize, 0x024), @offsetOf(virtio.Mmio, "driver_features_sel"));
    try testing.expectEqual(@as(usize, 0x030), @offsetOf(virtio.Mmio, "queue_sel"));
    try testing.expectEqual(@as(usize, 0x034), @offsetOf(virtio.Mmio, "queue_num_max"));
    try testing.expectEqual(@as(usize, 0x038), @offsetOf(virtio.Mmio, "queue_num"));
    try testing.expectEqual(@as(usize, 0x044), @offsetOf(virtio.Mmio, "queue_ready"));
    try testing.expectEqual(@as(usize, 0x050), @offsetOf(virtio.Mmio, "queue_notify"));
    try testing.expectEqual(@as(usize, 0x060), @offsetOf(virtio.Mmio, "interrupt_status"));
    try testing.expectEqual(@as(usize, 0x064), @offsetOf(virtio.Mmio, "interrupt_ack"));
    try testing.expectEqual(@as(usize, 0x070), @offsetOf(virtio.Mmio, "status"));
    try testing.expectEqual(@as(usize, 0x080), @offsetOf(virtio.Mmio, "queue_desc_low"));
    try testing.expectEqual(@as(usize, 0x084), @offsetOf(virtio.Mmio, "queue_desc_high"));
    try testing.expectEqual(@as(usize, 0x090), @offsetOf(virtio.Mmio, "queue_driver_low"));
    try testing.expectEqual(@as(usize, 0x094), @offsetOf(virtio.Mmio, "queue_driver_high"));
    try testing.expectEqual(@as(usize, 0x0a0), @offsetOf(virtio.Mmio, "queue_device_low"));
    try testing.expectEqual(@as(usize, 0x0a4), @offsetOf(virtio.Mmio, "queue_device_high"));
    try testing.expectEqual(@as(usize, 0x0fc), @offsetOf(virtio.Mmio, "config_generation"));
    try testing.expectEqual(@as(usize, 0x100), @offsetOf(virtio.Mmio, "config"));
    try testing.expectEqual(@as(usize, 0x100), @sizeOf(virtio.Mmio));
    try testing.expectEqual(@as(u32, 0x74726976), virtio.magic);
}

test "virtio Mmio configures a queue through its registers" {
    const virtio = dev.virtio;
    var regs: [0x100]u32 align(4) = @splat(0);
    const mmio = virtio.Mmio.initAt(&regs);
    mmio.queue_num_max = 16;

    try mmio.configure(2, 8, virtio.Queue.addrs(8, 0x1_0000_0000));
    try testing.expectEqual(@as(u32, 2), mmio.queue_sel);
    try testing.expectEqual(@as(u32, 8), mmio.queue_num);
    try testing.expectEqual(@as(u32, 0x0000_0000), mmio.queue_desc_low);
    try testing.expectEqual(@as(u32, 0x0000_0001), mmio.queue_desc_high);
    try testing.expectEqual(@as(u32, 0x0000_0080), mmio.queue_driver_low);
    try testing.expectEqual(@as(u32, 0x0000_0001), mmio.queue_driver_high);
    try testing.expectEqual(@as(u32, 0x0000_0098), mmio.queue_device_low);
    try testing.expectEqual(@as(u32, 0x0000_0001), mmio.queue_device_high);
    try testing.expect(mmio.readQueueReady());

    // A size past the device's maximum is refused, and a ready queue must be
    // reset before it can be configured again.
    try testing.expectError(error.QueueTooBig, mmio.configure(2, 32, virtio.Queue.addrs(32, 0)));
    try testing.expectError(error.AlreadyReady, mmio.configure(2, 4, virtio.Queue.addrs(4, 0)));

    mmio.queue_ready = 0;
    try mmio.configure(2, 4, virtio.Queue.addrs(4, 0));
    try testing.expectEqual(@as(u32, 4), mmio.queue_num);
}

test "virtio Mmio reads and writes feature halves" {
    const virtio = dev.virtio;
    var regs: [0x100]u32 align(4) = @splat(0);
    const mmio = virtio.Mmio.initAt(&regs);
    mmio.device_features = 0x1234_5678;
    // The fake register block returns one value for both selector halves, so
    // the two reads show up as a doubled 32-bit word.
    try testing.expectEqual(@as(u64, 0x1234_5678_1234_5678), mmio.readDeviceFeatures());

    mmio.writeDriverFeatures(0x1122_3344_5566_7788);
    // The write leaves the selector on the high half and that half's value in
    // the register; the low half was written before it.
    try testing.expectEqual(@as(u32, 1), mmio.driver_features_sel);
    try testing.expectEqual(@as(u32, 0x1122_3344), mmio.driver_features);
}

test "virtio Device takes published chains and returns them used" {
    const virtio = dev.virtio;
    const num = 8;
    var ring: [virtio.Queue.size(num)]u8 align(16) = @splat(0);
    var q = try virtio.Queue.init(&ring, num);
    var d = try virtio.Device.attach(&ring, num, 0);

    // The driver offers a two-buffer chain; the device end consumes it, fills
    // the writable half, and posts it used.
    var payload: [16]u8 = @splat(0);
    const bufs = [_]virtio.Buf{
        .{ .addr = 0x4000, .len = 8 },
        .{ .addr = @intFromPtr(&payload), .len = payload.len, .device_writes = true },
    };
    const head = q.add(&bufs).?;
    q.publish(head);

    try testing.expectEqual(@as(?u16, head), d.popAvail());
    try testing.expectEqual(@as(?u16, null), d.popAvail());
    const first = d.descAt(head);
    const second = d.descAt(first.next);
    @memset(payload[0..second.len], 0x5a);
    d.pushUsed(head, second.len);

    // The driver end sees the completion and reclaims the chain.
    const elem = q.pop().?;
    try testing.expectEqual(@as(u32, head), elem.id);
    try testing.expectEqual(@as(u32, payload.len), elem.len);
    try testing.expectEqualStrings(&@as([16]u8, @splat(0x5a)), &payload);
    q.reclaim(@intCast(elem.id));
    try testing.expectEqual(@as(u16, num), q.free_count);
}

test "virtio indirect descriptors point one head at a table" {
    const virtio = dev.virtio;
    const num = 4;
    var ring: [virtio.Queue.size(num)]u8 align(16) = @splat(0);
    var q = try virtio.Queue.init(&ring, num);

    var table: [5]virtio.Desc = undefined;
    const segs = [_]virtio.Buf{
        .{ .addr = 0x1000, .len = 4 },
        .{ .addr = 0x2000, .len = 4 },
        .{ .addr = 0x3000, .len = 4 },
        .{ .addr = 0x4000, .len = 8, .device_writes = true },
    };
    const count = virtio.buildIndirect(&table, &segs);
    try testing.expectEqual(@as(u16, 4), count);
    try testing.expectEqual(@as(u64, 0x1000), table[0].addr);
    try testing.expect(table[0].flags & virtio.DescFlag.next != 0);
    try testing.expect(table[3].flags & virtio.DescFlag.next == 0);
    try testing.expect(table[3].flags & virtio.DescFlag.write != 0);

    // One head descriptor carries the whole table, so only one of the queue's
    // four descriptors is spent even though the chain has four buffers.
    const head = q.addIndirect(@intFromPtr(&table), count).?;
    try testing.expectEqual(@as(u16, num - 1), q.free_count);
    const hd = q.descAt(head);
    try testing.expectEqual(@as(u16, virtio.DescFlag.indirect), hd.flags);
    try testing.expectEqual(@as(u32, count * @sizeOf(virtio.Desc)), hd.len);
    try testing.expectEqual(@intFromPtr(&table), hd.addr);
}

test "virtio needEvent matches the EVENT_IDX protocol" {
    const virtio = dev.virtio;
    try testing.expect(virtio.needEvent(5, 6, 5));
    try testing.expect(!virtio.needEvent(10, 6, 5));
    // The comparison wraps at 16 bits, so an index wrap is not a crossing that
    // the event asked for.
    try testing.expect(virtio.needEvent(0xffff, 0, 0xffff));
    try testing.expect(!virtio.needEvent(0xffff, 0xffff, 0));
}

test "virtio Virtqueue publishes and kicks the device" {
    const virtio = dev.virtio;
    const num = 4;
    var regs: [0x100]u32 align(4) = @splat(0);
    var ring: [virtio.Queue.size(num)]u8 align(16) = @splat(0);
    const mmio = virtio.Mmio.initAt(&regs);
    mmio.queue_num_max = num;

    var vq = try virtio.Virtqueue.init(mmio, 1, &ring, num, false);
    try vq.configure(0x8000);
    try testing.expect(mmio.readQueueReady());

    const bufs = [_]virtio.Buf{.{ .addr = 0x1000, .len = 4 }};
    const head = vq.add(&bufs).?;
    try testing.expectEqual(@as(u16, 0), head);
    // Without EVENT_IDX the driver notifies unconditionally.
    try testing.expectEqual(@as(u32, 1), mmio.queue_notify);
}

test "virtio Mmio reads and writes the device config" {
    const virtio = dev.virtio;
    var regs: [0x200]u32 align(4) = @splat(0);
    const mmio = virtio.Mmio.initAt(&regs);
    mmio.writeConfig(0, "virtiofs");
    var out: [8]u8 = undefined;
    mmio.readConfig(0, &out);
    try testing.expectEqualStrings("virtiofs", &out);
    try testing.expectEqual(@as(usize, 0x100), virtio.config_offset);
}

/// fnv is the FNV-1a hash the stress test's two ends compare.
fn fnv(bytes: []const u8) u32 {
    var h: u32 = 2166136261;
    for (bytes) |b| {
        h ^= b;
        h *%= 16777619;
    }
    return h;
}

/// StressCtx is the device end of the two-thread stress test. The driver runs
/// on the test's thread and the device on a spawned one, so the ring is
/// exercised as a real single-producer/single-consumer with the atomics doing
/// the ordering. Descriptor addresses are offsets into the shared region,
/// because both ends live in one address space.
const StressCtx = struct {
    dev: *dev.virtio.Device,
    region: []u8,
    req_len: u32,
    resp_len: u32,
    stop: *std.atomic.Value(bool),

    fn run(self: *StressCtx) void {
        while (!self.stop.load(.acquire)) {
            var any = false;
            while (self.dev.popAvail()) |head| {
                const req = self.dev.descAt(head);
                const resp = self.dev.descAt(req.next);
                const body = self.region[@intCast(req.addr)..][0..req.len];
                const out = self.region[@intCast(resp.addr)..][0..resp.len];
                std.mem.writeInt(u32, out[0..4], std.mem.readInt(u32, body[0..4], .little), .little);
                std.mem.writeInt(u32, out[4..8], fnv(body), .little);
                self.dev.pushUsed(head, resp.len);
                any = true;
            }
            if (!any) std.atomic.spinLoopHint();
        }
    }
};

test "virtio Queue moves 16 MiB across two threads" {
    const virtio = dev.virtio;
    const num: u16 = 256;
    const req_len: u32 = 4096;
    const resp_len: u32 = 16;
    const messages: u32 = 4096;
    const batch: u32 = num / 2;

    const ring_len = comptime std.mem.alignForward(usize, virtio.Queue.size(num), 16);
    const slot_bytes: usize = req_len + resp_len;
    const region = try testing.allocator.alignedAlloc(u8, .fromByteUnits(16), ring_len + num * slot_bytes);
    defer testing.allocator.free(region);

    var q = try virtio.Queue.init(region[0..ring_len], num);
    var d = try virtio.Device.attach(region[0..ring_len], num, 0);
    var stop = std.atomic.Value(bool).init(false);
    var ctx = StressCtx{ .dev = &d, .region = region, .req_len = req_len, .resp_len = resp_len, .stop = &stop };
    const worker = try std.Thread.spawn(.{}, StressCtx.run, .{&ctx});
    defer {
        stop.store(true, .release);
        worker.join();
    }

    var seq: u32 = 0;
    while (seq < messages) {
        const count = @min(batch, messages - seq);
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const req_off = ring_len + @as(usize, (seq + i) % num) * slot_bytes;
            const body = region[req_off..][0..req_len];
            std.mem.writeInt(u32, body[0..4], seq + i, .little);
            for (body[4..], 4..) |*b, j| b.* = @truncate((seq + i) *% 31 +% j);
            const bufs = [_]virtio.Buf{
                .{ .addr = req_off, .len = req_len },
                .{ .addr = req_off + req_len, .len = resp_len, .device_writes = true },
            };
            const head = q.add(&bufs).?;
            q.publish(head);
        }

        // Drain this batch. The device is making progress on another thread.
        var got: u32 = 0;
        while (got < count) {
            while (q.pop()) |elem| {
                const head: u16 = @intCast(elem.id);
                const req = q.descAt(head);
                const resp = q.descAt(req.next);
                const body = region[@intCast(req.addr)..][0..req.len];
                const out = region[@intCast(resp.addr)..][0..resp.len];
                try testing.expectEqual(@as(u32, resp_len), elem.len);
                try testing.expectEqual(fnv(body), std.mem.readInt(u32, out[4..8], .little));
                q.reclaim(head);
                got += 1;
            }
            std.Thread.yield() catch {};
        }
        seq += count;
    }
    // The defer stops the device and joins it.
}

test "virtio ring headers are four-aligned futex words" {
    const virtio = dev.virtio;
    const num = 8;
    var ring: [virtio.Queue.size(num)]u8 align(16) = @splat(0);
    var q = try virtio.Queue.init(&ring, num);
    var d = try virtio.Device.attach(&ring, num, 0);

    // Both ends need the same word to park on, and it must be a legal u32.
    try testing.expectEqual(@as(usize, 0), @intFromPtr(q.availWord()) % 4);
    try testing.expectEqual(@as(usize, 0), @intFromPtr(q.usedWord()) % 4);
    try testing.expectEqual(@intFromPtr(q.availWord()), @intFromPtr(d.availWord()));
    try testing.expectEqual(@intFromPtr(q.usedWord()), @intFromPtr(d.usedWord()));

    // A publish moves the available word; a pushUsed moves the used word.
    const before_avail = q.availWord().*;
    const head = q.add(&[_]virtio.Buf{.{ .addr = 0x1000, .len = 4 }}).?;
    q.publish(head);
    try testing.expect(q.availWord().* != before_avail);

    _ = d.popAvail();
    const before_used = d.usedWord().*;
    d.pushUsed(head, 4);
    try testing.expect(d.usedWord().* != before_used);
}
