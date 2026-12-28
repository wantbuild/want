//! Pretty printer for mycelium AnyValues.
//!
//! `printAnyValue` renders any `values.AnyValue` loaded from a store into a
//! human-readable, multi-line form. Containers (products, sums, arrays) are
//! indented one level per nesting; scalars (bits, integers, strings) are
//! printed on a single line. This is a CLI concern -- the ops themselves never
//! write to the shared process stdout.

const std = @import("std");
const stores = @import("stores");
const values = @import("values.zig");
const types = @import("types.zig");
const dyn = @import("dyn.zig");

pub const max_depth = 64;

/// AnyValue prints `av` to `w`. `alloc` is used for scratch buffers and `s`
/// must contain every blob `av` (and anything it references) depends on.
pub fn AnyValue(w: *std.Io.Writer, io: std.Io, alloc: std.mem.Allocator, s: stores.RO, av: values.AnyValue) !void {
    var p = Printer.init(io, alloc, s, w);
    try p.print(av);
}

/// AnyValueLog prints `av` in a compact single-line form for log messages:
/// `AnyValue{@<value ref>, @<type ref>, <type2>}`. It needs no store access.
pub fn AnyValueLog(w: *std.Io.Writer, av: values.AnyValue) !void {
    try w.print("AnyValue{{@{x}, @{x}, {s}", .{ av.ref.cid, av._type.ref.cid, @tagName(av._type.type2.code) });
    if (av._type.type2.data != 0) try w.print(" {d}", .{av._type.type2.data});
    try w.writeAll("}");
}

/// StringLog prints `s` as a double-quoted, escaped string.
pub fn StringLog(w: *std.Io.Writer, s: []const u8) !void {
    try printString(w, s);
}

pub const Printer = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    s: stores.RO,
    w: *std.Io.Writer,

    pub fn init(io: std.Io, alloc: std.mem.Allocator, s: stores.RO, w: *std.Io.Writer) Printer {
        return .{ .io = io, .alloc = alloc, .s = s, .w = w };
    }

    pub fn print(self: *Printer, av: values.AnyValue) !void {
        const data = try self.loadBlob(av.ref.cid);
        defer self.alloc.free(data);
        try self.printValue(av._type, data, 0, null);
    }

    fn printValue(self: *Printer, at: values.AnyType, data: []const u8, depth: usize, binder: ?values.AnyType) anyerror!void {
        if (depth > max_depth) return self.w.writeAll("<...>");

        var ht = try dyn.ManType.initCtx(self.io, self.alloc, self.s, at, binder);
        defer ht.deinit();
        switch (ht.x) {
            .bit => try self.w.print("{d}", .{@as(u32, if (data.len == 0) 0 else data[0] & 1)}),
            .run => try self.w.writeAll("<run>"),
            .array => |a| try self.printArray(a, data, depth, binder),
            .list => |l| try self.printList(l, data, depth, binder),
            .product => |fields| try self.printProduct(fields, data, depth, binder),
            .sum => |fields| try self.printSum(fields, data, depth, binder),
            .ref => |r| try self.printRef(r, data, depth, binder),
            .distinct => |d| try self.printValue(d.base, data, depth, binder),
            .any_value => try self.printAnyValueInner(data, depth),
            .any_type => try self.printAnyType(data),
            .type2 => try self.printType2(data),
            .proc => try self.w.writeAll("<proc>"),
            .lazy => try self.w.writeAll("<lazy>"),
            .any_prog => try self.w.writeAll("<any-prog>"),
            .any_lazy => try self.w.writeAll("<any-lazy>"),
            .port => try self.w.writeAll("<port>"),
            .tree => |t| {
                const root = try dyn.Type.treeRoot(self.io, t);
                try self.printValue(t.node, data, depth, root);
            },
            .opaque_ => try self.printHex(data),
        }
    }

    fn printArray(self: *Printer, a: types.Array, data: []const u8, depth: usize, binder: ?values.AnyType) anyerror!void {
        // An Array whose element is a bare Bit is an n-bit unsigned integer.
        if (a.elem.type2.code == .BIT) {
            return self.printInt(data, a.len);
        }
        const elem_bits = try self.bitSize(a.elem);
        try self.w.writeAll("[");
        for (0..a.len) |i| {
            const elem = try sliceBits(self.alloc, data, @as(usize, i) * elem_bits, elem_bits);
            defer self.alloc.free(elem);
            try self.w.writeAll("\n");
            try self.indent(depth + 1);
            try self.printValue(a.elem, elem, depth + 1, binder);
            if (i + 1 < a.len) try self.w.writeAll(",");
        }
        if (a.len > 0) {
            try self.w.writeAll("\n");
            try self.indent(depth);
        }
        try self.w.writeAll("]");
    }

    fn printList(self: *Printer, l: types.List, data: []const u8, depth: usize, binder: ?values.AnyType) anyerror!void {
        const lst = decodeList(data);
        const is_string = try self.isByteType(l.elem);
        if (lst.len == 0) {
            return if (is_string) self.w.writeAll("\"\"") else self.w.writeAll("[]");
        }

        // A List of bytes is a string.
        if (is_string) {
            const blob = try self.loadBlob(lst.ref.cid);
            defer self.alloc.free(blob);
            return printString(self.w, blob);
        }

        // Elements are packed bit-tight, so an element may start mid-byte.
        const elem_bits = try self.bitSize(l.elem);
        const blob = try self.loadBlob(lst.ref.cid);
        defer self.alloc.free(blob);
        try self.w.writeAll("[");
        for (0..lst.len) |i| {
            if (i != 0) try self.w.writeAll(", ");
            const elem = try sliceBits(self.alloc, blob, i * elem_bits, elem_bits);
            defer self.alloc.free(elem);
            try self.printValue(l.elem, elem, depth, binder);
        }
        try self.w.writeAll("]");
    }

    fn printProduct(self: *Printer, fields: []align(1) const values.AnyType, data: []const u8, depth: usize, binder: ?values.AnyType) anyerror!void {
        try self.w.writeAll("{");
        var off: usize = 0;
        for (fields, 0..) |f, i| {
            const bits = try self.bitSize(f);
            const elem = try sliceBits(self.alloc, data, off, bits);
            defer self.alloc.free(elem);
            try self.w.writeAll("\n");
            try self.indent(depth + 1);
            try self.w.print("{d}: ", .{i});
            try self.printValue(f, elem, depth + 1, binder);
            if (i + 1 < fields.len) try self.w.writeAll(",");
            off += bits;
        }
        if (fields.len > 0) {
            try self.w.writeAll("\n");
            try self.indent(depth);
        }
        try self.w.writeAll("}");
    }

    fn printSum(self: *Printer, fields: []align(1) const values.AnyType, data: []const u8, depth: usize, binder: ?values.AnyType) anyerror!void {
        var max_bits: usize = 0;
        for (fields) |f| {
            max_bits = @max(max_bits, try self.bitSize(f));
        }
        const tag_bits = tagBits(fields.len);
        const tag: usize = if (tag_bits == 0) 0 else @intCast(readBits(data, max_bits, tag_bits));
        if (tag >= fields.len) return self.w.print("<invalid sum tag {d}>", .{tag});

        const active = fields[tag];
        const bits = try self.bitSize(active);
        const elem = try sliceBits(self.alloc, data, 0, bits);
        defer self.alloc.free(elem);
        try self.w.print(".{d}: ", .{tag});
        try self.printValue(active, elem, depth, binder);
    }

    fn printRef(self: *Printer, r: types.Ref, data: []const u8, depth: usize, binder: ?values.AnyType) anyerror!void {
        const cid = readCID(data);
        const pointee = try self.loadBlob(cid);
        defer self.alloc.free(pointee);
        try self.printValue(r.elem, pointee, depth + 1, binder);
    }

    fn printAnyValueInner(self: *Printer, data: []const u8, depth: usize) anyerror!void {
        const cid = readCID(data);
        const type_data = if (data.len > any_value_type_off) data[any_value_type_off..] else &.{};
        const at = readAnyType(type_data);
        const inner = try self.loadBlob(cid);
        defer self.alloc.free(inner);
        try self.printValue(at, inner, depth, null);
    }

    fn printAnyType(self: *Printer, data: []const u8) anyerror!void {
        const at = readAnyType(data);
        try self.printType(at);
    }

    fn printType2(self: *Printer, data: []const u8) anyerror!void {
        var t2: types.Type2 = undefined;
        @memset(std.mem.asBytes(&t2), 0);
        const n = @min(4, data.len);
        @memcpy(std.mem.asBytes(&t2)[0..n], data[0..n]);
        try self.w.print("<type {s}", .{@tagName(t2.code)});
        if (t2.data != 0) try self.w.print(" {d}", .{t2.data});
        try self.w.writeAll(">");
    }

    fn printType(self: *Printer, at: values.AnyType) anyerror!void {
        try self.w.print("<type {s}", .{@tagName(at.type2.code)});
        if (at.type2.data != 0) try self.w.print(" {d}", .{at.type2.data});
        try self.w.writeAll(">");
    }

    fn printInt(self: *Printer, data: []const u8, bit_count: u32) anyerror!void {
        const bytes = (bit_count + 7) / 8;
        if (bit_count <= 64) {
            var value: u64 = 0;
            for (0..bytes) |i| {
                const b: u64 = if (i < data.len) data[i] else 0;
                value |= b << @intCast(8 * i);
            }
            try self.w.print("{d}", .{value});
        } else {
            try self.printHex(data[0..bytes]);
        }
    }

    fn printHex(self: *Printer, data: []const u8) anyerror!void {
        try self.w.writeAll("0x");
        for (data) |b| try self.w.print("{x:0>2}", .{b});
    }

    fn indent(self: *Printer, depth: usize) anyerror!void {
        for (0..depth) |_| try self.w.writeAll("  ");
    }

    fn bitSize(self: *Printer, at: values.AnyType) anyerror!u32 {
        var ht = try dyn.ManType.init(self.io, self.alloc, self.s, at);
        defer ht.deinit();
        return ht.x.sizeOf(self.io, self.alloc, self.s);
    }

    /// isByteType reports whether `at` is an 8-bit unsigned integer type
    /// (Array[Bit, 8]), i.e. the element type of a String.
    fn isByteType(self: *Printer, at: values.AnyType) anyerror!bool {
        if (at.type2.code != .ARRAY) return false;
        var ht = try dyn.ManType.init(self.io, self.alloc, self.s, at);
        defer ht.deinit();
        const a = ht.x.array;
        return a.len == 8 and a.elem.type2.code == .BIT;
    }

    fn loadBlob(self: *Printer, cid: stores.CID) anyerror![]u8 {
        // Read through a bounded stack buffer; a full read means the blob may
        // be larger, so fall back to a MAX_BLOB_SIZE heap read (never reserve
        // MAX_BLOB_SIZE on the stack).
        var stack: [8192]u8 = undefined;
        const n = try self.s.get(self.io, cid, &stack);
        if (n < stack.len) {
            const buf = try self.alloc.alloc(u8, n);
            @memcpy(buf, stack[0..n]);
            return buf;
        }
        const big = try self.alloc.alloc(u8, stores.MAX_BLOB_SIZE);
        defer self.alloc.free(big);
        const m = try self.s.get(self.io, cid, big);
        return self.alloc.dupe(u8, big[0..m]);
    }
};

const any_value_type_off = @bitSizeOf(values.Ref(values.Opaque)) / 8;

fn printString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '\\' => try w.writeAll("\\\\"),
            '"' => try w.writeAll("\\\""),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => try w.writeByte(ch),
        }
    }
    try w.writeByte('"');
}

const DecodedList = struct { ref: values.Ref(values.Opaque), len: u32 };

fn decodeList(data: []const u8) DecodedList {
    return .{ .ref = .{ .cid = readCID(data) }, .len = readU32(data[32..]) };
}

fn readCID(data: []const u8) stores.CID {
    var c: stores.CID = 0;
    const n = @min(32, data.len);
    for (0..n) |k| c |= @as(stores.CID, data[k]) << @intCast(8 * k);
    return c;
}

fn readU32(data: []const u8) u32 {
    var v: u32 = 0;
    const n = @min(4, data.len);
    for (0..n) |k| v |= @as(u32, data[k]) << @intCast(8 * k);
    return v;
}

fn readAnyType(data: []const u8) values.AnyType {
    var at: values.AnyType = undefined;
    @memset(std.mem.asBytes(&at), 0);
    const tight = comptime (@bitSizeOf(values.AnyType) + 7) / 8;
    const n = @min(tight, data.len);
    @memcpy(std.mem.asBytes(&at)[0..n], data[0..n]);
    return at;
}

fn tagBits(n: usize) usize {
    if (n <= 1) return 0;
    var bits: usize = 1;
    while ((@as(usize, 1) << @intCast(bits)) < n) bits += 1;
    return bits;
}

fn sliceBits(alloc: std.mem.Allocator, value: []const u8, bit_offset: usize, bit_count: usize) ![]u8 {
    if (bit_count > 0 and (bit_offset + bit_count - 1) / 8 >= value.len) return error.TruncatedValue;
    const out = try alloc.alloc(u8, (bit_count + 7) / 8);
    @memset(out, 0);
    for (0..bit_count) |i| {
        const si = bit_offset + i;
        const bit: u8 = (value[si / 8] >> @intCast(si % 8)) & 1;
        out[i / 8] |= bit << @intCast(i % 8);
    }
    return out;
}

fn readBits(value: []const u8, bit_offset: usize, bit_count: usize) u256 {
    var out: u256 = 0;
    for (0..bit_count) |i| {
        const si = bit_offset + i;
        if (si / 8 >= value.len) break;
        const bit: u256 = (value[si / 8] >> @intCast(si % 8)) & 1;
        out |= bit << @intCast(i);
    }
    return out;
}

test {
    _ = @import("print_test.zig");
}
