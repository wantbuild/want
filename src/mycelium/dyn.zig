const std = @import("std");
const stores = @import("stores");
const values = @import("values.zig");
const types = @import("types.zig");
const myc = @import("mycelium.zig");

const Type2 = types.Type2;

/// Type is the tagged union discriminating the concrete mycelium type
/// representations loaded by `Type.init`.
pub const Type = union(enum) {
    type2: Type2,
    bit: types.Bit,
    array: types.Array,
    run: types.Run,
    ref: types.Ref,
    sum: Sum,
    product: Product,
    list: types.List,
    lazy: types.Lazy,
    proc: types.Proc,
    tree: Tree,
    port: types.Port,
    distinct: types.Distinct,
    any_prog: types.AnyProg,
    any_type: types.AnyType,
    any_value: types.AnyValue,
    any_lazy: types.AnyLazy,
    opaque_: types.Opaque,

    pub const Sum = []align(1) const values.AnyType;
    pub const Product = []align(1) const values.AnyType;

    /// Tree is a recursive type descriptor together with the root AnyType
    /// that binds its Self references. root is null only for descriptors
    /// synthesized in-memory (e.g. for descriptor encoding), in which case
    /// it is derived from node.
    pub const Tree = struct {
        node: values.AnyType,
        root: ?values.AnyType = null,
    };

    /// resolveSelf replaces a Self sentinel with the enclosing tree binder.
    fn resolveSelf(at: values.AnyType, binder: ?values.AnyType) !values.AnyType {
        if (at.isSelf()) return binder orelse at;
        return at;
    }

    /// treeRoot returns the AnyType of the Tree descriptor itself.
    pub fn treeRoot(io: std.Io, t: Tree) !values.AnyType {
        if (t.root) |r| return r;
        const cid = try (Type{ .tree = t }).post(io, stores.Null.wo());
        return .{ .ref = .{ .cid = cid }, .type2 = Type2.Tree };
    }

    /// eql reports whether two types match exactly: same kind, and
    /// structurally identical descriptors.
    pub fn eql(ta: Type, tb: Type) bool {
        if (std.meta.activeTag(ta) != std.meta.activeTag(tb)) return false;
        return switch (ta) {
            .type2 => |x| x == tb.type2,
            .bit => true,
            .array => |x| x.len == tb.array.len and x.elem == tb.array.elem,
            .run => |x| x.elem == tb.run.elem,
            .ref => |x| x.elem == tb.ref.elem,
            .sum => |x| eqlAnyTypes(x, tb.sum),
            .product => |x| eqlAnyTypes(x, tb.product),
            .list => |x| x.elem == tb.list.elem,
            .lazy => |x| x.out == tb.lazy.out,
            .proc => |x| x.in == tb.proc.in and x.out == tb.proc.out,
            .tree => |x| x.node == tb.tree.node,
            .port => |x| x.motor == tb.port.motor and x.sensor == tb.port.sensor,
            .distinct => |x| x.base == tb.distinct.base and x.mark == tb.distinct.mark,
            .any_prog, .any_type, .any_value, .any_lazy, .opaque_ => true,
        };
    }

    fn eqlAnyTypes(xs: []align(1) const values.AnyType, ys: []align(1) const values.AnyType) bool {
        if (xs.len != ys.len) return false;
        for (xs, ys) |x, y| {
            if (x != y) return false;
        }
        return true;
    }

    // mtype returns the mycelium type of this mycelium value (mycelium Types are Values)
    // the type of a mycelium type is always a Type2
    pub fn mtype(self: Type) Type2 {
        return switch (self) {
            .type2 => Type2._Type2,
            .bit => Type2.Bit,
            .array => Type2.Array,
            .run => Type2.Run,
            .ref => Type2.Ref,
            .sum => |x| Type2.Sum(@intCast(x.len)),
            .product => |x| Type2.Product(@intCast(x.len)),
            .list => Type2.List,
            .lazy => Type2.Lazy,
            .proc => Type2.Proc,
            .tree => Type2.Tree,
            .distinct => Type2.Distinct,
            .port => Type2.Port,
            .any_prog => Type2.AnyProg,
            .any_type => Type2.AnyType,
            .any_value => Type2.AnyValue,
            .any_lazy => Type2.AnyLazy,
            .opaque_ => Type2.Opaque,
        };
    }

    /// posts this Type's descriptor payload to the provided store.
    pub fn post(self: Type, io: std.Io, dst: stores.WO) !stores.CID {
        switch (self) {
            .sum, .product => |x| {
                // AnyType is 288 bits in a 48-byte struct, so it carries 12
                // bytes of alignment padding per element: the tight descriptor
                // must be built element by element. Stage it in a bounded
                // stack buffer rather than reserving MAX_BLOB_SIZE (Debug
                // poisons the whole 4 MB on every call, which dominated the
                // build's spore/mvm compile path). Only pathologically large
                // sums/products touch the heap.
                const tight = comptime (@bitSizeOf(values.AnyType) + 7) / 8;
                const total = x.len * tight;
                if (total > stores.MAX_BLOB_SIZE) return error.BlobTooLarge;
                var stack_buf: [4096]u8 = undefined;
                var heap: ?[]u8 = null;
                defer if (heap) |h| std.heap.smp_allocator.free(h);
                const buf: []u8 = if (total <= stack_buf.len) stack_buf[0..total] else blk: {
                    const h = try std.heap.smp_allocator.alloc(u8, total);
                    heap = h;
                    break :blk h;
                };
                for (x, 0..) |at, i| {
                    var a = at;
                    @memcpy(buf[i * tight ..][0..tight], values.asBytes(values.AnyType, &a));
                }
                // compute the storeKey, which is the cid of the
                const sk: stores.CID = switch (self) {
                    .sum => try values.postCID(Type2, io, dst, Type2.Sum(@intCast(x.len))),
                    .product => try values.postCID(Type2, io, dst, Type2.Product(@intCast(x.len))),
                    else => unreachable,
                };
                return try dst.post(io, sk, buf);
            },
            .type2 => |x| {
                const ref = try values.post(Type2, io, dst, x);
                return ref.cid;
            },
            .opaque_ => {
                // the opaque type descriptor carries no bits.
                return try dst.post(io, 0, &[_]u8{});
            },
            .tree => |x| {
                const desc = types.Tree{ .node = x.node };
                const ref = try values.post(types.Tree, io, dst, desc);
                return ref.cid;
            },
            inline else => |x| {
                const ref = try values.post(@TypeOf(x), io, dst, x);
                return ref.cid;
            },
        }
    }

    /// toAnyType posts the Type's payload data to the store
    /// then wraps the returned ref in an AnyType.
    pub fn toAnyType(self: Type, io: std.Io, dst: stores.WO) !values.AnyType {
        const cid = try self.post(io, dst);
        return .{ .ref = .{ .cid = cid }, .type2 = self.mtype() };
    }

    pub fn asValue(self: Type) Value {
        return .{ .type_ = self };
    }

    /// sync copies this type descriptor's child types into `dst`.
    pub fn sync(self: Type, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        switch (self) {
            .sum, .product => |x| for (x) |at| try at.sync(io, alloc, src, dst),
            .array => |a| try a.sync(io, alloc, src, dst),
            .run => |r| try r.sync(io, alloc, src, dst),
            .ref => |r| try r.sync(io, alloc, src, dst),
            .list => |l| try l.sync(io, alloc, src, dst),
            .lazy => |l| try l.sync(io, alloc, src, dst),
            .proc => |p| try p.sync(io, alloc, src, dst),
            .tree => |t| try t.node.sync(io, alloc, src, dst),
            .port => |p| try p.sync(io, alloc, src, dst),
            .distinct => |d| try d.sync(io, alloc, src, dst),
            // leaf kinds have no child types
            else => {},
        }
    }

    /// check verifies every child descriptor of this type, recursively. The
    /// descriptor payload itself is re-posted by the AnyType that wraps it
    /// (values.AnyType.check), which owns the CID.
    pub fn check(self: Type, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        switch (self) {
            .sum, .product => |x| for (x) |at| try at.check(io, alloc, src),
            .array => |a| try a.elem.check(io, alloc, src),
            .run => |r| try r.elem.check(io, alloc, src),
            .ref => |r| try r.elem.check(io, alloc, src),
            .list => |l| try l.elem.check(io, alloc, src),
            .lazy => |l| try l.out.check(io, alloc, src),
            .proc => |p| {
                try p.in.check(io, alloc, src);
                try p.out.check(io, alloc, src);
            },
            .tree => |t| try t.node.check(io, alloc, src),
            .port => |p| {
                try p.motor.check(io, alloc, src);
                try p.sensor.check(io, alloc, src);
            },
            .distinct => |d| {
                try d.base.check(io, alloc, src);
                try d.mark.check(io, alloc, src);
            },
            // leaf kinds have no child types
            else => {},
        }
    }

    /// containsRefs reports whether a value of this type can reference blobs
    /// outside its own inline representation. It mirrors the comptime
    /// hasRefs(T) field scan: ref/list/any_* values carry a Ref field, and
    /// sums/products/arrays recurse into their element types.
    pub fn containsRefs(self: Type, io: std.Io, alloc: std.mem.Allocator, s: stores.RO) anyerror!bool {
        return self.containsRefsCtx(io, alloc, s, null, 0);
    }

    fn containsRefsCtx(self: Type, io: std.Io, alloc: std.mem.Allocator, s: stores.RO, binder: ?values.AnyType, depth: u32) anyerror!bool {
        if (depth > 64) return error.InvalidRecursiveType;
        return switch (self) {
            .ref, .list, .lazy, .proc, .any_prog, .any_type, .any_value, .any_lazy => true,
            .sum, .product => |elems| blk: {
                for (elems) |e| {
                    var e_ty = try ManType.initCtx(io, alloc, s, e, binder);
                    defer e_ty.deinit();
                    if (try e_ty.x.containsRefsCtx(io, alloc, s, binder, depth + 1)) break :blk true;
                }
                break :blk false;
            },
            .array => |a| blk: {
                var elem_ty = try ManType.initCtx(io, alloc, s, a.elem, binder);
                defer elem_ty.deinit();
                break :blk try elem_ty.x.containsRefsCtx(io, alloc, s, binder, depth + 1);
            },
            .run => |r| blk: {
                var elem_ty = try ManType.initCtx(io, alloc, s, r.elem, binder);
                defer elem_ty.deinit();
                break :blk try elem_ty.x.containsRefsCtx(io, alloc, s, binder, depth + 1);
            },
            .distinct => |d| blk: {
                var base_ty = try ManType.initCtx(io, alloc, s, d.base, binder);
                defer base_ty.deinit();
                break :blk try base_ty.x.containsRefsCtx(io, alloc, s, binder, depth + 1);
            },
            .tree => |t| blk: {
                const root = try treeRoot(io, t);
                var node_ty = try ManType.initCtx(io, alloc, s, t.node, root);
                defer node_ty.deinit();
                break :blk try node_ty.x.containsRefsCtx(io, alloc, s, root, depth + 1);
            },
            else => false,
        };
    }

    /// sizeOf returns the size of an instance of the type, in bits.
    pub fn sizeOf(self: Type, io: std.Io, alloc: std.mem.Allocator, s: stores.RO) anyerror!myc.Size {
        return self.sizeOfCtx(io, alloc, s, null, 0);
    }

    fn sizeOfCtx(self: Type, io: std.Io, alloc: std.mem.Allocator, s: stores.RO, binder: ?values.AnyType, depth: u32) anyerror!myc.Size {
        if (depth > 64) return error.UnknownSize;
        return switch (self) {
            .type2 => |t2| t2.sizeOf(),
            .bit => myc.BIT_BITS,
            .array => |a| blk: {
                var elem_ty = try ManType.initCtx(io, alloc, s, a.elem, binder);
                defer elem_ty.deinit();
                break :blk a.len * (try elem_ty.x.sizeOfCtx(io, alloc, s, binder, depth + 1));
            },
            .ref => myc.REF_BITS,
            .run => error.UnknownSize,
            .sum => |elems| blk: {
                var max_bits: myc.Size = 0;
                for (elems) |e| {
                    var e_ty = try ManType.initCtx(io, alloc, s, e, binder);
                    defer e_ty.deinit();
                    max_bits = @max(max_bits, try e_ty.x.sizeOfCtx(io, alloc, s, binder, depth + 1));
                }
                const tag_bits: myc.Size = if (elems.len <= 1) 0 else blk2: {
                    var bits: usize = 1;
                    while ((@as(usize, 1) << @intCast(bits)) < elems.len) bits += 1;
                    break :blk2 @intCast(bits);
                };
                break :blk max_bits + tag_bits;
            },
            .product => |elems| blk: {
                var total: myc.Size = 0;
                for (elems) |e| {
                    var e_ty = try ManType.initCtx(io, alloc, s, e, binder);
                    defer e_ty.deinit();
                    total += try e_ty.x.sizeOfCtx(io, alloc, s, binder, depth + 1);
                }
                break :blk total;
            },
            .list => myc.LIST_BITS,
            .lazy => myc.LAZY_BITS,
            .proc => myc.PROC_BITS,
            .port => myc.PORT_BITS,
            .tree => |t| blk: {
                const root = try treeRoot(io, t);
                var base_ty = try ManType.initCtx(io, alloc, s, t.node, root);
                defer base_ty.deinit();
                break :blk try base_ty.x.sizeOfCtx(io, alloc, s, root, depth + 1);
            },
            .distinct => |d| blk: {
                var base_ty = try ManType.initCtx(io, alloc, s, d.base, binder);
                defer base_ty.deinit();
                break :blk try base_ty.x.sizeOfCtx(io, alloc, s, binder, depth + 1);
            },
            .any_prog => myc.ANY_PROG_BITS,
            .any_type => myc.ANY_TYPE_BITS,
            .any_value => myc.ANY_VALUE_BITS,
            .any_lazy => myc.ANY_LAZY_BITS,
            .opaque_ => 0,
        };
    }
};

/// Value is capable of representing any mycelium value at runtime.
pub const Value = struct {
    /// mtype is the mycelium Type, known at runtime.
    mtype: Type,
    /// payload is the data representing the Value
    payload: union(enum) {
        bit: values.Bit,
        array: Array,
        ref: stores.CID,
        sum: Sum,
        product: Product,
        list: List,
        lazy: Lazy,
        proc: Proc,
        port: Port,
        distinct: *const Value,
        tree: *const Value,
        any_prog: values.AnyProg,
        any_type: values.AnyType,
        any_value: values.AnyValue,
        any_lazy: values.AnyLazy,
        opaque_: void,

        type_: Type,
        type2: types.Type2,
    },

    pub const Array = []u8;
    pub const Product = []u8;
    pub const Sum = []u8;
    pub const List = values.List(values.Opaque);
    pub const Lazy = values.AnyProg;
    pub const Proc = values.AnyProg;
    pub const Port = [myc.PORT_BITS / 8]u8;

    /// sync copies every blob this value depends on into `dst`. `mtype` is the
    /// concrete type of this value (needed to interpret the erased
    /// array/sum/product/ref/list payloads).
    pub fn sync(self: Value, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        return self.syncCtx(io, alloc, src, dst, null);
    }

    fn syncCtx(self: Value, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, binder: ?values.AnyType) anyerror!void {
        switch (self.payload) {
            .ref => |x| try syncRef(io, alloc, src, dst, self.mtype.ref, x, binder),
            .list => |x| try syncList(io, alloc, src, dst, self.mtype.list, x, binder),
            .array => |x| try syncArray(io, alloc, src, dst, self.mtype.array, x, binder),
            .sum => |x| try syncSum(io, alloc, src, dst, self.mtype.sum, x, binder),
            .product => |x| try syncProduct(io, alloc, src, dst, self.mtype.product, x, binder),
            .lazy, .proc, .any_prog => |x| try x.sync(io, alloc, src, dst),
            .distinct => |inner| try inner.syncCtx(io, alloc, src, dst, binder),
            .tree => |inner| {
                const root = try Type.treeRoot(io, self.mtype.tree);
                try inner.syncCtx(io, alloc, src, dst, root);
            },
            .any_type => |x| try x.sync(io, alloc, src, dst),
            .any_value => |x| try x.sync(io, alloc, src, dst),
            .any_lazy => |x| try x.sync(io, alloc, src, dst),
            .type_ => |x| try x.sync(io, alloc, src, dst),
            .bit, .port, .type2, .opaque_ => {},
        }
    }

    /// check verifies every blob this value depends on, without copying. It
    /// mirrors sync, except that Ref/list/any_* blobs are re-posted to a null
    /// store and their CIDs compared, and an out-of-range Sum tag is an error.
    pub fn check(self: Value, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        return self.checkCtx(io, alloc, src, null);
    }

    fn checkCtx(self: Value, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, binder: ?values.AnyType) anyerror!void {
        switch (self.payload) {
            .ref => |x| try checkRef(io, alloc, src, self.mtype.ref, x, binder),
            .list => |x| try checkList(io, alloc, src, self.mtype.list, x, binder),
            .array => |x| try checkArray(io, alloc, src, self.mtype.array, x, binder),
            .sum => |x| try checkSum(io, alloc, src, self.mtype.sum, x, binder),
            .product => |x| try checkProduct(io, alloc, src, self.mtype.product, x, binder),
            .lazy, .proc, .any_prog => |x| try x.check(io, alloc, src),
            .distinct => |inner| try inner.checkCtx(io, alloc, src, binder),
            .tree => |inner| {
                const root = try Type.treeRoot(io, self.mtype.tree);
                try inner.checkCtx(io, alloc, src, root);
            },
            .any_type => |x| try x.check(io, alloc, src),
            .any_value => |x| try x.check(io, alloc, src),
            .any_lazy => |x| try x.check(io, alloc, src),
            .type_ => |x| try x.check(io, alloc, src),
            .bit, .port, .type2, .opaque_ => {},
        }
    }

    fn checkRef(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, ty: types.Ref, cid: stores.CID, binder: ?values.AnyType) !void {
        const elem_at = try Type.resolveSelf(ty.elem, binder);
        if (elem_at.type2.code == .RUN) return;
        if (elem_at.type2.code == .OPAQUE) {
            const cids = [_]stores.CID{cid};
            if (!try src.existsAll(io, &cids)) return error.RefMissing;
            return;
        }
        var elem_ty = try ManType.initCtx(io, alloc, src, elem_at, binder);
        defer elem_ty.deinit();
        try checkBlobCtx(io, alloc, src, elem_ty.x, cid, binder);
    }

    fn checkList(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, lt: types.List, list: List, binder: ?values.AnyType) anyerror!void {
        var elem_ty = try ManType.initCtx(io, alloc, src, lt.elem, binder);
        defer elem_ty.deinit();
        const elem_bits = try elem_ty.x.sizeOfCtx(io, alloc, src, binder, 0);
        const total_bytes: usize = (@as(usize, list.len) * elem_bits + 7) / 8;
        const blob = try alloc.alloc(u8, total_bytes);
        defer alloc.free(blob);
        if (total_bytes != 0) {
            if (try src.get(io, list.ref.cid, blob) != @as(u32, @intCast(total_bytes))) return error.ShortRead;
        }
        const runType = Type{ .run = .{ .elem = lt.elem } };
        const sk: stores.CID = if (try runType.containsRefsCtx(io, alloc, src, binder, 0))
            (try runType.toAnyType(io, stores.Null.wo())).ref.cid
        else
            0;
        if (try stores.Null.wo().post(io, sk, blob) != list.ref.cid) return error.CheckCIDMismatch;
        var i: usize = 0;
        while (i < list.len) : (i += 1) {
            if (elem_bits == 0) continue;
            const elem = try sliceBits(alloc, blob, i * elem_bits, elem_bits);
            defer alloc.free(elem);
            try checkPayload(io, alloc, src, elem_ty.x, elem, binder);
        }
    }

    fn checkArray(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, a: types.Array, value: []const u8, binder: ?values.AnyType) anyerror!void {
        var elem_ty = try ManType.initCtx(io, alloc, src, a.elem, binder);
        defer elem_ty.deinit();
        const elem_bits = try elem_ty.x.sizeOfCtx(io, alloc, src, binder, 0);
        if (elem_bits == 0) return;
        if (!(try elem_ty.x.containsRefsCtx(io, alloc, src, binder, 0))) return;
        for (0..a.len) |i| {
            const elem = try sliceBits(alloc, value, @as(usize, i) * elem_bits, elem_bits);
            defer alloc.free(elem);
            try checkPayload(io, alloc, src, elem_ty.x, elem, binder);
        }
    }

    fn checkSum(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, elems: Type.Sum, value: []const u8, binder: ?values.AnyType) anyerror!void {
        var max_bits: usize = 0;
        for (elems) |e| {
            var e_ty = try ManType.initCtx(io, alloc, src, e, binder);
            defer e_ty.deinit();
            max_bits = @max(max_bits, try e_ty.x.sizeOfCtx(io, alloc, src, binder, 0));
        }
        const tag_bits = tagBits(elems.len);
        const tag: usize = if (tag_bits == 0) 0 else @intCast(readBits(value, max_bits, tag_bits));
        if (tag >= elems.len) return error.InvalidSumTag;
        var active_ty = try ManType.initCtx(io, alloc, src, elems[tag], binder);
        defer active_ty.deinit();
        const bits = try active_ty.x.sizeOfCtx(io, alloc, src, binder, 0);
        const elem = try sliceBits(alloc, value, 0, bits);
        defer alloc.free(elem);
        try checkPayload(io, alloc, src, active_ty.x, elem, binder);
    }

    fn checkProduct(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, elems: Type.Product, value: []const u8, binder: ?values.AnyType) anyerror!void {
        var off: usize = 0;
        for (elems) |e| {
            var e_ty = try ManType.initCtx(io, alloc, src, e, binder);
            defer e_ty.deinit();
            const b = try e_ty.x.sizeOfCtx(io, alloc, src, binder, 0);
            const elem = try sliceBits(alloc, value, off, b);
            defer alloc.free(elem);
            try checkPayload(io, alloc, src, e_ty.x, elem, binder);
            off += b;
        }
    }

    fn checkAnyValue(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, value: []const u8) anyerror!void {
        const tight = comptime (@bitSizeOf(values.AnyValue) + 7) / 8;
        var av: values.AnyValue = std.mem.zeroes(values.AnyValue);
        @memcpy(std.mem.asBytes(&av)[0..@min(tight, value.len)], value[0..@min(tight, value.len)]);
        try av.check(io, alloc, src);
    }

    fn checkAnyType(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, value: []const u8) anyerror!void {
        const tight = comptime (@bitSizeOf(values.AnyType) + 7) / 8;
        var at: values.AnyType = std.mem.zeroes(values.AnyType);
        @memcpy(std.mem.asBytes(&at)[0..@min(tight, value.len)], value[0..@min(tight, value.len)]);
        try at.check(io, alloc, src);
    }

    fn checkType2Payload(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, t2: types.Type2, value: []const u8, binder: ?values.AnyType) anyerror!void {
        _ = binder;
        const tight = comptime (@bitSizeOf(values.AnyType) + 7) / 8;
        if (value.len * 8 < t2.sizeOf()) return;
        switch (t2.code) {
            .BIT, .OPAQUE, .ANY, .TYPE2 => {},
            .ARRAY, .REF, .RUN, .LIST, .LAZY, .TREE => try anyTypeFromBits(value, 0).check(io, alloc, src),
            .PROC, .PORT => {
                try anyTypeFromBits(value, 0).check(io, alloc, src);
                try anyTypeFromBits(value, tight).check(io, alloc, src);
            },
            .DISTINCT => {
                try anyTypeFromBits(value, 0).check(io, alloc, src);
                const av_tight = comptime (@bitSizeOf(values.AnyValue) + 7) / 8;
                var mark: values.AnyValue = std.mem.zeroes(values.AnyValue);
                @memcpy(std.mem.asBytes(&mark)[0..av_tight], value[tight..][0..av_tight]);
                try mark.check(io, alloc, src);
            },
            .SUM, .PRODUCT => {
                var k: usize = 0;
                while (k < t2.data) : (k += 1) try anyTypeFromBits(value, k * tight).check(io, alloc, src);
            },
        }
    }

    /// checkPayload checks a raw value payload of the erased type `ty`: the
    /// element of an array, the active case of a sum, a product field. It is
    /// the check counterpart of syncPayload.
    fn checkPayload(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, ty: Type, value: []const u8, binder: ?values.AnyType) anyerror!void {
        switch (ty) {
            .ref => |r| {
                const cid: stores.CID = readBits(value, 0, 256);
                try checkRef(io, alloc, src, r, cid, binder);
            },
            .list => |l| {
                const cid: stores.CID = readBits(value, 0, 256);
                const len: u32 = @intCast(readBits(value, 256, 32));
                try checkList(io, alloc, src, l, .{ .ref = .{ .cid = cid }, .len = len }, binder);
            },
            .array => |a| try checkArray(io, alloc, src, a, value, binder),
            .sum => |elems| try checkSum(io, alloc, src, elems, value, binder),
            .product => |elems| try checkProduct(io, alloc, src, elems, value, binder),
            .any_value => try checkAnyValue(io, alloc, src, value),
            .any_type => try checkAnyType(io, alloc, src, value),
            .type2 => |t2| try checkType2Payload(io, alloc, src, t2, value, binder),
            .distinct => |d| {
                var base_ty = try ManType.initCtx(io, alloc, src, d.base, binder);
                defer base_ty.deinit();
                try checkPayload(io, alloc, src, base_ty.x, value, binder);
            },
            .tree => |t| {
                const root = try Type.treeRoot(io, t);
                var node_ty = try ManType.initCtx(io, alloc, src, t.node, root);
                defer node_ty.deinit();
                try checkPayload(io, alloc, src, node_ty.x, value, root);
            },
            .lazy, .proc, .any_prog => {
                const tight = comptime (@bitSizeOf(values.AnyProg) + 7) / 8;
                var x: values.AnyProg = std.mem.zeroes(values.AnyProg);
                @memcpy(std.mem.asBytes(&x)[0..@min(tight, value.len)], value[0..@min(tight, value.len)]);
                try x.check(io, alloc, src);
            },
            .any_lazy => {
                const tight = comptime (@bitSizeOf(values.AnyLazy) + 7) / 8;
                var x: values.AnyLazy = std.mem.zeroes(values.AnyLazy);
                @memcpy(std.mem.asBytes(&x)[0..@min(tight, value.len)], value[0..@min(tight, value.len)]);
                try x.check(io, alloc, src);
            },
            else => {},
        }
    }

    fn syncRef(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, ty: types.Ref, cid: stores.CID, binder: ?values.AnyType) !void {
        const elem_at = try Type.resolveSelf(ty.elem, binder);
        // A Ref[Run[T]] names a run of unknown length (its length lives with
        // the List that carries it), so there is no inline value to
        // materialize here. Sync only the Run descriptor; list data blobs are
        // handled by syncList, which knows the length.
        if (elem_at.type2.code == .RUN) {
            try elem_at.sync(io, alloc, src, dst);
            return;
        }
        // A Ref[Opaque] is never copied or descended into. It is only valid if
        // its blob already lives in the destination; its owner is responsible
        // for having put it (and its dependencies) there.
        if (elem_at.type2.code == .OPAQUE) {
            const cids = [_]stores.CID{cid};
            if (!try dst.existsAll(io, &cids)) return error.OpaqueNotSynced;
            return;
        }
        const pointee = values.AnyValue{ .ref = .{ .cid = cid }, ._type = elem_at };
        try pointee.sync(io, alloc, src, dst);
    }

    fn syncList(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, lt: types.List, list: List, binder: ?values.AnyType) anyerror!void {
        var cids = [_]stores.CID{list.ref.cid};
        if (try dst.existsAll(io, &cids)) return;
        const arrType = Type{ .array = .{ .elem = lt.elem, .len = list.len } };
        const n_bits = try arrType.sizeOfCtx(io, alloc, src, binder, 0);
        const buf = try alloc.alloc(u8, (n_bits + 7) / 8);
        defer alloc.free(buf);
        const n = try src.get(io, list.ref.cid, buf);
        try syncArray(io, alloc, src, dst, arrType.array, buf[0..n], binder);
        // The data blob is keyed by the cid of posting its Run type when the
        // elements carry refs, else 0. Keying on the Run type (not
        // Array[elem, len]) means every list ref of a given element type
        // shares one storeKey.
        const runType = Type{ .run = .{ .elem = lt.elem } };
        const sk: stores.CID = if (try runType.containsRefsCtx(io, alloc, src, binder, 0)) blk: {
            const at = try runType.toAnyType(io, dst);
            break :blk at.ref.cid;
        } else 0;
        try stores.copy(io, alloc, src, dst, list.ref.cid, sk);
    }

    fn syncArray(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, a: types.Array, value: []const u8, binder: ?values.AnyType) anyerror!void {
        var elem_ty = try ManType.initCtx(io, alloc, src, a.elem, binder);
        defer elem_ty.deinit();
        const elem_bits = try elem_ty.x.sizeOfCtx(io, alloc, src, binder, 0);
        if (elem_bits == 0) return;
        if (!(try elem_ty.x.containsRefsCtx(io, alloc, src, binder, 0))) return;
        for (0..a.len) |i| {
            const elem = try sliceBits(alloc, value, @as(usize, i) * elem_bits, elem_bits);
            defer alloc.free(elem);
            try syncPayload(io, alloc, src, dst, elem_ty.x, elem, binder);
        }
    }

    fn syncSum(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, elems: Type.Sum, value: []const u8, binder: ?values.AnyType) anyerror!void {
        var max_bits: usize = 0;
        for (elems) |e| {
            var e_ty = try ManType.initCtx(io, alloc, src, e, binder);
            defer e_ty.deinit();
            max_bits = @max(max_bits, try e_ty.x.sizeOfCtx(io, alloc, src, binder, 0));
        }
        const tag_bits = tagBits(elems.len);
        const tag: usize = if (tag_bits == 0) 0 else @intCast(readBits(value, max_bits, tag_bits));
        if (tag >= elems.len) return;
        var active_ty = try ManType.initCtx(io, alloc, src, elems[tag], binder);
        defer active_ty.deinit();
        const bits = try active_ty.x.sizeOfCtx(io, alloc, src, binder, 0);
        const elem = try sliceBits(alloc, value, 0, bits);
        defer alloc.free(elem);
        try syncPayload(io, alloc, src, dst, active_ty.x, elem, binder);
    }

    fn syncProduct(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, elems: Type.Product, value: []const u8, binder: ?values.AnyType) anyerror!void {
        var off: usize = 0;
        for (elems) |e| {
            var e_ty = try ManType.initCtx(io, alloc, src, e, binder);
            defer e_ty.deinit();
            const b = try e_ty.x.sizeOfCtx(io, alloc, src, binder, 0);
            const elem = try sliceBits(alloc, value, off, b);
            defer alloc.free(elem);
            try syncPayload(io, alloc, src, dst, e_ty.x, elem, binder);
            off += b;
        }
    }

    fn syncAnyValue(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, value: []const u8) anyerror!void {
        const tight = comptime (@bitSizeOf(values.AnyValue) + 7) / 8;
        var av: values.AnyValue = std.mem.zeroes(values.AnyValue);
        @memcpy(std.mem.asBytes(&av)[0..@min(tight, value.len)], value[0..@min(tight, value.len)]);
        try av.sync(io, alloc, src, dst);
    }

    fn syncAnyType(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, value: []const u8) anyerror!void {
        const tight = comptime (@bitSizeOf(values.AnyType) + 7) / 8;
        var at: values.AnyType = std.mem.zeroes(values.AnyType);
        @memcpy(std.mem.asBytes(&at)[0..@min(tight, value.len)], value[0..@min(tight, value.len)]);
        try at.sync(io, alloc, src, dst);
    }

    /// syncType2Payload copies the child descriptors referenced by a types.zig
    /// descriptor value of kind `t2` (see analyze.typeFromDescriptor for the
    /// inverse decode). The payload's AnyType/AnyValue children are read from
    /// `value` and synced, so a program carrying a type descriptor in its data
    /// can resolve the described type in the destination store.
    fn syncType2Payload(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, t2: types.Type2, value: []const u8, binder: ?values.AnyType) anyerror!void {
        _ = binder;
        const tight = comptime (@bitSizeOf(values.AnyType) + 7) / 8;
        if (value.len * 8 < t2.sizeOf()) return;
        switch (t2.code) {
            .BIT, .OPAQUE, .ANY, .TYPE2 => {},
            .ARRAY, .REF, .RUN, .LIST, .LAZY, .TREE => try anyTypeFromBits(value, 0).sync(io, alloc, src, dst),
            .PROC, .PORT => {
                try anyTypeFromBits(value, 0).sync(io, alloc, src, dst);
                try anyTypeFromBits(value, tight).sync(io, alloc, src, dst);
            },
            .DISTINCT => {
                try anyTypeFromBits(value, 0).sync(io, alloc, src, dst);
                const av_tight = comptime (@bitSizeOf(values.AnyValue) + 7) / 8;
                var mark: values.AnyValue = std.mem.zeroes(values.AnyValue);
                @memcpy(std.mem.asBytes(&mark)[0..av_tight], value[tight..][0..av_tight]);
                try mark.sync(io, alloc, src, dst);
            },
            .SUM, .PRODUCT => {
                var k: usize = 0;
                while (k < t2.data) : (k += 1) try anyTypeFromBits(value, k * tight).sync(io, alloc, src, dst);
            },
        }
    }

    /// anyTypeFromBits reads the AnyType encoded at byte offset `off` in a
    /// types.zig descriptor payload (little-endian, tight).
    fn anyTypeFromBits(value: []const u8, off: usize) values.AnyType {
        const tight = comptime (@bitSizeOf(values.AnyType) + 7) / 8;
        var at: values.AnyType = std.mem.zeroes(values.AnyType);
        @memcpy(std.mem.asBytes(&at)[0..tight], value[off..][0..tight]);
        return at;
    }

    /// syncPayload copies every blob referenced by a raw value payload of
    /// this type into `dst`. Used for erased payloads — array elements, sum
    /// actives, product fields — whose concrete type is only known at
    /// runtime. The per-kind logic lives in Value.syncRef, Value.syncList,
    /// Value.syncArray, Value.syncSum, Value.syncProduct, Value.syncAnyValue
    /// and Value.syncAnyType.
    fn syncPayload(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, ty: Type, value: []const u8, binder: ?values.AnyType) anyerror!void {
        switch (ty) {
            .ref => |r| {
                const cid: stores.CID = readBits(value, 0, 256);
                try Value.syncRef(io, alloc, src, dst, r, cid, binder);
            },
            .list => |l| {
                const cid: stores.CID = readBits(value, 0, 256);
                const len: u32 = @intCast(readBits(value, 256, 32));
                try Value.syncList(io, alloc, src, dst, l, .{ .ref = .{ .cid = cid }, .len = len }, binder);
            },
            .array => |a| try Value.syncArray(io, alloc, src, dst, a, value, binder),
            .sum => |elems| try Value.syncSum(io, alloc, src, dst, elems, value, binder),
            .product => |elems| try Value.syncProduct(io, alloc, src, dst, elems, value, binder),
            .any_value => try Value.syncAnyValue(io, alloc, src, dst, value),
            .any_type => try Value.syncAnyType(io, alloc, src, dst, value),
            // A types.zig descriptor value (its static type is `.type2`):
            // the payload is a struct of AnyType/AnyValue children (e.g. an
            // Array descriptor's elem, a Proc's in/out). Sync every child
            // descriptor so the described type resolves in the destination.
            .type2 => |t2| try Value.syncType2Payload(io, alloc, src, dst, t2, value, binder),
            // A Distinct's bits are exactly its base's bits; sync through the
            // base type so referenced blobs are copied.
            .distinct => |d| {
                var base_ty = try ManType.initCtx(io, alloc, src, d.base, binder);
                defer base_ty.deinit();
                try Value.syncPayload(io, alloc, src, dst, base_ty.x, value, binder);
            },
            .tree => |t| {
                const root = try Type.treeRoot(io, t);
                var node_ty = try ManType.initCtx(io, alloc, src, t.node, root);
                defer node_ty.deinit();
                try Value.syncPayload(io, alloc, src, dst, node_ty.x, value, root);
            },
            .lazy, .proc, .any_prog => {
                const tight = comptime (@bitSizeOf(values.AnyProg) + 7) / 8;
                var x: values.AnyProg = std.mem.zeroes(values.AnyProg);
                @memcpy(std.mem.asBytes(&x)[0..@min(tight, value.len)], value[0..@min(tight, value.len)]);
                try x.sync(io, alloc, src, dst);
            },
            .any_lazy => {
                const tight = comptime (@bitSizeOf(values.AnyLazy) + 7) / 8;
                var x: values.AnyLazy = std.mem.zeroes(values.AnyLazy);
                @memcpy(std.mem.asBytes(&x)[0..@min(tight, value.len)], value[0..@min(tight, value.len)]);
                try x.sync(io, alloc, src, dst);
            },
            else => {},
        }
    }

    /// post posts this Value to the store and returns a stores.CID,
    /// which will have the same bits as the Ref would.
    pub fn post(self: Value, io: std.Io, dst: stores.WO) !stores.CID {
        switch (self.payload) {
            .sum, .product, .array => |x| return try dst.post(io, x),
            .list => |x| {
                const ref = try values.post(values.List(values.Opaque), io, dst, x);
                return ref.cid;
            },
            .lazy, .proc, .any_prog => |x| {
                const ref = try values.post(values.AnyProg, io, dst, x);
                return ref.cid;
            },
            .bit => |x| {
                const ref = try values.post(values.Bit, io, dst, x);
                return ref.cid;
            },
            .any_type => |x| {
                const ref = try values.post(values.AnyType, io, dst, x);
                return ref.cid;
            },
            .any_value => |x| {
                const ref = try values.post(values.AnyValue, io, dst, x);
                return ref.cid;
            },
            .any_lazy => |x| {
                const ref = try values.post(values.AnyLazy, io, dst, x);
                return ref.cid;
            },
            .type_ => |x| return try x.post(io, dst),
            .tree => |inner| return try inner.post(io, dst),
            else => @panic("TODO: dyn.Value.post for this kind"),
        }
    }

    pub fn toAnyValue(self: Value, io: std.Io, dst: stores.WO) !values.AnyValue {
        const cid = try self.post(io, dst);
        const at = self.mtype.toAnyType(io, dst);
        return .{ .ref = .{ .cid = cid }, ._type = at };
    }
};

/// ManType is a managed Type
pub const ManType = struct {
    alloc: std.heap.ArenaAllocator,
    /// x is the loaded Type payload
    x: Type,

    pub fn init(io: std.Io, alloc: std.mem.Allocator, s: stores.RO, at: values.AnyType) !ManType {
        return initCtx(io, alloc, s, at, null);
    }

    /// initCtx loads a type descriptor under an optional enclosing Tree
    /// binder. A Self sentinel in a child descriptor resolves to binder.
    pub fn initCtx(io: std.Io, alloc: std.mem.Allocator, s: stores.RO, at: values.AnyType, binder: ?values.AnyType) !ManType {
        if (at.isSelf()) {
            const root = binder orelse return error.UnboundSelf;
            return initCtx(io, alloc, s, root, null);
        }
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();

        const x: Type = switch (at.type2.code) {
            .TYPE2 => .{ .type2 = try loadCID(types.Type2, io, s, at.ref.cid) },
            .BIT => .{ .bit = try loadCID(types.Bit, io, s, at.ref.cid) },
            .ARRAY => blk: {
                var a = try loadCID(types.Array, io, s, at.ref.cid);
                a.elem = try Type.resolveSelf(a.elem, binder);
                break :blk .{ .array = a };
            },
            .RUN => blk: {
                var r = try loadCID(types.Run, io, s, at.ref.cid);
                r.elem = try Type.resolveSelf(r.elem, binder);
                break :blk .{ .run = r };
            },
            .REF => blk: {
                var r = try loadCID(types.Ref, io, s, at.ref.cid);
                r.elem = try Type.resolveSelf(r.elem, binder);
                break :blk .{ .ref = r };
            },
            .SUM => blk: {
                const n = at.type2.data;
                const buf = try readAnyTypeSlice(io, arena.allocator(), s, at.ref.cid, n);
                for (buf) |*f| f.* = try Type.resolveSelf(f.*, binder);
                break :blk .{ .sum = buf };
            },
            .PRODUCT => blk: {
                const n = at.type2.data;
                const buf = try readAnyTypeSlice(io, arena.allocator(), s, at.ref.cid, n);
                for (buf) |*f| f.* = try Type.resolveSelf(f.*, binder);
                break :blk .{ .product = buf };
            },
            .LIST => blk: {
                var l = try loadCID(types.List, io, s, at.ref.cid);
                l.elem = try Type.resolveSelf(l.elem, binder);
                break :blk .{ .list = l };
            },
            .LAZY => blk: {
                var l = try loadCID(types.Lazy, io, s, at.ref.cid);
                l.out = try Type.resolveSelf(l.out, binder);
                break :blk .{ .lazy = l };
            },
            .PROC => blk: {
                var p = try loadCID(types.Proc, io, s, at.ref.cid);
                p.in = try Type.resolveSelf(p.in, binder);
                p.out = try Type.resolveSelf(p.out, binder);
                break :blk .{ .proc = p };
            },
            .TREE => blk: {
                const t = try loadCID(types.Tree, io, s, at.ref.cid);
                if (t.node.isSelf()) return error.InvalidRecursiveType;
                break :blk .{ .tree = .{ .node = t.node, .root = at } };
            },
            .PORT => blk: {
                var p = try loadCID(types.Port, io, s, at.ref.cid);
                p.motor = try Type.resolveSelf(p.motor, binder);
                p.sensor = try Type.resolveSelf(p.sensor, binder);
                break :blk .{ .port = p };
            },
            .DISTINCT => blk: {
                var d = try loadCID(types.Distinct, io, s, at.ref.cid);
                d.base = try Type.resolveSelf(d.base, binder);
                break :blk .{ .distinct = d };
            },
            // below here are the empty Any family types
            // TODO: should validate that the ref is zero.
            .ANY => switch (at.type2.data) {
                Type2.AnyValue.data => .{ .any_value = .{} },
                Type2.AnyType.data => .{ .any_type = .{} },
                Type2.AnyProg.data => .{ .any_prog = .{} },
                Type2.AnyLazy.data => .{ .any_lazy = .{} },
                else => return error.UnknownTypeCode,
            },
            .OPAQUE => .{ .opaque_ = .{} },
        };

        return .{
            .alloc = arena,
            .x = x,
        };
    }

    fn readAnyTypeSlice(io: std.Io, alloc: std.mem.Allocator, s: stores.RO, cid: stores.CID, n: u24) ![]align(1) values.AnyType {
        const tight = comptime (@bitSizeOf(values.AnyType) + 7) / 8;
        const raw = try alloc.alloc(u8, @as(usize, n) * tight);
        defer alloc.free(raw);
        const got = try s.get(io, cid, raw);
        if (got != raw.len) return error.ShortRead;

        const buf = try alloc.allocWithOptions(values.AnyType, n, std.mem.Alignment.@"1", null);
        for (0..n) |i| {
            var elem: values.AnyType = undefined;
            @memset(std.mem.asBytes(&elem), 0);
            @memcpy(std.mem.asBytes(&elem)[0..tight], raw[i * tight ..][0..tight]);
            buf[i] = elem;
        }
        return buf;
    }

    pub fn deinit(self: *ManType) void {
        self.alloc.deinit();
    }

    pub fn as(self: ManType, comptime T: type) T {
        switch (self.x) {
            .type2 => self.x.type2,
        }
    }

    pub fn sync(self: ManType, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.x.sync(io, alloc, src, dst);
    }

    pub fn check(self: ManType, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try self.x.check(io, alloc, src);
    }
};

/// ManValue is a managed Value
pub const ManValue = struct {
    arena: std.heap.ArenaAllocator,
    x: Value,

    pub fn init(io: std.Io, alloc: std.mem.Allocator, s: stores.RO, av: values.AnyValue) !ManValue {
        var self: ManValue = .{ .arena = std.heap.ArenaAllocator.init(alloc), .x = undefined };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        // ty's memory comes out of the ManValue arena, so it stays valid for
        // as long as self.x (whose mtype may hold ty's slices).
        const ty = try ManType.init(io, a, s, av._type);
        self.x = try self.makeValueCtx(io, s, ty.x, av.ref.cid, null);
        return self;
    }

    /// initLoad initializes from a Type and CID
    pub fn initLoad(io: std.Io, alloc: std.mem.Allocator, s: stores.RO, ty: Type, cid: stores.CID) !ManValue {
        var self: ManValue = .{ .arena = std.heap.ArenaAllocator.init(alloc), .x = undefined };
        errdefer self.arena.deinit();
        self.x = try self.makeValueCtx(io, s, ty, cid, null);
        return self;
    }

    fn makeValueCtx(self: *ManValue, io: std.Io, s: stores.RO, ty: Type, cid: stores.CID, binder: ?values.AnyType) anyerror!Value {
        const alloc = self.arena.allocator();
        return .{
            .mtype = ty,
            .payload = switch (ty) {
                .bit => blk: {
                    var b: [1]u8 = .{0};
                    _ = try s.get(io, cid, &b);
                    break :blk .{ .bit = (b[0] & 1) != 0 };
                },
                .array => .{ .array = try loadAlloc(io, s, alloc, cid) },
                // A Run has no stored length, so a standalone Run value cannot
                // be materialized from a store. Runs only appear as values
                // constructed in Zig (or behind a Ref handled explicitly).
                .run => return error.CannotMaterializeRun,
                .ref => blk: {
                    const r = try loadCID(values.Ref(values.Opaque), io, s, cid);
                    break :blk .{ .ref = r.cid };
                },
                .sum => .{ .sum = try loadAlloc(io, s, alloc, cid) },
                .product => .{ .product = try loadAlloc(io, s, alloc, cid) },
                .list => .{ .list = try loadCID(values.List(values.Opaque), io, s, cid) },
                .lazy => .{ .lazy = try loadCID(values.AnyProg, io, s, cid) },
                .proc => .{ .proc = try loadCID(values.AnyProg, io, s, cid) },
                .port => blk: {
                    // A port is a self-contained token; load (and discard) it so
                    // the value is materializable for sync/print.
                    var buf: [32]u8 = undefined;
                    _ = try s.get(io, cid, &buf);
                    break :blk .{ .port = buf };
                },
                .distinct => blk: {
                    const base_ty = try ManType.initCtx(io, alloc, s, ty.distinct.base, binder);
                    const inner = try alloc.create(Value);
                    inner.* = try self.makeValueCtx(io, s, base_ty.x, cid, binder);
                    break :blk .{ .distinct = inner };
                },
                .tree => blk: {
                    const root = try Type.treeRoot(io, ty.tree);
                    const node_ty = try ManType.initCtx(io, alloc, s, ty.tree.node, root);
                    const inner = try alloc.create(Value);
                    inner.* = try self.makeValueCtx(io, s, node_ty.x, cid, root);
                    break :blk .{ .tree = inner };
                },
                .any_prog => .{ .any_prog = try loadCID(values.AnyProg, io, s, cid) },
                .any_type => .{ .any_type = try loadCID(values.AnyType, io, s, cid) },
                .any_value => .{ .any_value = try loadCID(values.AnyValue, io, s, cid) },
                .any_lazy => .{ .any_lazy = try loadCID(values.AnyLazy, io, s, cid) },
                .type2 => .{ .type2 = try loadCID(types.Type2, io, s, cid) },
                .opaque_ => .{ .opaque_ = {} },
            },
        };
    }

    pub fn sync(self: ManValue, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.x.sync(io, alloc, src, dst);
    }

    pub fn check(self: ManValue, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try self.x.check(io, alloc, src);
    }

    pub fn deinit(self: *ManValue) void {
        self.arena.deinit();
    }
};

// load loads a CID directly.
fn loadCID(comptime T: type, io: std.Io, s: stores.RO, cid: stores.CID) !T {
    var x: T = undefined;
    const bytes = values.asBytes(T, &x);
    const n = try s.get(io, cid, bytes);
    if (n < bytes.len) return error.ShortRead;
    return x;
}

/// loadAlloc loads bytes with an allocator
fn loadAlloc(io: std.Io, s: stores.RO, alloc: std.mem.Allocator, cid: stores.CID) ![]u8 {
    // Heap-allocated so recursive value syncs do not stack-overflow on
    // MAX_BLOB_SIZE frames.
    const stack = try alloc.alloc(u8, stores.MAX_BLOB_SIZE);
    defer alloc.free(stack);
    const n = try s.get(io, cid, stack);
    const buf = try alloc.alloc(u8, n);
    @memcpy(buf, stack[0..n]);
    return buf;
}

/// checkBlob verifies a blob addressed by `cid` as a value of the dynamic
/// type `ty`: it reads the blob, re-posts it to a null store under `ty`'s
/// store key, and compares the resulting CID. It then checks the decoded
/// payload. Opaque blobs can only be required present; Run has no length.
pub fn checkBlob(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, ty: Type, cid: stores.CID) anyerror!void {
    return checkBlobCtx(io, alloc, src, ty, cid, null);
}

fn checkBlobCtx(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, ty: Type, cid: stores.CID, binder: ?values.AnyType) anyerror!void {
    switch (ty) {
        .opaque_ => {
            const cids = [_]stores.CID{cid};
            if (!try src.existsAll(io, &cids)) return error.RefMissing;
            return;
        },
        .run => return,
        else => {},
    }
    const bits = try ty.sizeOfCtx(io, alloc, src, binder, 0);
    const nbytes: usize = (@as(usize, bits) + 7) / 8;
    const buf = try alloc.alloc(u8, nbytes);
    defer alloc.free(buf);
    if (nbytes != 0) {
        if (try src.get(io, cid, buf) != @as(u32, @intCast(nbytes))) return error.ShortRead;
    }
    const sk: stores.CID = if (try ty.containsRefsCtx(io, alloc, src, binder, 0))
        (try ty.toAnyType(io, stores.Null.wo())).ref.cid
    else
        0;
    if (try stores.Null.wo().post(io, sk, buf) != cid) return error.CheckCIDMismatch;
    try Value.checkPayload(io, alloc, src, ty, buf, binder);
}

/// checkBytes checks a raw, canonical value payload of the dynamic type `ty`
/// (the value-side check, without an outer blob to re-post).
pub fn checkBytes(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, ty: Type, value: []const u8) anyerror!void {
    return Value.checkPayload(io, alloc, src, ty, value, null);
}

/// syncBytes copies the blobs referenced by a raw value payload of the
/// dynamic type `ty` into `dst`.
pub fn syncBytes(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, ty: Type, value: []const u8) anyerror!void {
    return Value.syncPayload(io, alloc, src, dst, ty, value, null);
}

/// checkListItems checks each element of an in-memory run of `count` elements
/// packed in `items`, without re-reading or re-posting an outer run blob. The
/// VM uses it for a List value held in a pool (which may not be flushed).
pub fn checkListItems(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, lt: types.List, items: []const u8, count: usize, elem_bits: usize) anyerror!void {
    var elem_ty = try ManType.init(io, alloc, src, lt.elem);
    defer elem_ty.deinit();
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (elem_bits == 0) continue;
        const elem = try sliceBits(alloc, items, i * elem_bits, elem_bits);
        defer alloc.free(elem);
        try Value.checkPayload(io, alloc, src, elem_ty.x, elem, null);
    }
}

// tagBits returns the number of tag bits needed to distinguish `n` sum cases.
fn tagBits(n: usize) usize {
    if (n <= 1) return 0;
    var bits: usize = 1;
    while ((@as(usize, 1) << @intCast(bits)) < n) bits += 1;
    return bits;
}

// readBits extracts `bit_count` bits starting at `bit_offset` from `value`
// as a little-endian unsigned integer.
fn readBits(value: []const u8, bit_offset: usize, bit_count: usize) u256 {
    var out: u256 = 0;
    for (0..bit_count) |i| {
        const si = bit_offset + i;
        const bit: u256 = (value[si / 8] >> @intCast(si % 8)) & 1;
        out |= bit << @intCast(i);
    }
    return out;
}

// sliceBits copies `bit_count` bits starting at `bit_offset` from `value`
// into a freshly allocated byte buffer (little-endian, zero-padded).
fn sliceBits(alloc: std.mem.Allocator, value: []const u8, bit_offset: usize, bit_count: usize) ![]u8 {
    const out = try alloc.alloc(u8, (bit_count + 7) / 8);
    @memset(out, 0);
    for (0..bit_count) |i| {
        const si = bit_offset + i;
        const bit: u8 = (value[si / 8] >> @intCast(si % 8)) & 1;
        out[i / 8] |= bit << @intCast(i % 8);
    }
    return out;
}
