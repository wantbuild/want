const types = @import("types.zig");
const Builder = @import("Builder.zig");
const isa = @import("isa.zig");
const myc = @import("mycelium.zig");
const std = @import("std");

pub const CID = @import("stores").CID;

pub const Opaque = packed struct {
    var once: myc.Once(dyn.Type, syncMType) = .{};

    /// mtype computes the mycelium type
    pub fn mtype() !dyn.Type {
        return once.get();
    }

    /// syncMType writes the type to s.
    pub fn syncMType(_: std.Io, _: stores.WO) !dyn.Type {
        return dyn.Type{ .opaque_ = .{} };
    }

    pub fn isValue() isValuePrivate {}

    pub fn sync(_: @This(), _: std.Io, _: std.mem.Allocator, _: stores.RO, _: stores.WO) !void {
        return error.CannotSyncOpaque;
    }

    pub fn check(_: @This(), _: std.Io, _: std.mem.Allocator, _: stores.RO) !void {}
};

// Bit is the atomic mycelium Value: one bit, represented as a Zig bool.
pub const Bit = bool;

// Array produces a type capable of holding a mycelium Array.
pub fn Array(comptime T: type, n: comptime_int) type {
    checkIsValue(T);
    if (T == Bit) {
        // An Array of Bits is an n-bit unsigned integer.
        return @Int(.unsigned, n);
    }
    return packed struct(@Int(.unsigned, n * @bitSizeOf(T))) {
        slots: @Int(.unsigned, n * @bitSizeOf(T)),

        pub const elem = T;
        pub const len: u32 = n;
        pub const hasRefs: bool = elem.hasRefs;

        var once: myc.Once(dyn.Type, syncMType) = .{};

        /// mtype computes the mycelium type
        pub fn mtype() !dyn.Type {
            return once.get();
        }

        /// syncMType writes the type to s.
        fn syncMType(io: std.Io, s: stores.WO) !dyn.Type {
            const at = try anyTypeOf(T, io, s);
            return .{ .array = types.Array{ .elem = at, .len = @intCast(n) } };
        }

        pub fn init(slots: [n]T) @This() {
            const Raw = @Int(.unsigned, @bitSizeOf(T));
            const Slots = @Int(.unsigned, n * @bitSizeOf(T));
            var acc: Slots = 0;
            inline for (slots, 0..) |slot, i| {
                acc |= @as(Slots, @as(Raw, @bitCast(slot))) << @intCast(i * @bitSizeOf(T));
            }
            return .{ .slots = acc };
        }

        pub fn sync(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
            if (T == Bit) return;
            const bs = comptime @bitSizeOf(T);
            inline for (0..n) |i| {
                const Raw = @Int(.unsigned, bs);
                const bits: Raw = @truncate(self.slots >> @intCast(i * bs));
                try sync_value(T, io, alloc, src, dst, @bitCast(bits));
            }
        }

        pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
            if (T == Bit) return;
            const bs = comptime @bitSizeOf(T);
            inline for (0..n) |i| {
                const Raw = @Int(.unsigned, bs);
                const bits: Raw = @truncate(self.slots >> @intCast(i * bs));
                try check_value(T, io, alloc, src, @bitCast(bits));
            }
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

pub const Byte = Array(Bit, 8);

comptime {
    assertBitSize(Array(Bit, 3), 3);
    assertBitSize(Array(Bit, 1), 1);
    assertBitSize(Array(Byte, 1), 8);
}

/// Runs are an unknown amount of items stored together.
/// They are what is stored inside a List.
/// Run is only allowed to exist inside a Ref.
/// This type only exists to make expressing Ref(Run) convenient in zig.
pub fn Run(comptime T: type) type {
    checkIsValue(T);

    return struct {
        pub const elem = T;
        pub const is_run = true;

        items: []align(1) const T,

        var once: myc.Once(dyn.Type, syncMType) = .{};

        /// mtype computes the mycelium type
        pub fn mtype() !dyn.Type {
            return once.get();
        }

        /// syncMType writes the type to s.
        pub fn syncMType(io: std.Io, s: stores.WO) !dyn.Type {
            return .{ .run = types.Run{ .elem = try anyTypeOf(T, io, s) } };
        }

        pub fn sync(self: @This(), io: std.Io, a: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
            for (self.items) |item| {
                try sync_value(T, io, a, src, dst, item);
            }
        }

        pub fn check(self: @This(), io: std.Io, a: std.mem.Allocator, src: stores.RO) anyerror!void {
            for (self.items) |item| {
                try check_value(T, io, a, src, item);
            }
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

pub fn Ref(comptime T: type) type {
    checkIsValue(T);
    return packed struct(u256) {
        cid: u256,

        pub const elem = T;
        pub const is_ref = true;

        var once: myc.Once(dyn.Type, syncMType) = .{};

        /// mtype computes the mycelium type
        pub fn mtype() !dyn.Type {
            return once.get();
        }

        /// syncMType writes the type to s.
        fn syncMType(io: std.Io, s: stores.WO) !dyn.Type {
            return .{ .ref = types.Ref{ .elem = try anyTypeOf(T, io, s) } };
        }

        pub fn init(io: std.Io, dst: stores.WO, x: T) !@This() {
            return post(T, io, dst, x);
        }

        pub fn sync(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
            if (comptime elem == Opaque) {
                // Opaque blobs are never copied or descended into. The ref is
                // only valid if its blob already lives in the destination; its
                // owner is responsible for having put it (and its
                // dependencies) there.
                const cids = [_]stores.CID{self.cid};
                if (!try dst.existsAll(io, &cids)) return error.OpaqueNotSynced;
                return;
            }
            const val = try load(elem, io, src, self);
            try sync_value(elem, io, alloc, src, dst, val);
            try stores.copy(io, alloc, src, dst, self.cid, try storeKey(elem, io, dst));
        }

        /// check verifies that the blob this ref names re-posts to the same
        /// CID under elem's store key, then recursively checks the loaded
        /// value. Ref is the base case: composites only recurse into their
        /// elements, so this is the one place actual verification happens.
        pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
            if (comptime elem == Opaque) {
                // An opaque blob has no element type to re-post under; the
                // only verifiable property is presence in the store.
                const cids = [_]stores.CID{self.cid};
                if (!try src.existsAll(io, &cids)) return error.RefMissing;
                return;
            }
            if (comptime isRunType(elem)) {
                // A bare Ref[Run[T]] has no runtime length, so there is no
                // blob to re-post; List handles the actual run data.
                return;
            }
            const val = try strictLoad(elem, io, src, self);
            const rehash = try post(elem, io, stores.Null.wo(), val);
            if (rehash.cid != self.cid) return error.CheckCIDMismatch;
            try check_value(elem, io, alloc, src, val);
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }

        pub fn castOpaque(self: @This()) Ref(Opaque) {
            return self.cast(Opaque);
        }

        pub fn cast(self: @This(), comptime U: type) Ref(U) {
            return .{ .cid = self.cid };
        }
    };
}

// Sum return a mycelium Sum type
pub fn Sum(comptime _fields: []const type) type {
    var max_field_bits: u32 = 0;
    for (_fields) |field| {
        max_field_bits = @max(max_field_bits, @bitSizeOf(field));
    }
    const tag_bits: u32 = if (_fields.len <= 1) 0 else blk: {
        var bits: u32 = 1;
        while ((@as(u32, 1) << bits) < _fields.len) bits += 1;
        break :blk bits;
    };
    const dataType = @Int(.unsigned, max_field_bits);
    const tagType = @Int(.unsigned, tag_bits);
    const total_bits = max_field_bits + tag_bits;

    return packed struct(@Int(.unsigned, total_bits)) {
        data: dataType,
        tag: tagType,

        pub const fields = _fields;

        var once: myc.Once(dyn.Type, syncMType) = .{};

        /// mtype computes the mycelium type
        pub fn mtype() !dyn.Type {
            return once.get();
        }

        /// syncMType writes the type to s.
        fn syncMType(io: std.Io, s: stores.WO) !dyn.Type {
            return .{ .sum = try childAnyTypes(_fields, io, s) };
        }

        pub fn init(comptime T: type, comptime idx: tagType, x: T) @This() {
            inline for (_fields, 0..) |f, i| {
                if (idx == i) if (f != T) @compileError(std.fmt.comptimePrint("set: {} WANT:{} HAVE:{}", .{ i, f, T }));
            }
            if (comptime @bitSizeOf(T) == 0) {
                return .{ .tag = idx, .data = 0 };
            }
            const srcInt = @Int(.unsigned, @bitSizeOf(T));
            const xbits = @as(srcInt, @bitCast(x));
            const data: dataType = @as(dataType, xbits);
            return .{ .tag = idx, .data = data };
        }

        pub fn field(self: @This(), comptime i: comptime_int) fields[i] {
            const ty = fields[i];
            if (comptime @bitSizeOf(ty) == 0) return @bitCast(@as(u0, 0));
            const Raw = @Int(.unsigned, @bitSizeOf(ty));
            const bits: Raw = @truncate(self.data);
            return @bitCast(bits);
        }

        pub fn sync(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
            inline for (_fields, 0..) |T, i| {
                if (self.tag == i) {
                    if (comptime @bitSizeOf(T) == 0) continue;
                    const Raw = @Int(.unsigned, @bitSizeOf(T));
                    const val: T = @bitCast(@as(Raw, @truncate(self.data)));
                    try sync_value(T, io, alloc, src, dst, val);
                }
            }
        }

        /// check first rejects an out-of-range tag, then checks only the
        /// active case (the inactive bits are not part of the value).
        pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
            if (self.tag >= _fields.len) return error.InvalidSumTag;
            inline for (_fields, 0..) |T, i| {
                if (self.tag == i) {
                    if (comptime @bitSizeOf(T) == 0) continue;
                    const Raw = @Int(.unsigned, @bitSizeOf(T));
                    const val: T = @bitCast(@as(Raw, @truncate(self.data)));
                    try check_value(T, io, alloc, src, val);
                }
            }
        }

        pub fn isValue() isValuePrivate {}
    };
}

pub fn Product(comptime _fields: []const type) type {
    @setEvalBranchQuota(1_000_000);
    comptime var bitlen = 0;
    for (_fields) |field| {
        bitlen += @bitSizeOf(field);
    }
    const field_names = comptime blk: {
        var names: [_fields.len][]const u8 = undefined;
        for (0.._fields.len) |i| {
            names[i] = std.fmt.comptimePrint("{d}", .{i});
        }
        break :blk names;
    };
    const field_types = comptime blk: {
        var ftypes: [_fields.len]type = undefined;
        for (_fields, 0..) |field, i| {
            ftypes[i] = field;
        }
        break :blk ftypes;
    };
    const field_attrs: [_fields.len]std.lang.Type.Struct.FieldAttributes = @splat(.{});
    const Inner = @Struct(.@"packed", @Int(.unsigned, bitlen), &field_names, &field_types, &field_attrs);
    return packed struct {
        data: Inner,

        pub const fields = _fields;

        var once: myc.Once(dyn.Type, syncMType) = .{};

        /// mtype computes the mycelium type
        pub fn mtype() !dyn.Type {
            return once.get();
        }

        /// syncMType writes the type to s.
        fn syncMType(io: std.Io, s: stores.WO) !dyn.Type {
            return .{ .product = try childAnyTypes(_fields, io, s) };
        }

        pub fn sync(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
            inline for (_fields, 0..) |T, i| {
                const fname = comptime std.fmt.comptimePrint("{d}", .{i});
                try sync_value(T, io, alloc, src, dst, @field(self.data, fname));
            }
        }

        pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
            inline for (_fields, 0..) |T, i| {
                const fname = comptime std.fmt.comptimePrint("{d}", .{i});
                try check_value(T, io, alloc, src, @field(self.data, fname));
            }
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

/// Distinct pairs a value with a mycelium Distinct descriptor. `base` is the
/// value type stored inline; `mark_fn` supplies the mark AnyValue at runtime.
/// The mark is not stored in the value itself: it is rebuilt
/// (deterministically, hence content-addressed) whenever the descriptor is
/// materialized by `mtype` or `sync`.
pub fn Distinct(comptime base: type, comptime mark_fn: *const fn (std.Io, stores.WO) anyerror!AnyValue) type {
    checkIsValue(base);
    return packed struct {
        inner: base,

        pub const is_distinct = true;
        pub const mark = mark_fn;
        pub const base_elem = base;

        var once: myc.Once(dyn.Type, syncMType) = .{};

        /// mtype computes the mycelium type
        pub fn mtype() !dyn.Type {
            return once.get();
        }

        /// syncMType writes the type to s.
        fn syncMType(io: std.Io, s: stores.WO) !dyn.Type {
            return .{ .distinct = types.Distinct{
                .base = try anyTypeOf(base, io, s),
                .mark = try mark_fn(io, s),
            } };
        }

        pub fn sync(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
            try sync_value(base, io, alloc, src, dst, self.inner);
            // The mark is derived from comptime type information and is
            // content-addressed, so rebuilding it into `dst` matches whatever
            // the source store held.
            _ = try mark_fn(io, dst);
        }

        pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
            try check_value(base, io, alloc, src, self.inner);
            // Rebuild the mark against a null store (pure content hash) and
            // check it against the source store.
            const mark_value = try mark_fn(io, stores.Null.wo());
            try check_value(AnyValue, io, alloc, src, mark_value);
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

pub fn List(comptime T: type) type {
    checkIsValue(T);
    return packed struct {
        ref: Ref(Run(T)),
        len: u32,

        pub const elem = T;

        var once: myc.Once(dyn.Type, syncMType) = .{};

        /// mtype computes the mycelium type
        pub fn mtype() !dyn.Type {
            return once.get();
        }

        /// syncMType writes the type to s.
        fn syncMType(io: std.Io, s: stores.WO) !dyn.Type {
            return .{ .list = types.List{ .elem = try anyTypeOf(T, io, s) } };
        }

        pub fn sync(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
            var scratch = stores.Mem.init(alloc);
            defer scratch.deinit();
            const mt = try syncMType(io, scratch.wo());
            const chain = [_]stores.RO{ src, scratch.ro() };
            const ro = stores.unionRO(&chain[0..]);
            // Sync the list descriptor closure (the List and its element
            // types) before the data blob, mirroring AnyValue.sync.
            const list_at = try AnyType.initDyn(io, scratch.wo(), mt);
            try list_at.sync(io, alloc, ro, dst);
            const lv = List(Opaque){ .ref = .{ .cid = self.ref.cid }, .len = self.len };
            const dval = dyn.Value{
                .mtype = .{ .list = types.List{ .elem = mt.list.elem } },
                .payload = .{ .list = lv },
            };
            try dval.sync(io, alloc, ro, dst);
        }

        /// check verifies the run blob this list names by re-posting it under
        /// the Run[T] store key, then checks each decoded element.
        pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
            const bits = comptime @bitSizeOf(T);
            const total_bytes = (self.len * bits + 7) / 8;
            const blob = try alloc.alloc(u8, total_bytes);
            defer alloc.free(blob);
            if (total_bytes != 0) {
                const got = try src.get(io, self.ref.cid, blob);
                if (got != @as(u32, @intCast(total_bytes))) return error.ShortRead;
            }
            const sk: stores.CID = try storeKey(Run(T), io, stores.Null.wo());
            if (try stores.Null.wo().post(io, sk, blob) != self.ref.cid) return error.CheckCIDMismatch;
            const Raw = @Int(.unsigned, bits);
            var i: usize = 0;
            while (i < self.len) : (i += 1) {
                if (comptime bits == 0) {
                    try check_value(T, io, alloc, src, std.mem.zeroes(T));
                    continue;
                }
                var raw: Raw = 0;
                const base = i * bits;
                for (0..bits) |bit| {
                    const b: Raw = (blob[(base + bit) / 8] >> @intCast((base + bit) % 8)) & 1;
                    raw |= b << @intCast(bit);
                }
                try check_value(T, io, alloc, src, @bitCast(raw));
            }
        }

        /// init posts `items` as a List without copying or allocating. It
        /// requires an element type whose native byte layout already is the
        /// packed wire layout: byte-aligned (@bitSizeOf(T) % 8 == 0), gap-free
        /// (@sizeOf(T) * 8 == @bitSizeOf(T)), and little-endian. For any other
        /// element type use initPacked.
        pub fn init(io: std.Io, wo: stores.WO, items: []const T) !@This() {
            if (items.len > std.math.maxInt(u32)) return error.ListTooLong;
            const bits = @bitSizeOf(T);
            if (comptime bits % 8 != 0 or @sizeOf(T) * 8 != bits or
                @import("builtin").cpu.arch.endian() != .little)
            {
                @compileError("values.List(" ++ @typeName(T) ++ ").init requires a byte-aligned, gap-free, little-endian element type; use initPacked for bit-packed, padded, or big-endian types");
            }
            // The slice's bytes are exactly the packed data blob, so post them
            // directly. The store copies (Mem) or writes (FSStore), so it does
            // not retain `items`.
            //
            // The data blob is a Run(T) of packed elements: it is keyed by the
            // Run type descriptor when the elements carry refs, else 0.
            const sk: stores.CID = try storeKey(Run(T), io, wo);
            const cid = try wo.post(io, sk, std.mem.sliceAsBytes(items));
            return .{ .ref = .{ .cid = cid }, .len = @intCast(items.len) };
        }

        /// initPacked posts `items` as a List, packing them into the canonical
        /// little-endian, LSB-first, gap-free wire layout. It allocates a
        /// temporary packed buffer from `alloc` (byte-aligned, gap-free element
        /// types that init accepts take the zero-copy path instead).
        pub fn initPacked(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, items: []const T) !@This() {
            if (items.len > std.math.maxInt(u32)) return error.ListTooLong;
            const bits = @bitSizeOf(T);
            const total_bytes = (items.len * bits + 7) / 8;
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(alloc);
            try buf.ensureTotalCapacity(alloc, total_bytes);
            buf.items.len = total_bytes;
            // Byte-aligned elements on a little-endian target have a packed
            // layout that is exactly the concatenation of their byte
            // representations, so the generic bit loop below degenerates into a
            // branch-per-bit copy. Copy the bytes directly in that case. The
            // loop's LSB-first bit order matches the native little-endian byte
            // layout, so big-endian targets keep the generic path.
            if (comptime bits % 8 == 0 and @import("builtin").cpu.arch.endian() == .little) {
                const esz = bits / 8;
                for (items, 0..) |item, i| {
                    var m = item;
                    @memcpy(buf.items[i * esz ..][0..esz], asBytes(T, &m));
                }
            } else {
                @memset(buf.items, 0);
                for (items, 0..) |item, i| {
                    var m = item;
                    const elem_bytes = asBytes(T, &m);
                    const base = i * bits;
                    for (0..bits) |bit| {
                        const src_byte = elem_bytes[bit / 8];
                        const v = (src_byte >> @intCast(bit % 8)) & 1;
                        if (v == 1) {
                            const dst = base + bit;
                            buf.items[dst / 8] |= @as(u8, 1) << @intCast(dst % 8);
                        }
                    }
                }
            }
            // The data blob is a Run(T) of packed elements: it is keyed by the
            // Run type descriptor when the elements carry refs, else 0. Keying
            // on the Run type (not Array(T, len)) means every list ref of a
            // given element type shares one storeKey.
            // REFS-POSSIBLE: hasRefs(T) is a structural field scan; a
            // packed-slot element type (e.g. values.Array(Ref(u32), n))
            // hides its Refs inside an integer field, so such a list would
            // post ref-containing data under the 0 salt.
            const sk: stores.CID = try storeKey(Run(T), io, wo);
            const cid = try wo.post(io, sk, buf.items);
            return .{ .ref = .{ .cid = cid }, .len = @intCast(items.len) };
        }

        pub fn loadRun(self: @This(), io: std.Io, a: std.mem.Allocator, s: stores.RO) !Run(T) {
            const bits = comptime @bitSizeOf(T);
            const total_bytes = (self.len * bits + 7) / 8;
            const blob = try a.alloc(u8, total_bytes);
            defer a.free(blob);
            if (total_bytes != 0) {
                const got = try s.get(io, self.ref.cid, blob);
                if (got != total_bytes) return error.ShortRead;
            }
            const items = try a.alloc(T, self.len);
            errdefer a.free(items);
            const Raw = @Int(.unsigned, bits);
            for (items, 0..) |*item, i| {
                if (comptime bits == 0) {
                    item.* = std.mem.zeroes(T);
                    continue;
                }
                var raw: Raw = 0;
                const base = i * bits;
                for (0..bits) |bit| {
                    const b: Raw = (blob[(base + bit) / 8] >> @intCast((base + bit) % 8)) & 1;
                    raw |= b << @intCast(bit);
                }
                item.* = @bitCast(raw);
            }
            return .{ .items = items };
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

/// String is a list of bytes
pub const String = List(u8);

/// Unit is the empty product.
pub const Unit = Product(&.{});

pub fn Lazy(comptime T: type) type {
    return packed struct {
        prog: AnyProg,

        pub const elem = T;

        var once: myc.Once(dyn.Type, syncMType) = .{};

        /// mtype computes the mycelium type
        pub fn mtype() !dyn.Type {
            return once.get();
        }

        /// syncMType writes the type to s.
        pub fn syncMType(io: std.Io, s: stores.WO) !dyn.Type {
            return .{ .lazy = types.Lazy{ .out = try anyTypeOf(T, io, s) } };
        }

        pub fn sync(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
            try self.prog.sync(io, alloc, src, dst);
        }

        pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
            try self.prog.check(io, alloc, src);
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

pub fn Proc(comptime _in: type, comptime _out: type) type {
    return packed struct {
        prog: AnyProg,

        pub const in = _in;
        pub const out = _out;

        var once: myc.Once(dyn.Type, syncMType) = .{};

        /// mtype computes the mycelium type
        pub fn mtype() !dyn.Type {
            return once.get();
        }

        /// syncMType writes the type to s.
        pub fn syncMType(io: std.Io, s: stores.WO) !dyn.Type {
            return .{ .proc = types.Proc{
                .in = try anyTypeOf(_in, io, s),
                .out = try anyTypeOf(_out, io, s),
            } };
        }

        pub fn sync(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
            try self.prog.sync(io, alloc, src, dst);
        }

        pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
            try self.prog.check(io, alloc, src);
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

pub fn Port(comptime _motor: type, comptime _sensor: type) type {
    return packed struct {
        token: u256,

        const motor = _motor;
        const sensor = _sensor;

        var once: myc.Once(dyn.Type, syncMType) = .{};

        /// mtype computes the mycelium type
        pub fn mtype() !dyn.Type {
            return once.get();
        }

        /// syncMType writes the type to s.
        fn syncMType(io: std.Io, s: stores.WO) !dyn.Type {
            return .{ .port = types.Port{
                .motor = try anyTypeOf(_motor, io, s),
                .sensor = try anyTypeOf(_sensor, io, s),
            } };
        }

        pub fn sync(_: @This(), _: std.Io, _: std.mem.Allocator, _: stores.RO, _: stores.WO) anyerror!void {}

        pub fn check(_: @This(), _: std.Io, _: std.mem.Allocator, _: stores.RO) anyerror!void {}

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

pub const AnyLazy = packed struct {
    prog: AnyProg,
    out: AnyType,

    var once: myc.Once(dyn.Type, syncMType) = .{};

    /// mtype computes the mycelium type
    pub fn mtype() !dyn.Type {
        return once.get();
    }

    /// syncMType writes the type to s.
    pub fn syncMType(_: std.Io, _: stores.WO) !dyn.Type {
        return .{ .any_lazy = .{} };
    }

    pub fn sync(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.prog.sync(io, alloc, src, dst);
        try self.out.sync(io, alloc, src, dst);
    }

    pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try self.prog.check(io, alloc, src);
        try self.out.check(io, alloc, src);
    }

    pub fn isValue() isValuePrivate {
        return .{};
    }
};

pub const AnyProg = packed struct(@Int(.unsigned, 256 + 32)) {
    ref: Ref(Opaque),
    len: u31,
    has_data: bool,

    /// progStoreKey returns the salt for a prog blob. A prog with data is a
    /// Product(AnyValue, Array[u32, n]) value, keyed by the cid of posting
    /// that type; a data-less prog blob is keyed by 0.
    pub fn progStoreKey(n: u32, io: std.Io, s: stores.WO) anyerror!stores.CID {
        const u32_at = try anyTypeOf(u32, io, s);
        const arr_at = try AnyType.init(types.Array, io, s, .{ .elem = u32_at, .len = n });
        var ats = [_]AnyType{ try anyTypeOf(AnyValue, io, s), arr_at };
        const at = try AnyType.initDyn(io, s, .{ .product = ats[0..] });
        return at.ref.cid;
    }

    pub fn init(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, data: AnyValue, nodes: []const isa.I) !AnyProg {
        const av_size = @bitSizeOf(AnyValue) / 8;
        const total = av_size + nodes.len * @sizeOf(u32);
        if (total > stores.MAX_BLOB_SIZE) return error.BlobTooLarge;
        // Stage the blob in a bounded stack buffer for the common case; only
        // pathologically large programs touch the heap. Reserving
        // MAX_BLOB_SIZE on the stack makes Debug poison 4 MB per program.
        var stack_buf: [4096]u8 = undefined;
        var heap: ?[]u8 = null;
        defer if (heap) |h| alloc.free(h);
        const buf: []u8 = if (total <= stack_buf.len) stack_buf[0..total] else blk: {
            const h = try alloc.alloc(u8, total);
            heap = h;
            break :blk h;
        };
        @memcpy(buf[0..av_size], std.mem.asBytes(&data)[0..av_size]);
        for (nodes, 0..) |ins, k| {
            const c: u32 = Builder.encode(ins);
            @memcpy(buf[av_size + k * @sizeOf(u32) ..][0..@sizeOf(u32)], std.mem.asBytes(&c));
        }

        const store_key = try progStoreKey(@intCast(nodes.len), io, wo);
        const ref_cid = try wo.post(io, store_key, buf);

        return .{
            .ref = .{ .cid = ref_cid },
            .len = @intCast(nodes.len),
            .has_data = true,
        };
    }

    var once: myc.Once(dyn.Type, syncMType) = .{};

    /// mtype computes the mycelium type
    pub fn mtype() !dyn.Type {
        return once.get();
    }

    /// syncMType writes the type to s.
    pub fn syncMType(_: std.Io, _: stores.WO) !dyn.Type {
        return .{ .any_prog = types.AnyProg{} };
    }

    pub fn sync(self: AnyProg, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        if (try dst.existsUnit(io, self.ref.cid)) return;
        if (self.has_data) {
            // The blob begins with the prog's data AnyValue; sync its
            // dependencies (type descriptor closure + data blobs) before
            // copying the prog blob itself. The whole payload is read to
            // satisfy the store's length contract (a partial read is
            // error.ShortBuffer, not a prefix), then the leading AnyValue is
            // decoded.
            const payload = try alloc.alloc(u8, self.payloadBytes());
            defer alloc.free(payload);
            if (try src.get(io, self.ref.cid, payload) != payload.len) return error.ShortRead;
            var av: AnyValue = undefined;
            @memcpy(asBytes(AnyValue, &av), payload[0..@import("mycelium.zig").ANY_VALUE_BYTES]);
            try av.sync(io, alloc, src, dst);
        }
        // The prog blob is keyed by the cid of posting its Product type when
        // it has data, else 0.
        const sk: stores.CID = if (self.has_data) try progStoreKey(self.len, io, dst) else 0;
        try stores.copy(io, alloc, src, dst, self.ref.cid, sk);
    }

    /// check re-posts the whole program blob under its store key and verifies
    /// the CID is unchanged, then checks the data AnyValue it carries.
    pub fn check(self: AnyProg, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        const payload = try alloc.alloc(u8, self.payloadBytes());
        defer alloc.free(payload);
        if (payload.len != 0) {
            const got = try src.get(io, self.ref.cid, payload);
            if (got != @as(u32, @intCast(payload.len))) return error.ShortRead;
        }
        const sk: stores.CID = if (self.has_data) try progStoreKey(self.len, io, stores.Null.wo()) else 0;
        if (try stores.Null.wo().post(io, sk, payload) != self.ref.cid) return error.CheckCIDMismatch;
        if (self.has_data) {
            var av: AnyValue = undefined;
            @memcpy(asBytes(AnyValue, &av), payload[0..@import("mycelium.zig").ANY_VALUE_BYTES]);
            try av.check(io, alloc, src);
        }
    }

    /// payloadBytes returns the size of the data that self.ref points to in bytes.
    pub fn payloadBytes(self: AnyProg) u32 {
        const data_bytes: u32 = if (self.has_data) @bitSizeOf(AnyValue) / 8 else 0;
        const code_bytes: u32 = @intCast(4 * self.len);
        return code_bytes + data_bytes;
    }

    pub fn isValue() isValuePrivate {
        return .{};
    }
};

/// A self reference to the closest containing Tree.
/// This is what allows recursive types.
pub fn Self() AnyType {
    const allOnesCID: stores.CID = @bitCast(@as([256]u1, @splat(1)));
    return .{ .ref = .{ .cid = allOnesCID }, .type2 = .Tree };
}

pub const AnyType = packed struct {
    ref: Ref(Opaque),
    type2: types.Type2,

    pub fn init(comptime T: type, io: std.Io, s: stores.WO, x: T) !AnyType {
        types.checkIsType(T);
        const ref = try post(T, io, s, x);
        return .{ .ref = ref.castOpaque(), .type2 = type2Of(T) };
    }

    // initDyn builds the AnyType for an already-computed dyn.Type, posting
    // its descriptor payload to `s` and tagging it with the dyn.Type's Type2.
    pub fn initDyn(io: std.Io, s: stores.WO, dt: dyn.Type) !AnyType {
        const cid = try dt.post(io, s);
        return .{ .ref = .{ .cid = cid }, .type2 = dt.mtype() };
    }

    var once: myc.Once(dyn.Type, syncMType) = .{};

    /// mtype computes the mycelium type
    pub fn mtype() !dyn.Type {
        return once.get();
    }

    /// syncMType writes the type to s.
    pub fn syncMType(_: std.Io, _: stores.WO) !dyn.Type {
        return .{ .any_type = types.AnyType{} };
    }

    pub fn sync(self: AnyType, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        if (self.isSelf()) return; // check for the Self sentinel.
        if (try dst.existsUnit(io, self.ref.cid)) return;
        var x = try dyn.ManType.init(io, alloc, src, self);
        defer x.deinit();
        try x.sync(io, alloc, src, dst);
        // The payload's salt is the one its poster used (see dyn.Type.post):
        // the cid of the Type2 tag blob for kinds whose descriptor payload
        // types carry refs, the Type(n)-dependent cid for sums/products, and
        // 0 for kinds whose payload types are ref-less (bit, type2, any_*,
        // opaque).
        const sk: stores.CID = switch (x.x) {
            .sum => |elems| stores.hash(0, std.mem.asBytes(&types.Type2.Sum(@intCast(elems.len)))),
            .product => |elems| stores.hash(0, std.mem.asBytes(&types.Type2.Product(@intCast(elems.len)))),
            .array => stores.hash(0, std.mem.asBytes(&types.Type2.Array)),
            .run => stores.hash(0, std.mem.asBytes(&types.Type2.Run)),
            .ref => stores.hash(0, std.mem.asBytes(&types.Type2.Ref)),
            .list => stores.hash(0, std.mem.asBytes(&types.Type2.List)),
            .lazy => stores.hash(0, std.mem.asBytes(&types.Type2.Lazy)),
            .proc => stores.hash(0, std.mem.asBytes(&types.Type2.Proc)),
            .tree => stores.hash(0, std.mem.asBytes(&types.Type2.Tree)),
            .port => stores.hash(0, std.mem.asBytes(&types.Type2.Port)),
            .distinct => stores.hash(0, std.mem.asBytes(&types.Type2.Distinct)),
            else => 0,
        };
        try stores.copy(io, alloc, src, dst, self.ref.cid, sk);
    }

    // isSelf returns true if this type is a self reference.
    pub fn isSelf(self: AnyType) bool {
        return self == Self();
    }

    /// check re-posts the descriptor payload under its canonical store key
    /// and verifies the CID is unchanged, then checks every child descriptor.
    pub fn check(self: AnyType, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        if (self.isSelf()) return;
        var x = try dyn.ManType.init(io, alloc, src, self);
        defer x.deinit();
        const cid2 = try x.x.post(io, stores.Null.wo());
        if (cid2 != self.ref.cid) return error.CheckCIDMismatch;
        try x.x.check(io, alloc, src);
    }

    pub fn isValue() isValuePrivate {
        return .{};
    }
};

pub const AnyValue = packed struct {
    ref: Ref(Opaque),
    _type: AnyType,

    var once: myc.Once(dyn.Type, syncMType) = .{};

    /// mtype computes the mycelium type
    pub fn mtype() !dyn.Type {
        return once.get();
    }

    /// syncMType writes the type to s.
    pub fn syncMType(_: std.Io, _: stores.WO) !dyn.Type {
        return .{ .any_value = types.AnyValue{} };
    }

    pub fn init(comptime T: type, io: std.Io, s: stores.WO, x: T) !AnyValue {
        checkIsValue(T);
        const at = try anyTypeOf(T, io, s);
        const ref = try post(T, io, s, x);
        return .{ .ref = ref.castOpaque(), ._type = at };
    }

    pub fn sync(self: AnyValue, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self._type.sync(io, alloc, src, dst);

        var cids = [_]stores.CID{self.ref.cid};
        if (try dst.existsAll(io, &cids)) return;
        var val = try dyn.ManValue.init(io, alloc, src, self);
        defer val.deinit();
        try val.sync(io, alloc, src, dst);
        // The value blob is keyed by the cid of posting its type when the
        // value contains refs, else 0.
        const sk: stores.CID = if (try val.x.mtype.containsRefs(io, alloc, src)) self._type.ref.cid else 0;
        try stores.copy(io, alloc, src, dst, self.ref.cid, sk);
    }

    /// check checks the type descriptor, then treats the cell as a Ref[T]
    /// where T is the described type: it re-posts the value blob under T's
    /// store key and verifies the CID, then recursively checks the value.
    pub fn check(self: AnyValue, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try self._type.check(io, alloc, src);
        var x = try dyn.ManType.init(io, alloc, src, self._type);
        defer x.deinit();
        try dyn.checkBlob(io, alloc, src, x.x, self.ref.cid);
    }

    pub fn isValue() isValuePrivate {
        return .{};
    }

    /// unwrap loads self as T, failing with AnyValueUnwrapFail when the
    /// value's descriptor is not exactly T's. Mycelium types are
    /// content-addressed, so a bitwise equal AnyType means an equal type even
    /// when the descriptors were posted to different stores. The one bit that
    /// is not identity is a Proc's type2.data: the spore compiler records the
    /// In-only calling convention there (0 for closures, whose input already
    /// includes the captured context), so it is normalized away before the
    /// comparison.
    pub fn unwrap(self: AnyValue, comptime T: type, io: std.Io, s: stores.RO) !T {
        checkIsValue(T);
        const at = try anyTypeOf(T, io, stores.Null.wo());
        var want = at;
        if (want.type2.code == .PROC) want.type2.data = self._type.type2.data;
        if (want != self._type) return error.AnyValueUnwrapFail;
        const ref = self.ref.cast(T);
        return try load(T, io, s, ref);
    }

    /// fingerprint is the content-address of this AnyValue's *contents*: the
    /// bytes of the type descriptor plus the value reference, hashed with a
    /// zero salt. It identifies the type and value the AnyValue carries, not
    /// the identity of the AnyValue cell itself. Two AnyValues have the same
    /// fingerprint iff they carry the same type and value.
    pub fn fingerprint(self: AnyValue) stores.CID {
        var av = self;
        return stores.hash(0, asBytes(AnyValue, &av));
    }
};

comptime {
    assertBitSize(AnyProg, (256 + 32));
    assertBitSize(AnyValue, 256 + 256 + 32);
    assertBitSize(AnyType, 256 + 32);
    assertBitSize(AnyLazy, 256 + 32 + 256 + 32);
}

/// fingerprint returns the fingerprint of `x` by first placing it in the
/// AnyValue format and then fingerprinting that AnyValue.
///
/// Mycelium fingerprinting is defined on the AnyValue format: an AnyValue is
/// the canonical, fully type-annotated encoding of a value, so hashing its
/// bytes yields a stable identity for the type and value it carries. Other
/// mycelium values cannot be fingerprinted directly and deliberately do not
/// expose a fingerprint method; route them through this function (or through
/// AnyValue.fingerprint on an AnyValue you already hold) so that every
/// fingerprint shares the same AnyValue-based definition.
///
/// The AnyValue is posted to a Null store, whose posts are pure content
/// hashes and never dereference io, so `io` is undefined and posting cannot
/// fail; any error here is unreachable.
pub fn fingerprint(comptime T: type, x: T) stores.CID {
    const io: std.Io = undefined;
    const s = stores.Null.wo();
    const av = AnyValue.init(T, io, s, x) catch unreachable;
    return av.fingerprint();
}

/// Comptime assertion that `T` is exactly `bits` bits wide.
fn assertBitSize(comptime T: type, comptime bits: comptime_int) void {
    if (@bitSizeOf(T) != bits) {
        @compileError("expected " ++ @typeName(T) ++ " to be " ++ std.fmt.comptimePrint("{d}", .{bits}) ++ " bits, got " ++ std.fmt.comptimePrint("{d}", .{@bitSizeOf(T)}) ++ " bits");
    }
}

// isValuePrivate is the return type of the isValue method
// used for structs and unions which are already mycelium values.
pub const isValuePrivate = struct {};

const Type2 = @import("type2.zig").Type2;
/// isValue returns true if this zig type was created by
/// one of the functions in this file, or is a builtin value kind (bool, an
/// unsigned integer, void, or an array of values).
pub inline fn isValue(T: type) bool {
    if (T == Type2) return true;
    if (T == Opaque) return true;
    return switch (@typeInfo(T)) {
        .bool => true,
        .int => true,
        .array => |arr| isValue(arr.child),
        .void => true,
        .@"struct" => hasMethodReturning(T, "isValue", isValuePrivate),
        .@"union" => hasMethodReturning(T, "isValue", isValuePrivate),

        else => false,
    };
}

/// checkIsValue asserts that T is a mycelium Value at compile time.
pub inline fn checkIsValue(comptime T: type) void {
    comptime {
        if (!isValue(T)) @compileError(std.fmt.comptimePrint("{} is not a mycelium value", .{T}));
    }
}

/// Returns true if `T` has a function declaration named `name`
/// whose return type is exactly `ret`.
inline fn hasMethodReturning(comptime T: type, comptime name: []const u8, comptime ret: type) bool {
    if (!@hasDecl(T, name)) return false;

    const decl = @field(T, name);
    const info = @typeInfo(@TypeOf(decl));
    if (info != .@"fn") return false;

    // return_type is `?type`; coerce `ret` to `?type` so a `null`
    // return (noreturn) just compares unequal instead of failing to compile.
    return info.@"fn".return_type == @as(?type, ret);
}

// toBytes converts Value x, of a type defined in this file to an array of u8.
fn toBytes(comptime T: type, bitlen: comptime_int, x: T) [bitlen]u8 {
    if (@hasDecl(T, "toBytes")) {
        return x.toBytes();
    }
    switch (T) {
        else => @compileError(std.fmt.comptimePrint("toBytes on unsupported type {v}", T)),
    }
}

fn fromBytes(comptime T: type, data: []const u8) !T {
    if (@hasDecl(T, "fromBytes")) {
        return T.fromBytes(data);
    }
    switch (T) {
        else => @compileError(std.fmt.comptimePrint("toBytes on unsupported type {v}", T)),
    }
}

/// SelfRef is a fixed 256-bit reference used as the recursive edge inside a
/// `Tree`. Its mycelium descriptor is `Ref[Self]`, so it must only appear
/// inside a Tree node; `Tree` resolves it against the enclosing tree.
pub fn SelfRef() type {
    return packed struct(u256) {
        cid: u256,

        pub const is_ref = true;
        pub const is_self_ref = true;

        pub fn mtype() !dyn.Type {
            return .{ .ref = types.Ref{ .elem = Self() } };
        }

        pub fn syncMType(_: std.Io, _: stores.WO) !dyn.Type {
            return .{ .ref = types.Ref{ .elem = Self() } };
        }

        pub fn sync(_: @This(), _: std.Io, _: std.mem.Allocator, _: stores.RO, _: stores.WO) anyerror!void {
            return error.UnboundSelfRef;
        }

        pub fn check(_: @This(), _: std.Io, _: std.mem.Allocator, _: stores.RO) anyerror!void {
            return error.UnboundSelfRef;
        }

        pub fn isValue() isValuePrivate {}
    };
}

/// Tree wraps a node type as a recursive mycelium type. Recursive edges in
/// Node use SelfRef() (or descriptors containing Self) and are resolved to
/// the enclosing Tree descriptor during sync/check via mycelium's dynamic
/// binder-aware path.
pub fn Tree(comptime Node: type) type {
    checkIsValue(Node);
    return packed struct {
        node: Node,

        pub const node_elem = Node;
        pub const is_tree = true;

        var once: myc.Once(dyn.Type, syncMType) = .{};

        pub fn mtype() !dyn.Type {
            return once.get();
        }

        fn syncMType(io: std.Io, s: stores.WO) !dyn.Type {
            const node_at = try anyTypeOf(Node, io, s);
            return .{ .tree = .{ .node = node_at } };
        }

        pub fn sync(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
            var tmp = stores.Mem.init(alloc);
            defer tmp.deinit();
            const node_at = try anyTypeOf(Node, io, tmp.wo());
            const root_at = try AnyType.initDyn(io, tmp.wo(), .{ .tree = .{ .node = node_at } });
            const dt: dyn.Type = .{ .tree = .{ .node = node_at, .root = root_at } };
            var copy = self;
            const chain = [_]stores.RO{ src, tmp.ro() };
            try dyn.syncBytes(io, alloc, stores.unionRO(&chain[0..]), dst, dt, asBytes(@This(), &copy));
        }

        pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
            var tmp = stores.Mem.init(alloc);
            defer tmp.deinit();
            const node_at = try anyTypeOf(Node, io, tmp.wo());
            const root_at = try AnyType.initDyn(io, tmp.wo(), .{ .tree = .{ .node = node_at } });
            const dt: dyn.Type = .{ .tree = .{ .node = node_at, .root = root_at } };
            var copy = self;
            const chain = [_]stores.RO{ src, tmp.ro() };
            try dyn.checkBytes(io, alloc, stores.unionRO(&chain[0..]), dt, asBytes(@This(), &copy));
        }

        pub fn isValue() isValuePrivate {}
    };
}

const stores = @import("stores");

/// asBytes is just std.mem.asBytes, but correct for packed structs.
pub fn asBytes(comptime T: type, x: *T) *[byteSizeOf(T)]u8 {
    const rem = @bitSizeOf(T) % 8;
    if (rem != 0) {
        const p: [*]u8 = @ptrCast(x);
        const mask: u8 = @as(u8, (@as(u16, 1) << @intCast(rem)) - 1);
        p[byteSizeOf(T) - 1] &= mask; // zero the bit-padding in the last byte
    }
    return @ptrCast(x);
}

fn byteSizeOf(comptime T: type) comptime_int {
    return divCeil(@bitSizeOf(T), 8);
}

fn divCeil(x: comptime_int, q: comptime_int) comptime_int {
    var ret = x / q;
    if (x % q != 0) {
        ret = ret + 1;
    }
    return ret;
}

/// storeKey computes the CID used for the keyed hash.
/// for types which do not contain refs, the storeKey is 0.
/// for types that do contain refs, the storeKey is the Ref from posting that type as a value.
pub fn storeKey(T: type, io: std.Io, wo: stores.WO) anyerror!stores.CID {
    checkIsValue(T);
    // REFS-POSSIBLE: hasRefs is a structural field scan; packed-slot types
    // (e.g. values.Array(Ref(u32), n)) hide Refs inside an integer field and
    // would be keyed 0 here despite containing Refs.
    if (!hasRefs(T)) return 0;
    const mt: dyn.Type = try dynTypeOf(T, io, wo);
    const at = try mt.toAnyType(io, wo);
    return at.ref.cid;
}

// post writes a mycelium Value to the store. Content-addressing (CIDs)
// is deterministic because mycelium value types are packed (no padding)
// and the high bits of the final byte are masked off by asBytes.
pub fn post(T: type, io: std.Io, s: stores.WO, x: T) !Ref(T) {
    if (!isValue(T)) return error.NotAMyceliumValue;
    var x2 = x;
    const sk = try storeKey(T, io, s);
    const cid = try s.post(io, sk, @as([]u8, asBytes(T, &x2)));
    return Ref(T){ .cid = cid };
}

pub fn postCID(T: type, io: std.Io, s: stores.WO, x: T) !CID {
    const ref = try post(T, io, s, x);
    return ref.cid;
}

// load retrieves a mycelium Value from the store.
// load calls std.mem.asBytes to copy data from the ref into
// a new instance of T.
pub fn load(T: type, io: std.Io, s: stores.RO, ref: Ref(T)) !T {
    if (!isValue(T)) return error.NotAMyceliumValue;
    var ret: T = undefined;
    _ = try s.get(io, ref.cid, @as([]u8, asBytes(T, &ret)));
    return ret;
}

/// strictLoad is load, but verifies the store returned exactly T's byte width
/// before trusting the value. check uses it so a short read becomes an error
/// instead of hashing uninitialized bytes.
fn strictLoad(T: type, io: std.Io, s: stores.RO, ref: Ref(T)) !T {
    if (!isValue(T)) return error.NotAMyceliumValue;
    var ret: T = undefined;
    const n = try s.get(io, ref.cid, @as([]u8, asBytes(T, &ret)));
    if (n != @as(u32, @intCast(byteSizeOf(T)))) return error.ShortRead;
    return ret;
}

/// handles special cases like ints and void, which are no-ops when syncing.
/// mostly calls into x.sync at compile time.
pub fn sync_value(comptime T: type, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, x: T) anyerror!void {
    if (!isValue(T)) @compileError("sync called on non-value");
    if (hasSync(T)) {
        return try x.sync(io, alloc, src, dst);
    }
    switch (@typeInfo(T)) {
        .int, .void => {},
        .array => |a| inline for (0..a.len) |i| try sync_value(a.child, io, src, dst, x[i]),
        else => {},
    }
}

inline fn hasSync(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "sync"),
        else => false,
    };
}

/// check_value is the value-side entry point for check: it dispatches to
/// x.check when the type defines one and treats raw ints/void/arrays as
/// transparent, mirroring sync_value.
pub fn check_value(comptime T: type, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, x: T) anyerror!void {
    if (!isValue(T)) @compileError("check called on non-value");
    if (hasCheck(T)) {
        return try x.check(io, alloc, src);
    }
    switch (@typeInfo(T)) {
        .int, .void => {},
        .array => |a| inline for (0..a.len) |i| try check_value(a.child, io, alloc, src, x[i]),
        else => {},
    }
}

inline fn hasCheck(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "check"),
        else => false,
    };
}

inline fn isRunType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "is_run") and T.is_run,
        else => false,
    };
}

const dyn = @import("dyn.zig");

// type2Of returns the Type2 tag for a comptime type T, used to tag the
// AnyType descriptor that AnyType.init posts for T.
fn type2Of(comptime T: type) types.Type2 {
    if (T == anyopaque) return types.Type2.Opaque;
    if (@typeInfo(T) == .@"struct" or @typeInfo(T) == .@"union") {
        // mtype must be a constant: an mtype method (handled by dynTypeOf)
        // is not a types.zig descriptor.
        if (@hasDecl(T, "mtype") and @typeInfo(@TypeOf(T.mtype)) != .@"fn") {
            return switch (T.mtype) {
                .type2 => |t2| t2,
                .bit => types.Type2.Bit,
                .array => types.Type2.Array,
                .run => types.Type2.Run,
                .ref => types.Type2.Ref,
                .sum => |s| types.Type2.Sum(@intCast(s.len)),
                .product => |p| types.Type2.Product(@intCast(p.len)),
                .list => types.Type2.List,
                .lazy => types.Type2.Lazy,
                .proc => types.Type2.Proc,
                .tree => types.Type2.Tree,
                .port => types.Type2.Port,
                .distinct => types.Type2.Distinct,
                .any_prog => types.Type2.AnyProg,
                .any_type => types.Type2.AnyType,
                .any_value => types.Type2.AnyValue,
                .any_lazy => types.Type2.AnyLazy,
                .opaque_ => types.Type2.Opaque,
            };
        }
    }
    return switch (@typeInfo(T)) {
        .bool => types.Type2.Bit,
        .int => types.Type2.Bit,
        .void => types.Type2.Product(0),
        .array => |a| types.Type2.Product(@intCast(a.len)),
        .@"struct" => |s| types.Type2.Product(@intCast(s.fields.len)),
        .@"union" => |u| types.Type2.Sum(@intCast(u.fields.len)),
        .pointer => |p| if (p.size == .slice) types.Type2.List else types.Type2.Ref,
        .@"enum" => |e| type2Of(e.tag_type),
        else => types.Type2.Opaque,
    };
}

// anyTypeOf builds and posts the AnyType descriptor for a comptime value
// type T, recursively posting the descriptors of every child type.
fn anyTypeOf(comptime T: type, io: std.Io, s: stores.WO) !AnyType {
    return AnyType.initDyn(io, s, try dynTypeOf(T, io, s));
}

// childAnyTypes builds the AnyType descriptors for a comptime list of field
// types, posting each child's descriptor (and its children, recursively) to
// `s`. At comptime the backing array is a comptime constant (static
// lifetime); at runtime it is a per-instantiation buffer, valid until the
// next call with the same field types.
fn childAnyTypes(comptime fields: []const type, io: std.Io, s: stores.WO) ![]align(1) const AnyType {
    if (@inComptime()) {
        const array: [fields.len]AnyType = comptime blk: {
            var a: [fields.len]AnyType = undefined;
            for (fields, 0..) |f, i| {
                a[i] = try anyTypeOf(f, io, s);
            }
            break :blk a;
        };
        return @alignCast(array[0..]);
    }
    const S = struct {
        var buf: [fields.len]AnyType = undefined;
    };
    inline for (fields, 0..) |f, i| {
        S.buf[i] = try anyTypeOf(f, io, s);
    }
    return @alignCast(S.buf[0..]);
}

// packAnyTypes packs a comptime list of AnyTypes into an Array(AnyType, n).
fn packAnyTypes(comptime n: u32, comptime fields: []align(1) const AnyType) Array(AnyType, n) {
    comptime var slots: @Int(.unsigned, n * @bitSizeOf(AnyType)) = 0;
    inline for (fields, 0..) |f, i| {
        const Raw = @Int(.unsigned, @bitSizeOf(AnyType));
        const bits: Raw = @bitCast(f);
        slots |= @as(@Int(.unsigned, n * @bitSizeOf(AnyType)), bits) << @intCast(i * @bitSizeOf(AnyType));
    }
    return .{ .slots = slots };
}

/// dynTypeOf returns the dyn.Type for a comptime type T.
fn dynTypeOf(comptime T: type, io: std.Io, s: stores.WO) !dyn.Type {
    if (@typeInfo(T) == .@"struct" or @typeInfo(T) == .@"union") {
        if (@hasDecl(T, "mtype")) {
            // method mtypes compute (and post) their type. Call the store-aware
            // implementation rather than the cached `mtype`: callers pass a
            // real store when the descriptor closure must be posted into it
            // (see anyTypeOf).
            if (@typeInfo(@TypeOf(T.mtype)) == .@"fn") return T.syncMType(io, s);
            // constant mtypes describe a mycelium type (a types.zig descriptor)
            return T.mtype;
        }
    }
    return switch (@typeInfo(T)) {
        .bool => .{ .bit = types.Bit{} },
        .int => |i| blk: {
            // Every unsigned integer — including u1 — is an Array[Bit, n]: a
            // width-n bit string. The leaf Bit is a lone bit (bool).
            const elem = try AnyType.init(types.Bit, io, s, .{});
            break :blk .{ .array = .{ .elem = elem, .len = @intCast(i.bits) } };
        },
        .array => |a| blk: {
            const elem = try anyTypeOf(a.child, io, s);
            break :blk .{ .array = .{ .elem = elem, .len = @intCast(a.len) } };
        },
        .void => .{ .product = &.{} },
        .@"opaque" => .{ .opaque_ = .{} },
        else => @compileError("typeOf: unsupported type " ++ @typeName(T)),
    };
}

// childTypesOf returns the comptime types that make up the semantic structure
// of T, mirroring typeOf: the children whose own descriptors must be posted
// alongside T's descriptor. Leaf kinds (the Bit/bool, void, opaque, any_*,
// prog, etc.) have no children.
fn childTypesOf(comptime T: type) []const type {
    @setEvalBranchQuota(1_000_000);
    if (@typeInfo(T) == .@"struct" or @typeInfo(T) == .@"union") {
        if (@hasDecl(T, "mtype")) {
            return switch (T.mtype) {
                .array, .ref, .list => &.{@field(T, "elem")},
                .sum, .product => @field(T, "fields"),
                .port => &.{ @field(T, "motor"), @field(T, "sensor") },
                .proc => &.{ @field(T, "in"), @field(T, "out") },
                else => &.{},
            };
        }
    }
    return switch (@typeInfo(T)) {
        .bool => &.{},
        .int => &.{Bit},
        .array => |a| &.{a.child},
        .pointer => |p| &.{p.child},
        .void => &.{},
        .@"struct" => |s| blk: {
            const array: [s.fields.len]type = comptime blk2: {
                var a: [s.fields.len]type = undefined;
                for (s.fields, 0..) |f, i| a[i] = f.type;
                break :blk2 a;
            };
            break :blk array[0..];
        },
        .@"union" => |u| blk: {
            const array: [u.fields.len]type = comptime blk2: {
                var a: [u.fields.len]type = undefined;
                for (u.fields, 0..) |f, i| a[i] = f.type;
                break :blk2 a;
            };
            break :blk array[0..];
        },
        else => &.{},
    };
}

/// hasRefs returns true if the zig type T has Refs in it.
fn hasRefs(comptime T: type) bool {
    if (T == Type2) return false;
    const tinfo = @typeInfo(T);
    switch (tinfo) {
        .pointer => |x| {
            if (hasRefs(x.child)) return true;
        },
        .optional => |x| {
            if (hasRefs(x.child)) return true;
        },
        .array => |x| {
            if (hasRefs(x.child)) return true;
        },
        .@"union" => |x| {
            inline for (x.field_types) |ft| {
                if (hasRefs(ft)) return true;
            }
        },
        .@"struct" => |x| {
            if (@hasDecl(T, "is_ref") and T.is_ref) return true;
            // Mycelium container values (Sum/Product) expose their element
            // types through a `fields` decl while storing them in an integer
            // `data` field; scan the decl so Refs hidden in packed slots are
            // seen.
            if (@hasDecl(T, "fields")) {
                inline for (@field(T, "fields")) |ft| {
                    if (hasRefs(ft)) return true;
                }
            }
            inline for (x.field_types) |ft| {
                if (hasRefs(ft)) return true;
            }
        },
        else => {},
    }
    return false;
}
