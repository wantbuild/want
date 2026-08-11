const stores = @import("stores");
const I = @import("isa.zig").I;

pub const CID = stores.CID;

pub const TypeCode = enum(u8) {
    Opaque = 0,
    Bit = 1,
    Array = 2,
    Prog = 3,
    Ref = 4,
    Sum = 5,
    Product = 6,
    List = 7,
    Lazy = 8,
    Proc = 9,
    Fractal = 10,
    Port = 11,
    Distinct = 12,
    AnyProg = 13,
    AnyType = 14,
    AnyValue = 15,

    Type2 = 255,
};

pub const AnyProg = packed struct {
    ref: Ref,
    // len is the number of nodes
    len: u32,
};

// Type2 is the type of a type in Mycelium.
pub const Type2 = packed struct(u32) {
    code: TypeCode,
    data: u24 = 0,

    pub fn Opaque() Type2 {
        return .{ .code = TypeCode.Opaque };
    }

    pub fn _Type2() Type2 {
        return .{ .code = TypeCode.Type2 };
    }

    pub fn Bit() Type2 {
        return .{ .code = TypeCode.Bit };
    }

    pub fn Array() Type2 {
        return .{ .code = TypeCode.Array };
    }

    pub fn List() Type2 {
        return .{ .code = TypeCode.List, .data = 0 };
    }

    pub fn Ref() Type2 {
        return .{ .code = TypeCode.Ref, .data = 0 };
    }

    pub fn Sum(len: u24) Type2 {
        return .{ .code = TypeCode.Sum, .data = len };
    }

    pub fn Product(len: u24) Type2 {
        return .{ .code = TypeCode.Product, .data = len };
    }

    pub fn Prog() Type2 {
        return .{ .code = TypeCode.Prog, .data = 0 };
    }

    pub fn Lazy() Type2 {
        return .{ .code = TypeCode.Lazy, .data = 0 };
    }

    pub fn Proc() Type2 {
        return .{ .code = TypeCode.Proc, .data = 0 };
    }

    pub fn Fractal(max_depth: u24) Type2 {
        return .{ .code = TypeCode.Fractal, .data = max_depth };
    }

    pub fn DistinctType() Type2 {
        return .{ .code = TypeCode.Distinct, .data = 0 };
    }

    pub fn Port(can_sample: bool, can_tell: bool, can_ask: bool) Type2 {
        const data: u24 = @intFromBool(can_sample) |
            (@as(u24, @intFromBool(can_tell)) << 1) |
            (@as(u24, @intFromBool(can_ask)) << 2);
        return .{ .code = TypeCode.Port, .data = data };
    }

    pub fn AnyProg() Type2 {
        return .{ .code = TypeCode.AnyProg, .data = 0 };
    }

    pub fn AnyType() Type2 {
        return .{ .code = TypeCode.AnyType, .data = 0 };
    }

    pub fn AnyValue() Type2 {
        return .{ .code = TypeCode.AnyValue, .data = 0 };
    }
};

// Type is the return type of typeOf
// it is also used as the input to functions that require a mycelium type.
pub const Type = union(enum) {
    Opaque,
    Bit: BitType,
    Array: ArrayType,
    Prog: ProgType,
    List: ListType,
    Ref: RefType,
    Sum: SumType,
    Product: ProductType,
    Lazy: LazyType,
    Proc: ProcType,
    Port: PortType,
    Distinct: DistinctType,
    Fractal: FractalType,
    AnyProg: AnyProg,
    AnyType: AnyTypeType,
    AnyValue: AnyValueType,
    Type2: Type2,
};

// Bit is either 0 or 1.
pub const Bit = u1;

/// BitType is the type of a Bit;
pub const BitType = packed struct {};

pub const ArrayType = packed struct {
    elem: AnyType,
    n: u32,
};

pub const ProgType = packed struct {
    len: u32,
};

// Ref is a reference to a Value in the store
pub const Ref = packed struct {
    cid: CID,
};

// RefType is the type of a Ref
pub const RefType = packed struct {
    elem: AnyType,
};

pub const List = packed struct {
    // ref points to an Array in the store.
    ref: Ref,
    len: u32,
};

pub const ListType = packed struct {
    elem: AnyType,
};

// SumType is the type of a sum value
pub const SumType = []const AnyType;

// ProductType is the type of a product value
pub const ProductType = []const AnyType;
pub const Lazy = packed struct {
    prog: AnyProg,
};

pub const LazyType = packed struct {
    out: AnyType,
};

// Proc is a procedure that can be called on input to produce output.
pub const Proc = packed struct {
    prog: AnyProg,
};

pub const ProcType = packed struct {
    in: AnyType,
    out: AnyType,
};

pub const FractalType = packed struct {
    in: AnyType,
    out: AnyType,
};

// Port is used for IO.
pub const Port = packed struct {
    token: u256,
};

pub const PortType = packed struct {
    req: AnyType,
    resp: AnyType,
};

pub const DistinctType = packed struct {
    base: AnyType, // base is the underlying type that dictates behavior
    mark: AnyValue, // mark is a arbitrary distinction.
};

// AnyType is a Value capable of storing any type.
pub const AnyType = packed struct {
    // Ref points to an intance of the type.
    ref: Ref,
    type2: Type2,
};

// AnyTypeType is the type of AnyType
pub const AnyTypeType = packed struct {};

// AnyValue returns the type of AnyValue.
pub const AnyValue = packed struct {
    ref: Ref,
    _type: AnyType,
};

// AnyValueType is the type of AnyValue
pub const AnyValueType = packed struct {};
