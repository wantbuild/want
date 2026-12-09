//! json.zig decodes an HTTP JSON response into a mycelium value of a type the
//! VM supplied (the doStringJSON port case). The type is a runtime descriptor,
//! not a Zig type, so this is a type-directed encoder: it walks the descriptor
//! and the std.json tree together and builds the value's wire bytes.
//!
//! Supported shapes are the ones a JSON API response uses: structs (Distinct
//! over Product, field names from the myccanon TypeInfo mark), Lists, unsigned
//! integers (Array[Bit, n]), bools, and String (List of bytes). A JSON number
//! assigned to a String becomes its decimal text, so APIs that report numeric
//! ids as numbers can decode into String fields. Values are packed
//! little-endian, LSB-first, matching mycelium's canonical layout.

const std = @import("std");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");

/// toAnyValue parses `json` as a value of `at` and posts it, returning the
/// AnyValue. `alloc` is scratch (an arena the caller owns); the returned
/// value's blobs live in `wo`.
pub fn toAnyValue(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, at: myc.AnyType, json: std.json.Value) !myc.AnyValue {
    const enc = try encode(io, alloc, ro, wo, at, json);
    const key: stores.CID = if (try containsRefs(io, alloc, ro, at)) at.ref.cid else 0;
    const cid = try wo.post(io, key, enc.bytes);
    return .{ .ref = .{ .cid = cid }, ._type = at };
}

/// Encoded is one value's wire bytes and its exact bit length.
const Encoded = struct { bytes: []u8, bits: usize };

fn encode(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, at: myc.AnyType, json: std.json.Value) !Encoded {
    var mt = try myc.ManagedType.init(io, alloc, ro, at);
    defer mt.deinit();
    return switch (mt.x) {
        .bit => encodeBit(alloc, json),
        .array => |a| encodeArray(io, alloc, ro, wo, a, json),
        .list => |l| encodeList(io, alloc, ro, wo, l, json),
        .distinct => |d| encodeDistinct(io, alloc, ro, wo, d, json),
        else => error.UnsupportedJsonType,
    };
}

fn encodeBit(alloc: std.mem.Allocator, json: std.json.Value) !Encoded {
    const b = switch (json) {
        .bool => |v| v,
        .integer => |v| v != 0,
        else => return error.JsonTypeMismatch,
    };
    const bytes = try alloc.alloc(u8, 1);
    bytes[0] = @intFromBool(b);
    return .{ .bytes = bytes, .bits = 1 };
}

fn encodeArray(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, a: myc.ArrayType, json: std.json.Value) !Encoded {
    // Array[Bit, n] is the wire form of an n-bit unsigned integer.
    if (a.elem.type2.code == .BIT) {
        const n: usize = a.len;
        const v: u64 = switch (json) {
            .integer => |i| if (i < 0) return error.JsonTypeMismatch else @intCast(i),
            else => return error.JsonTypeMismatch,
        };
        const nbytes = (n + 7) / 8;
        const bytes = try alloc.alloc(u8, nbytes);
        @memset(bytes, 0);
        var x = v;
        for (bytes) |*b| {
            b.* = @truncate(x);
            x >>= 8;
        }
        // Mask the high padding of the last byte (mycelium drops it).
        if (n % 8 != 0 and nbytes > 0) bytes[nbytes - 1] &= (@as(u8, 1) << @intCast(n % 8)) - 1;
        return .{ .bytes = bytes, .bits = n };
    }

    const arr = switch (json) {
        .array => |x| x,
        else => return error.JsonTypeMismatch,
    };
    if (arr.items.len != a.len) return error.JsonLengthMismatch;
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    var off: usize = 0;
    for (arr.items) |item| {
        const enc = try encode(io, alloc, ro, wo, a.elem, item);
        try appendBits(&out, &off, enc.bytes, enc.bits);
    }
    return .{ .bytes = try out.toOwnedSlice(), .bits = off };
}

fn encodeList(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, l: myc.ListType, json: std.json.Value) !Encoded {
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    var off: usize = 0;
    var count: usize = 0;
    switch (json) {
        // A String is a List of bytes; its JSON form is a string.
        .string => |s| {
            for (s) |byte| {
                const b = [_]u8{byte};
                try appendBits(&out, &off, &b, 8);
                count += 1;
            }
        },
        .array => |arr| {
            for (arr.items) |item| {
                const enc = try encode(io, alloc, ro, wo, l.elem, item);
                try appendBits(&out, &off, enc.bytes, enc.bits);
                count += 1;
            }
        },
        // A JSON number assigned to a byte list becomes its decimal text, so
        // an API that reports numeric ids as numbers can be decoded into
        // String fields (GitHub's release/asset ids).
        .integer => |v| {
            if (!try isByteElem(io, alloc, ro, l.elem)) return error.JsonTypeMismatch;
            var buf: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return error.JsonTypeMismatch;
            for (text) |byte| {
                const b = [_]u8{byte};
                try appendBits(&out, &off, &b, 8);
                count += 1;
            }
        },
        else => return error.JsonTypeMismatch,
    }

    const run_key = try listRunKey(io, alloc, ro, wo, l.elem);
    const cid = try wo.post(io, run_key, out.items);
    var bytes: [36]u8 = undefined;
    @memcpy(bytes[0..32], std.mem.asBytes(&cid));
    std.mem.writeInt(u32, bytes[32..36], @intCast(count), .little);
    return .{ .bytes = try alloc.dupe(u8, &bytes), .bits = 288 };
}

fn encodeDistinct(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, d: myc.DistinctType, json: std.json.Value) !Encoded {
    if (!try myccanon.isStruct(d)) return error.UnsupportedJsonType;

    var base = try myc.ManagedType.init(io, alloc, ro, d.base);
    defer base.deinit();
    const fields = switch (base.x) {
        .product => |f| f,
        else => return error.UnsupportedJsonType,
    };
    const info = try myccanon.getTypeInfo(io, alloc, ro, d);
    defer myccanon.freeTypeInfo(alloc, info);

    const obj = switch (json) {
        .object => |o| o,
        else => return error.JsonTypeMismatch,
    };
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    var off: usize = 0;
    for (fields, 0..) |field_ty, i| {
        const name = fieldNameByIndex(info, i) orelse return error.UnsupportedJsonType;
        const jv = obj.get(name) orelse return error.MissingJsonField;
        const enc = try encode(io, alloc, ro, wo, field_ty, jv);
        try appendBits(&out, &off, enc.bytes, enc.bits);
    }
    return .{ .bytes = try out.toOwnedSlice(), .bits = off };
}

/// listRunKey returns the store key a list's element run blob is posted under:
/// the Run(elem) descriptor's cid when elements carry refs, else 0, matching
/// values.List's keying.
fn listRunKey(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, elem: myc.AnyType) !stores.CID {
    var mt = try myc.ManagedType.init(io, alloc, ro, elem);
    defer mt.deinit();
    if (!try mt.x.containsRefs(io, alloc, ro)) return 0;
    const run_at = try (myc.DynType{ .run = .{ .elem = elem } }).toAnyType(io, wo);
    return run_at.ref.cid;
}

/// isByteElem reports whether `elem` is the 8-bit integer array a String's
/// elements are.
fn isByteElem(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, elem: myc.AnyType) !bool {
    var mt = try myc.ManagedType.init(io, alloc, ro, elem);
    defer mt.deinit();
    return switch (mt.x) {
        .array => |a| a.elem.type2.code == .BIT and a.len == 8,
        else => false,
    };
}

fn containsRefs(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, at: myc.AnyType) !bool {
    var mt = try myc.ManagedType.init(io, alloc, ro, at);
    defer mt.deinit();
    return mt.x.containsRefs(io, alloc, ro);
}

fn fieldNameByIndex(info: myccanon.TypeInfo, idx: usize) ?[]const u8 {
    for (info.fields) |f| {
        if (f.index == idx) return f.name;
    }
    return null;
}

/// appendBits appends `nbits` bits of `src` (LSB-first within each byte) at
/// the current bit offset `off`, growing `out` and zeroing new bytes.
fn appendBits(out: *std.array_list.Managed(u8), off: *usize, src: []const u8, nbits: usize) !void {
    const total = off.* + nbits;
    const need = (total + 7) / 8;
    if (out.items.len < need) {
        const old = out.items.len;
        try out.resize(need);
        @memset(out.items[old..], 0);
    }
    for (0..nbits) |i| {
        const bit = (src[i / 8] >> @intCast(i % 8)) & 1;
        if (bit != 0) {
            const d = off.* + i;
            out.items[d / 8] |= @as(u8, 1) << @intCast(d % 8);
        }
    }
    off.* = total;
}
