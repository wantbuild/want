//! random is the entropy the machine's device tree carries. QEMU injects a
//! 32-byte seed into `/chosen/rng-seed` before it starts a guest, so the guest
//! can seed its pool from the same value the host chose.
//!
//! The blob is a flattened device tree (DTB). Only the one property is read:
//! the parser walks the structure block looking for the first `rng-seed`
//! property and returns its value. Everything in a DTB is big-endian, whatever
//! the guest's endianness, so the reader is too.

const std = @import("std");

/// Error is why a DTB cannot supply a seed.
pub const Error = error{
    /// The blob is too small, or its structure block runs past its end.
    BadDtb,
    /// The blob is a DTB but carries no `rng-seed` property.
    NotFound,
};

/// magic is the flattened device tree's leading word, `0xd00dfeed`.
const magic: u32 = 0xd00d_feed;

/// The structure-block tokens.
const fdt_begin_node: u32 = 1;
const fdt_end_node: u32 = 2;
const fdt_prop: u32 = 3;
const fdt_nop: u32 = 4;
const fdt_end: u32 = 9;

/// RngSeed is the `/chosen/rng-seed` property of a DTB. `dtb` is the whole
/// blob, mapped read-only; the caller owns its lifetime.
pub const RngSeed = struct {
    dtb: []const u8,

    /// init views `dtb` as a seed source.
    pub fn init(dtb: []const u8) RngSeed {
        return .{ .dtb = dtb };
    }

    /// fill writes the seed into `out`. A property longer than `out` is folded
    /// into it with XOR, and a shorter one is zero-padded, so `out` is always
    /// filled completely.
    pub fn fill(self: RngSeed, out: []u8) Error!void {
        if (out.len == 0) return error.BadDtb;
        const seed = try findRngSeed(self.dtb);
        @memset(out, 0);
        for (seed, 0..) |b, i| out[i % out.len] ^= b;
    }
};

/// findRngSeed walks the structure block and returns the value of the first
/// property named `rng-seed`.
fn findRngSeed(dtb: []const u8) Error![]const u8 {
    // The header is ten big-endian words: magic, totalsize, off_struct,
    // off_strings, off_mem_rsvmap, version, last_comp_version, boot_cpuid,
    // size_strings, size_struct.
    if (dtb.len < 40) return error.BadDtb;
    if (readU32(dtb, 0) != magic) return error.BadDtb;

    const off_struct: usize = readU32(dtb, 8);
    const off_strings: usize = readU32(dtb, 12);
    const size_struct: usize = readU32(dtb, 36);
    const struct_end = std.math.add(usize, off_struct, size_struct) catch return error.BadDtb;
    if (struct_end > dtb.len) return error.BadDtb;

    var off = off_struct;
    while (off + 4 <= struct_end) {
        const token = readU32(dtb, off);
        off += 4;
        switch (token) {
            // A node name is NUL-terminated and padded to a word.
            fdt_begin_node => {
                const nul = std.mem.indexOfScalar(u8, dtb[off..struct_end], 0) orelse return error.BadDtb;
                off = std.mem.alignForward(usize, off + nul + 1, 4);
            },
            fdt_end_node, fdt_nop => {},
            // A prop is a length, a string-table offset, then the value.
            fdt_prop => {
                if (off + 8 > struct_end) return error.BadDtb;
                const len: usize = readU32(dtb, off);
                const nameoff: usize = readU32(dtb, off + 4);
                off += 8;
                if (off + len > struct_end) return error.BadDtb;
                const value = dtb[off..][0..len];
                off = std.mem.alignForward(usize, off + len, 4);
                const name_off = std.math.add(usize, off_strings, nameoff) catch continue;
                if (name_off >= dtb.len) continue;
                const end = std.mem.indexOfScalar(u8, dtb[name_off..], 0) orelse continue;
                if (std.mem.eql(u8, dtb[name_off..][0..end], "rng-seed")) return value;
            },
            fdt_end => break,
            else => return error.BadDtb,
        }
    }
    return error.NotFound;
}

/// readU32 reads the big-endian word at `off`. Callers bound-check `off`.
fn readU32(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .big);
}

/// putU32 writes a big-endian word at `off`, for building a test DTB.
fn putU32(buf: []u8, off: u32, v: u32) void {
    std.mem.writeInt(u32, buf[off..][0..4], v, .big);
}

/// buildDtb writes a minimal DTB holding `/chosen/rng-seed = seed` into `buf`
/// and returns the slice written.
fn buildDtb(buf: []u8, seed: [32]u8) []u8 {
    const off_struct: u32 = 40;
    const struct_len: u32 = 4 + 4 + 4 + 8 + 4 + 4 + 4 + 32 + 4 + 4 + 4;
    const off_strings: u32 = off_struct + struct_len;
    const strings = "rng-seed\x00";
    const total: u32 = off_strings + strings.len;
    std.debug.assert(buf.len >= total);

    putU32(buf, 0, magic);
    putU32(buf, 4, total);
    putU32(buf, 8, off_struct);
    putU32(buf, 12, off_strings);
    putU32(buf, 16, 0);
    putU32(buf, 20, 17);
    putU32(buf, 24, 16);
    putU32(buf, 28, 0);
    putU32(buf, 32, strings.len);
    putU32(buf, 36, struct_len);

    var o: u32 = off_struct;
    putU32(buf, o, fdt_begin_node);
    o += 4;
    buf[o] = 0;
    o += 4; // root node name "\0", padded
    putU32(buf, o, fdt_begin_node);
    o += 4;
    @memcpy(buf[o..][0..7], "chosen\x00");
    o += 8;
    putU32(buf, o, fdt_prop);
    o += 4;
    putU32(buf, o, 32);
    o += 4;
    putU32(buf, o, 0);
    o += 4;
    @memcpy(buf[o..][0..32], &seed);
    o += 32;
    putU32(buf, o, fdt_end_node);
    o += 4;
    putU32(buf, o, fdt_end_node);
    o += 4;
    putU32(buf, o, fdt_end);
    o += 4;

    @memcpy(buf[off_strings..][0..strings.len], strings);
    return buf[0..total];
}

test "RngSeed reads /chosen/rng-seed from a DTB" {
    var buf: [256]u8 = undefined;
    var want: [32]u8 = undefined;
    for (&want, 0..) |*b, i| b.* = @intCast(i + 1);
    const dtb = buildDtb(&buf, want);
    var got: [32]u8 = undefined;
    try RngSeed.init(dtb).fill(&got);
    try std.testing.expectEqual(want, got);
}

test "RngSeed rejects a blob that is not a DTB" {
    var buf: [8]u8 = @splat(0);
    var got: [32]u8 = undefined;
    try std.testing.expectError(error.BadDtb, RngSeed.init(&buf).fill(&got));
}
