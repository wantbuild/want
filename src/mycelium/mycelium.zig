//! mycelium defines the value types of the Mycelium data model and the
//! low-level store operations for reading and writing them.
//!
//! The comptime machinery for mapping between Zig types/values and
//! Mycelium types/values lives in zigcelium.zig and is re-exported
//! here via `pub usingnamespace`.

pub const SIZE_BITS = 32;
pub const TYPE2_BITS = 32;
pub const REF_BITS = 256;
pub const PORT_BITS = 256;
pub const MAX_BITS = 1 << 24;

pub const BIT_BITS = 1;
pub const LIST_BITS = REF_BITS + SIZE_BITS;
pub const LAZY_BITS = ANY_PROG_BITS;
pub const PROC_BITS = ANY_PROG_BITS;
pub const ANY_PROG_BITS = REF_BITS + SIZE_BITS;
pub const ANY_TYPE_BITS = REF_BITS + SIZE_BITS;
pub const ANY_VALUE_BITS = REF_BITS + ANY_TYPE_BITS;
pub const ANY_LAZY_BITS = ANY_PROG_BITS + ANY_TYPE_BITS;

pub const ANY_VALUE_BYTES = ANY_VALUE_BITS / 8;

pub const BIT_TYPE_BITS = 0;
pub const RUN_TYPE_BITS = ANY_TYPE_BITS;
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
pub const PORT_TYPE_BITS = 2 * ANY_TYPE_BITS;
pub const TREE_TYPE_BITS = ANY_TYPE_BITS;
pub const DISTINCT_TYPE_BITS = ANY_VALUE_BITS + ANY_TYPE_BITS;
pub const ANY_VALUE_TYPE_BITS = 0;
pub const ANY_TYPE_TYPE_BITS = 0;
pub const ANY_LAZY_TYPE_BITS = 0;
pub const ANY_PROG_TYPE_BITS = 0;

const stores = @import("stores");
pub const CID = stores.CID;
pub const RO = stores.RO;
pub const RW = stores.RW;
pub const WO = stores.WO;

const type2 = @import("type2.zig");
pub const Type2 = type2.Type2;
pub const TypeCode = type2.TypeCode;

const types = @import("types.zig");
pub const BitType = types.Bit;
pub const ArrayType = types.Array;
pub const RefType = types.Ref;
pub const RunType = types.Run;
pub const SumType = types.Sum;
pub const ProductType = types.Product;
pub const ListType = types.List;
pub const LazyType = types.Lazy;
pub const ProcType = types.Proc;
pub const PortType = types.Port;
pub const DistinctType = types.Distinct;
pub const TreeType = types.Tree;

const values = @import("values.zig");
pub const Bit = values.Bit;
pub const Array = values.Array;
pub const Run = values.Run;
pub const Ref = values.Ref;
pub const Sum = values.Sum;
pub const List = values.List;
pub const Lazy = values.Lazy;
pub const Proc = values.Proc;
pub const Port = values.Port;
pub const Product = values.Product;
pub const Distinct = values.Distinct;
pub const AnyLazy = values.AnyLazy;
pub const AnyProg = values.AnyProg;
pub const AnyType = values.AnyType;
pub const AnyValue = values.AnyValue;

pub const Self = values.Self;
pub const SelfRef = values.SelfRef;
pub const Tree = values.Tree;
pub const post = values.post;
pub const load = values.load;
pub const storeKey = values.storeKey;
pub const isValue = values.isValue;
pub const sync = values.sync_value;
pub const check = values.check_value;
pub const fingerprint = values.fingerprint;
/// asBytes is std.mem.asBytes, but correct for packed structs: it sizes to
/// the packed bit size (dropping trailing @sizeOf padding) and masks the high
/// bit-padding of the last byte. It is the canonical byte image a value is
/// posted under.
pub const asBytes = values.asBytes;

pub const String = values.String;
pub const Byte = values.Byte;
pub const Unit = values.Unit;
pub const Opaque = values.Opaque;

const isa = @import("isa.zig");
pub const I = isa.I;
pub const I0 = isa.I0;
pub const I1 = isa.I1;
pub const I2 = isa.I2;
pub const I3 = isa.I3;
pub const bitArrayLen = isa.bitArrayLen;
pub const bitArrayData = isa.bitArrayData;

pub const Builder = @import("Builder.zig");

/// Size is the bit width of a typed value, measured in bits (not bytes).
/// It is a 32-bit unsigned integer: no mycelium value or composite is wider.
pub const Size = u32;

const dyn = @import("dyn.zig");
pub const DynValue = dyn.Value;
pub const DynType = dyn.Type;
pub const ManagedType = dyn.ManType;
pub const ManagedValue = dyn.ManValue;
pub const checkBytes = dyn.checkBytes;
pub const checkListItems = dyn.checkListItems;

const ana = @import("analyze.zig");
pub const Analyzer = ana.Lyzer;
pub const ProgInfo = ana.ProgInfo;
pub const ProgKey = ana.ProgKey;
pub const NodeInfo = ana.NodeInfo;
pub const Cond = ana.Cond;
pub const ProgCtx = ana.ProgCtx;
pub const analyze = ana.analyze;
/// staticType resolves a statically-known type-operand node (CAST/UNWRAP's
/// target, PROC's In/Out, ...) to the mycelium type it describes. The
/// bytecode translator needs it to recover a UNWRAP's target Type2 code from
/// the descriptor node's interpreted type.
pub const staticType = ana.staticType;
/// checkProg runs the static analyzer's post-analysis validation over a
/// program. The value-level check is exported as `check`.
pub const checkProg = ana.check;
// TODO: remove below here
pub const checkReport = ana.checkReport;
pub const CheckFail = ana.CheckFail;
pub const isConcrete = ana.isConcrete;
pub const assertNoOpaque = ana.assertNoOpaque;
pub const assertNoRun = ana.assertNoRun;
pub const knownSize = ana.knownSize;
pub const staticTypeOfDescriptor = ana.staticTypeOfDescriptor;
pub const constIndex = ana.constIndex;
// TODO: until here.

pub const print = @import("print.zig");

const std = @import("std");

pub const Ctx = @import("ctx.zig").Ctx;

pub fn readString(io: std.Io, ro: stores.RO, list: String, buf: []u8) !u32 {
    if (list.len > buf.len) return error.BufferTooSmall;
    if (list.len == 0) return 0;
    const n = try ro.get(io, list.ref.cid, buf[0..list.len]);
    if (n != list.len) return error.InvalidStringLength;
    return n;
}

// Once returns a value that is computed only once. The make function only
// receives a Null store (whose posts are pure content hashes) and an
// undefined io handle, which store posts never dereference, so make must not
// itself touch io.
pub fn Once(comptime T: type, comptime make: fn (io: std.Io, s: stores.WO) anyerror!T) type {
    return struct {
        value: ?T = null,
        mu: std.atomic.Mutex = .unlocked,

        pub fn get(self: *@This()) !T {
            // std.atomic.Mutex is tryLock-only; a computation this cheap
            // makes a bounded spin acceptable.
            while (!self.mu.tryLock()) {}
            defer self.mu.unlock();

            if (self.value) |v| return v;
            const io: std.Io = undefined;
            const s = stores.Null.wo();
            const value = try make(io, s);
            self.value = value;
            return value;
        }
    };
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("mycelium_test.zig");
    _ = @import("print_test.zig");
    _ = @import("ctx.zig");
    // _ = @import("zigcelium_test.zig");
    // Force semantic analysis of dyn.Type / dyn.Value method bodies
    // (functions are otherwise analyzed lazily only when called).
    const dyn_mod = @import("dyn.zig");
    std.testing.refAllDecls(dyn_mod.ManType);
    std.testing.refAllDecls(dyn_mod.ManValue);
}
