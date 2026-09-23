pub const TypeCode = enum(u8) {
    TYPE2 = 0,
    BIT = 1,
    ARRAY = 2,
    RUN = 3,
    REF = 4,
    SUM = 5,
    PRODUCT = 6,
    LIST = 7,
    LAZY = 8,
    PROC = 9,
    TREE = 10,
    PORT = 11,
    DISTINCT = 12,
    ANY_PROG = 13,
    ANY_TYPE = 14,
    ANY_VALUE = 15,

    OPAQUE = 255,
};

const dyn = @import("dyn.zig");
const myc = @import("mycelium.zig");

// Type2 is the type of a type in Mycelium.
pub const Type2 = packed struct(u32) {
    code: TypeCode,
    data: u24 = 0,

    pub const mtype: dyn.Type = .{ .type2 = _Type2 };

    pub const Opaque: Type2 = .{ .code = TypeCode.OPAQUE };

    pub const _Type2: Type2 = .{ .code = TypeCode.TYPE2 };

    pub const Bit: Type2 = .{ .code = TypeCode.BIT };

    pub const Array: Type2 = .{ .code = TypeCode.ARRAY };

    pub const Run: Type2 = .{ .code = TypeCode.RUN };

    pub const List: Type2 = .{ .code = TypeCode.LIST };

    pub const Ref: Type2 = .{ .code = TypeCode.REF };

    pub fn Sum(len: u24) Type2 {
        return .{ .code = TypeCode.SUM, .data = len };
    }

    pub fn Product(len: u24) Type2 {
        return .{ .code = TypeCode.PRODUCT, .data = len };
    }

    pub const Lazy: Type2 = .{ .code = TypeCode.LAZY };

    pub const Proc: Type2 = .{ .code = TypeCode.PROC };

    pub const Tree: Type2 = .{ .code = TypeCode.TREE };

    pub const Distinct: Type2 = .{ .code = TypeCode.DISTINCT };

    pub const Port: Type2 = .{ .code = TypeCode.PORT };

    pub const AnyProg: Type2 = .{ .code = TypeCode.ANY_PROG };

    pub const AnyType: Type2 = .{ .code = TypeCode.ANY_TYPE };

    pub const AnyValue: Type2 = .{ .code = TypeCode.ANY_VALUE };

    pub fn sizeOf(self: Type2) myc.Size {
        return switch (self.code) {
            TypeCode.TYPE2 => myc.TYPE2_BITS,
            TypeCode.BIT => myc.BIT_TYPE_BITS,
            TypeCode.REF => myc.REF_TYPE_BITS,
            TypeCode.ARRAY => myc.ARRAY_TYPE_BITS,
            TypeCode.RUN => myc.RUN_TYPE_BITS,
            TypeCode.LIST => myc.LIST_TYPE_BITS,
            TypeCode.SUM => myc.ANY_TYPE_BITS * self.data,
            TypeCode.PRODUCT => myc.ANY_TYPE_BITS * self.data,
            TypeCode.LAZY => myc.LAZY_TYPE_BITS,
            TypeCode.PROC => myc.PROC_TYPE_BITS,
            TypeCode.PORT => myc.PORT_TYPE_BITS,
            TypeCode.DISTINCT => myc.DISTINCT_TYPE_BITS,
            TypeCode.TREE => myc.TREE_TYPE_BITS,
            TypeCode.ANY_PROG => myc.ANY_PROG_TYPE_BITS,
            TypeCode.ANY_TYPE => myc.ANY_TYPE_TYPE_BITS,
            TypeCode.ANY_VALUE => myc.ANY_VALUE_TYPE_BITS,
            TypeCode.OPAQUE => 0,
        };
    }
};
