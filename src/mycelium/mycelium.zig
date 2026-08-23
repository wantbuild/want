//! mycelium defines the value types of the Mycelium data model and the
//! low-level store operations for reading and writing them.
//!
//! The comptime machinery for mapping between Zig types/values and
//! Mycelium types/values lives in zigcelium.zig and is re-exported
//! here via `pub usingnamespace`.

pub const SIZE_BITS = 32;

pub const TYPE2_BITS = 32;
pub const BIT_BITS = 1;
pub const REF_BITS = 256;
pub const LIST_BITS = REF_BITS + SIZE_BITS;
pub const LAZY_BITS = ANY_PROG_BITS;
pub const PROC_BITS = ANY_PROG_BITS;
pub const PORT_BITS = 256;
pub const ANY_PROG_BITS = REF_BITS + SIZE_BITS;
pub const ANY_TYPE_BITS = REF_BITS + SIZE_BITS;
pub const ANY_VALUE_BITS = REF_BITS + ANY_TYPE_BITS;

pub const BIT_TYPE_BITS = 0;
pub const ARRAY_TYPE_BITS = ANY_TYPE_BITS + SIZE_BITS;
pub const REF_TYPE_BITS = ANY_TYPE_BITS;
pub fn sumTypeBits(n: u24) u32 {
    return @as(u32, n) * ANY_TYPE_BITS;
}
pub fn productTypeBits(n: u24) u32 {
    return @as(u32, n) * ANY_TYPE_BITS;
}
pub const LIST_TYPE_BITS = ANY_TYPE_BITS;
pub const LAZY_TYPE_BITS = ANY_TYPE_BITS;
pub const PROC_TYPE_BITS = 2 * ANY_TYPE_BITS;
pub const PORT_TYPE_BITS = 4 * ANY_TYPE_BITS;
pub const FRACTAL_TYPE_BITS = ANY_TYPE_BITS;
pub const ANY_TYPE_TYPE_BITS = 0;
pub const ANY_VALUE_TYPE_BITS = 0;
pub const ANY_PROG_TYPE_BITS = 0;

const std = @import("std");
const stores = @import("stores");
const types = @import("types.zig");
const values = @import("values.zig");
const isa = @import("isa.zig");

pub const CID = stores.CID;
pub const RO = stores.RO;
pub const RW = stores.RW;
pub const WO = stores.WO;

pub const Type2 = types.Type2;
pub const TypeCode = types.TypeCode;

pub const BitType = types.Bit;
pub const ArrayType = types.Array;
pub const RefType = types.Ref;
pub const ProgType = types.Prog;
pub const SumType = types.Sum;
pub const ProductType = types.Product;
pub const ListType = types.List;
pub const LazyType = types.Lazy;
pub const ProcType = types.Proc;
pub const PortType = types.Port;

pub const Bit = values.Bit;
pub const Array = values.Array;
pub const Ref = values.Ref;
pub const Sum = values.Sum;
pub const Productd = values.Product;
pub const List = values.List;
pub const Lazy = values.Lazy;
pub const Proc = values.Proc;
pub const Port = values.Port;
pub const Product = values.Product;
pub const AnyProg = values.AnyProg;
pub const AnyType = values.AnyType;
pub const AnyValue = values.AnyValue;
pub const Self = values.Self;
pub const post = values.post;
pub const load = values.load;
pub const isValue = values.isValue;
pub const sync = values.sync_value;

pub const String = values.String;
pub const Byte = values.Byte;
pub const Unit = values.Unit;
pub const ProgBuilder = isa.ProgBuilder;
pub const Builder = isa.Builder;
pub const I = isa.I;

pub const dyn = @import("dyn.zig");
pub const print = @import("print.zig");

pub fn makeAnyProg(io: std.Io, wo: stores.WO, data: AnyValue, nodes: []const isa.I) !AnyProg {
    const av_size = @sizeOf(AnyValue);
    const total = av_size + nodes.len * @sizeOf(u32);
    var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
    @memcpy(buf[0..av_size], std.mem.asBytes(&data)[0..av_size]);
    for (nodes, 0..) |ins, k| {
        const c: u32 = isa.ProgBuilder.encode(ins);
        @memcpy(buf[av_size + k * @sizeOf(u32) ..][0..@sizeOf(u32)], std.mem.asBytes(&c));
    }

    const ref_cid = try wo.post(io, buf[0..total]);

    return AnyProg{
        .ref = .{ .cid = ref_cid },
        .len = @intCast(nodes.len),
        .has_data = true,
    };
}

pub fn readString(io: std.Io, ro: stores.RO, list: String, buf: []u8) !u32 {
    if (list.len > buf.len) return error.BufferTooSmall;
    if (list.len == 0) return 0;
    const n = try ro.get(io, list.ref.cid, buf[0..list.len]);
    if (n != list.len) return error.InvalidStringLength;
    return n;
}

// Re-export all Zig-interfacing comptime APIs (marshal, unmarshal,
// typeOfMarshal, makeAnyValue, unwrapAnyValue, is_type, sync, etc.)
// from zigcelium.zig. `usingnamespace` is unavailable in this Zig
// fork, so each public declaration is re-exported explicitly.
// const zig = @import("zigcelium.zig");
// pub const makeAnyValue = zig.makeAnyValue;
// pub const unwrapAnyValue = zig.unwrapAnyValue;
// pub const can_marshal = zig.can_marshal;
// pub const is_value = values.is_value;
// pub const typeOfMarshal = zig.typeOfMarshal;
// pub const marshal = zig.marshal;
// pub const unmarshal = zig.unmarshal;
// pub const assertType = zig.assertType;
// pub const sync = zig.sync;

test {
    std.testing.refAllDecls(@This());
    _ = @import("mycelium_test.zig");
    // _ = @import("zigcelium_test.zig");
    // Force semantic analysis of dyn.Type / dyn.Value method bodies
    // (functions are otherwise analyzed lazily only when called).
    const dyn_mod = @import("dyn.zig");
    std.testing.refAllDecls(dyn_mod.HeapType);
    std.testing.refAllDecls(dyn_mod.HeapValue);
}
