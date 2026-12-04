//! prog19 is two dnu environments that speak virtio to each other over a
//! shared region, with QEMU none the wiser. Role 0 is the device: it attaches
//! to the ring, drains the driver's available chains, answers each request, and
//! returns it used. Role 1 is the driver: it fills the ring in batches, kicks
//! the device, and checks every response.
//!
//! The ring and every buffer live in the shared region, so the descriptor
//! addresses are the same in both environments. That is the point of this
//! scenario: a virtio device and driver need not be on either side of the
//! hypervisor boundary, only behind the same memory.
//!
//! There are no doorbells and no interrupts. Each end parks on `std.Io` futexes
//! on the ring headers themselves: the driver sleeps on the used word and the
//! device wakes it after `pushUsed`, and the device sleeps on the available
//! word and the driver wakes it after `publish`. That is the only
//! synchronization the ring needs, because both ends are in one kernel and a
//! `futexWake` is an ordinary in-guest notification.

const std = @import("std");
const user = @import("dnu/user");
const virtio = user.dev.virtio;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// shared_base is where the test maps the shared region in every environment.
const shared_base: usize = 0x3_0000_0000;
/// num is the ring size. Two descriptors per message, so half as many messages
/// are in flight as there are descriptors.
const num: u16 = 128;
/// slots is how many request/response buffer pairs the region holds.
const slots: u32 = 128;
/// req_len and resp_len size one message's two buffers.
const req_len: u32 = 1024;
const resp_len: u32 = 16;
/// total is how many messages each role moves, so each direction carries
/// `total * req_len` bytes.
const total: u32 = 4096;
/// batch is how many messages the driver keeps in flight.
const batch: u32 = num / 2;
/// stop_seq marks the final request, the driver's signal that it is done.
const stop_seq: u32 = 0xffff_ffff;

/// Header offsets in the shared region.
const off_dev_done = 0;
const off_ring = 16;

/// ring_bytes is the ring's footprint, rounded up so the buffers start aligned.
const ring_bytes = std.mem.alignForward(usize, virtio.Queue.size(num), 16);
/// off_buffers is where the slot buffers start.
const off_buffers = off_ring + ring_bytes;
/// slot_bytes is one slot's two buffers.
const slot_bytes: usize = req_len + resp_len;

fn reqAddr(slot: u32) u64 {
    return @intCast(shared_base + off_buffers + @as(usize, slot) * slot_bytes);
}

fn respAddr(slot: u32) u64 {
    return reqAddr(slot) + req_len;
}

/// checksum is the FNV-1a hash both roles compute over the request body.
fn checksum(bytes: []const u8) u32 {
    var h: u32 = 2166136261;
    for (bytes) |b| {
        h ^= b;
        h *%= 16777619;
    }
    return h;
}

fn main(init: user.Init) !void {
    if (init.regs[10] == 0) return device(init);
    return driver(init);
}

/// device is the backend: it parks on the available ring word, consumes each
/// published chain, answers it, and wakes the driver on the used ring word.
fn device(init: user.Init) !void {
    const mem = (@as([*]u8, @ptrFromInt(shared_base + off_ring)))[0..virtio.Queue.size(num)];
    var dev = try virtio.Device.attach(mem, num, 0);
    var processed: u32 = 0;
    var stopping = false;

    while (!stopping) {
        // Capture the word before draining: a publish that lands between the
        // drain and the park must leave the word moved, so the park returns.
        const expect = @atomicLoad(u32, dev.availWord(), .acquire);
        var posted: u32 = 0;
        while (dev.popAvail()) |head| {
            const req = dev.descAt(head);
            const resp = dev.descAt(req.next);
            if (req.flags & virtio.DescFlag.write != 0 or resp.flags & virtio.DescFlag.write == 0) {
                user.exit(0x51);
            }
            const body = (@as([*]const u8, @ptrFromInt(@as(usize, @intCast(req.addr)))))[0..req.len];
            const seq = std.mem.readInt(u32, body[0..4], .little);
            const out = (@as([*]u8, @ptrFromInt(@as(usize, @intCast(resp.addr)))))[0..resp.len];
            std.mem.writeInt(u32, out[0..4], seq, .little);
            std.mem.writeInt(u32, out[4..8], checksum(body), .little);
            dev.pushUsed(head, resp.len);
            processed += 1;
            posted += 1;
            if (seq == stop_seq) stopping = true;
        }
        if (posted > 0) init.io.futexWake(u32, dev.usedWord(), std.math.maxInt(u32));
        if (stopping) break;
        init.io.futexWait(u32, dev.availWord(), expect) catch {};
    }

    // Publish the done flag, then wake the driver's final used wait once more
    // in case it parked after the last completion.
    @atomicStore(u32, @as(*u32, @ptrFromInt(shared_base + off_dev_done)), 1, .release);
    init.io.futexWake(u32, dev.usedWord(), std.math.maxInt(u32));

    if (init.stderr) |stderr| {
        var w = stderr;
        try w.print("virtio device: {d} messages\ndev done\n", .{processed});
        try w.flush();
    }
    user.exit(0);
}

/// driver is the front end: it fills the ring in batches, parks on the used ring
/// word until each batch is answered, and checks every response.
fn driver(init: user.Init) !void {
    const mem = (@as([*]u8, @ptrFromInt(shared_base + off_ring)))[0..virtio.Queue.size(num)];
    var q = try virtio.Queue.init(mem, num);
    var seq: u32 = 0;
    var done: u32 = 0;

    while (seq < total) {
        const count = @min(batch, total - seq);
        var i: u32 = 0;
        while (i < count) : (i += 1) fill(&q, (seq + i) % slots, seq + i);
        init.io.futexWake(u32, q.availWord(), std.math.maxInt(u32));
        done += try drain(&q, init.io, count);
        seq += count;
    }

    // The final message is the stop sentinel; its completion tells the driver
    // the device is finished.
    fill(&q, total % slots, stop_seq);
    init.io.futexWake(u32, q.availWord(), std.math.maxInt(u32));
    done += try drain(&q, init.io, 1);

    if (init.stderr) |stderr| {
        var w = stderr;
        try w.print("virtio driver: {d} messages ok\nvring ok\n", .{done - 1});
        try w.flush();
    }
    user.exit(0);
}

/// fill writes message `seq` into slot `slot` and publishes its chain.
fn fill(q: *virtio.Queue, slot: u32, seq: u32) void {
    const body = (@as([*]u8, @ptrFromInt(@as(usize, @intCast(reqAddr(slot))))))[0..req_len];
    std.mem.writeInt(u32, body[0..4], seq, .little);
    for (body[4..], 4..) |*b, j| b.* = @truncate(seq *% 31 +% j);
    const bufs = [_]virtio.Buf{
        .{ .addr = reqAddr(slot), .len = req_len },
        .{ .addr = respAddr(slot), .len = resp_len, .device_writes = true },
    };
    const head = q.add(&bufs) orelse user.exit(0x52);
    q.publish(head);
}

/// drain waits for `count` completions, checking each against its own request,
/// and returns how many it took. It parks on the used ring word, never polling.
fn drain(q: *virtio.Queue, io: std.Io, count: u32) !u32 {
    var got: u32 = 0;
    while (got < count) {
        // The word is read before the drain so a completion that lands after
        // the drain and before the park still reads as a change.
        const expect = @atomicLoad(u32, q.usedWord(), .acquire);
        while (q.pop()) |elem| {
            const head: u16 = @intCast(elem.id);
            const req = q.descAt(head);
            const resp = q.descAt(req.next);
            const req_bytes = (@as([*]const u8, @ptrFromInt(@as(usize, @intCast(req.addr)))))[0..req.len];
            const out = (@as([*]const u8, @ptrFromInt(@as(usize, @intCast(resp.addr)))))[0..resp.len];
            if (elem.len != resp_len) user.exit(0x55);
            if (std.mem.readInt(u32, out[4..8], .little) != checksum(req_bytes)) user.exit(0x54);
            q.reclaim(head);
            got += 1;
        }
        if (got < count) try io.futexWait(u32, q.usedWord(), expect);
    }
    return got;
}

comptime {
    user.entrypoint(&main);
}
