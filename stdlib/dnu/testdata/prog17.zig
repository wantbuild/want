//! prog17 is the guest half of the cross-boundary virtio test. It runs as PID
//! 1, reads the `test_virtio.Config` the host wrote at the start of the
//! scenario region, and drives a split ring the host also laid out there. The
//! host serves the ring as the device from its mapping of the shared RAM file,
//! so every message crosses the QEMU boundary: the guest writes the request and
//! the host reads it, the host writes the response and the guest reads it.
//!
//! The guest reaches the region at `scenario_va`; a descriptor must name a
//! guest physical address, so it adds the config's `delta` to each address.

const std = @import("std");
const user = @import("dnu/user");
const virtio = user.dev.virtio;
const contract = @import("test_virtio.zig");
const Config = contract.Config;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn main(init: user.Init) !void {
    _ = init;
    const c: *const Config = @ptrFromInt(contract.scenario_va);
    if (c.magic != contract.magic) user.exit(0xee);
    const num: u16 = @intCast(c.num);
    const ring = (@as([*]u8, @ptrFromInt(contract.scenario_va + @as(u64, c.ring_off))))[0..virtio.Queue.size(num)];
    var q = try virtio.Queue.init(ring, num);

    // Keep at most half the descriptors in flight, so each message's pair fits
    // and the used ring cannot overrun.
    const window: u32 = @max(1, @min(c.num / 2, c.messages));
    var seq: u32 = 0;
    while (seq < c.messages) {
        const count = @min(window, c.messages - seq);
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const slot = (seq + i) % c.num;
            const req_va = contract.reqVa(c, slot);
            const body = (@as([*]u8, @ptrFromInt(@as(usize, @intCast(req_va)))))[0..c.req_len];
            std.mem.writeInt(u32, body[0..4], seq + i, .little);
            for (body[4..], 4..) |*b, j| b.* = @truncate((seq + i) *% 31 +% j);
            const bufs = [_]virtio.Buf{
                .{ .addr = contract.gpa(req_va, c.delta), .len = c.req_len },
                .{ .addr = contract.gpa(contract.respVa(c, slot), c.delta), .len = c.resp_len, .device_writes = true },
            };
            const head = q.add(&bufs) orelse user.exit(0x52);
            q.publish(head);
        }

        // Wait for the host to answer this batch and check each response. The
        // host is polling the ring, so there is no doorbell to wait on: the
        // driver drains until it has them all.
        var got: u32 = 0;
        while (got < count) {
            while (q.pop()) |elem| {
                const head: u16 = @intCast(elem.id);
                const req = q.descAt(head);
                const resp = q.descAt(req.next);
                const req_bytes = (@as([*]const u8, @ptrFromInt(@as(usize, @intCast(@as(i64, @intCast(req.addr)) - c.delta)))))[0..req.len];
                const out = (@as([*]const u8, @ptrFromInt(@as(usize, @intCast(@as(i64, @intCast(resp.addr)) - c.delta)))))[0..resp.len];
                if (elem.len != c.resp_len) user.exit(0x55);
                if (std.mem.readInt(u32, out[4..8], .little) != contract.checksum(req_bytes)) user.exit(0x54);
                q.reclaim(head);
                got += 1;
            }
        }
        seq += count;
    }

    // Tell the host every message is checked; it stops serving and reaps QEMU.
    const done: *u32 = @ptrFromInt(contract.scenario_va + @as(u64, @offsetOf(Config, "done")));
    @atomicStore(u32, done, 1, .release);
    user.exit(0);
}

comptime {
    user.entrypointBoot(&main);
}
