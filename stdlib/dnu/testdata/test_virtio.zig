//! test_virtio is the contract for the cross-boundary virtio test: the host
//! lays a split ring and its buffers into the scenario region, boots a dnu
//! guest under QEMU with that RAM shared, and serves the ring as the device.
//!
//! The guest reaches the region at `scenario_va`; the host reaches the same
//! bytes in its mapping of the RAM file at `scenario_addr`. A descriptor must
//! name a guest physical address, so the guest adds `delta` (the constant
//! `scenario_addr - scenario_va`) to the address it uses. Both ends are then
//! talking about the same bytes, one through the guest and one through QEMU's
//! shared RAM: no device model is involved.

const std = @import("std");

/// magic identifies the config, so a stale or misloaded blob is caught.
pub const magic: u32 = 0x5652_5431; // "VRT1"

/// scenario_va is where the boot maps the scenario region into the guest.
pub const scenario_va: u64 = 0x6_0000_0000;

/// HeaderBytes is the page the config sits in; the ring starts on the next
/// page so both ends can 16-align it without arithmetic surprises.
pub const header_bytes: u32 = 4096;

/// Config is the host's description of the layout it chose. The ring and the
/// slot buffers follow the config in the scenario region; every offset is
/// relative to `scenario_va`.
pub const Config = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    /// num is the split ring's size, in descriptors.
    num: u32,
    /// req_len and resp_len size one message's two buffers.
    req_len: u32,
    resp_len: u32,
    /// messages is how many messages the guest moves.
    messages: u32,
    /// ring_off is where the ring starts; buf_off is where the slot buffers do.
    ring_off: u32,
    buf_off: u32,
    /// done is written by the guest once it has checked every response.
    done: u32 = 0,
    _pad: u32 = 0,
    /// delta is `scenario_addr - scenario_va`, the guest physical address of a
    /// scenario byte minus its virtual address.
    delta: i64,
};

/// reqVa and respVa are the guest virtual addresses of one slot's buffers.
pub fn reqVa(c: *const Config, slot: u32) u64 {
    return scenario_va + c.buf_off + @as(u64, slot) * (c.req_len + c.resp_len);
}

pub fn respVa(c: *const Config, slot: u32) u64 {
    return reqVa(c, slot) + c.req_len;
}

/// gpa turns a scenario virtual address into the guest physical address a
/// descriptor must carry.
pub fn gpa(va: u64, delta: i64) u64 {
    return @intCast(@as(i64, @intCast(va)) + delta);
}

/// checksum is the FNV-1a hash both ends compute over a request.
pub fn checksum(bytes: []const u8) u32 {
    var h: u32 = 2166136261;
    for (bytes) |b| {
        h ^= b;
        h *%= 16777619;
    }
    return h;
}

test "contract addresses are the scenario base plus the host's offsets" {
    const c = Config{
        .num = 64,
        .req_len = 256,
        .resp_len = 16,
        .messages = 8,
        .ring_off = 4096,
        .buf_off = 8192,
        .delta = -0x1000,
    };
    try std.testing.expectEqual(scenario_va + 8192, reqVa(&c, 0));
    try std.testing.expectEqual(scenario_va + 8192 + 272, reqVa(&c, 1));
    try std.testing.expectEqual(scenario_va + 8192 + 256, respVa(&c, 0));
    try std.testing.expectEqual(gpa(scenario_va + 8192, -0x1000), scenario_va + 8192 - 0x1000);
}
