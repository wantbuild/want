const std = @import("std");
const stores = @import("stores");
const I = @import("isa.zig").I;
const values = @import("values.zig");
const dyn = @import("dyn.zig");
const type2 = @import("type2.zig");

pub const Type2 = type2.Type2;
pub const TypeCode = type2.TypeCode;

pub const BIT_TYPE_BITS = 0;
pub const ARRAY_TYPE_BITES = values.ANY_VALUE_BITS + values.SIZE_BITS;

/// Bit is the type of a Bit;
pub const Bit = packed struct {
    pub const mtype: dyn.Type = .{ .type2 = Type2.Bit };
    pub fn sync(_: @This(), _: std.Io, _: stores.RO, _: stores.WO) void {}
    pub fn check(_: @This(), _: std.Io, _: std.mem.Allocator, _: stores.RO) anyerror!void {}
    pub fn isValue() isValuePrivate {}
};

pub const Array = packed struct {
    elem: values.AnyType,
    len: u32,

    pub const mtype: dyn.Type = .{ .type2 = Type2.Array };

    pub fn init(elem: dyn.Type, len: u32) Array {
        var s = stores.Null;
        const elemAT = values.AnyType.init(undefined, s.wo(), elem);
        return .{ .elem = elemAT, .len = len };
    }

    pub fn sync(self: Array, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.elem.sync(io, alloc, src, dst);
    }

    pub fn check(self: Array, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try values.check_value(values.AnyType, io, alloc, src, self.elem);
    }

    pub fn isValue() isValuePrivate {}
};

/// Run is the type of a Run
pub const Run = packed struct {
    elem: values.AnyType,

    pub const mtype: dyn.Type = .{ .type2 = Type2.Run };

    pub fn sync(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.elem.sync(io, alloc, src, dst);
    }

    pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try values.check_value(values.AnyType, io, alloc, src, self.elem);
    }

    pub fn isValue() isValuePrivate {}
};

/// Ref is the type of a Ref
pub const Ref = packed struct {
    elem: values.AnyType,

    pub const mtype: dyn.Type = .{ .type2 = Type2.Ref };

    pub fn sync(self: Ref, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.elem.sync(io, alloc, src, dst);
    }

    pub fn check(self: Ref, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try values.check_value(values.AnyType, io, alloc, src, self.elem);
    }

    pub fn isValue() isValuePrivate {}
};

pub const List = packed struct {
    elem: values.AnyType,

    pub const mtype: dyn.Type = .{ .type2 = Type2.List };

    pub fn sync(self: List, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.elem.sync(io, alloc, src, dst);
    }

    pub fn check(self: List, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try values.check_value(values.AnyType, io, alloc, src, self.elem);
    }

    pub fn isValue() isValuePrivate {}
};

/// Sum is the type of a sum value
pub fn Sum(comptime n: u32) type {
    return packed struct {
        fields: values.Array(values.AnyType, n),
        pub const mtype: dyn.Type = .{ .type2 = Type2.Sum(@intCast(n)) };

        pub fn init(fields: [n]values.AnyType) @This() {
            return .{ .fields = values.Array(values.AnyType, n).init(fields) };
        }

        pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
            try self.fields.check(io, alloc, src);
        }

        pub fn isValue() isValuePrivate {}
    };
}

/// Product is the type of a product value
pub fn Product(comptime n: u32) type {
    return packed struct {
        fields: values.Array(values.AnyType, n),
        pub const mtype: dyn.Type = .{ .type2 = Type2.Product(@intCast(n)) };

        pub fn init(fields: [n]values.AnyType) @This() {
            return .{ .fields = values.Array(values.AnyType, n).init(fields) };
        }

        pub fn check(self: @This(), io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
            try self.fields.check(io, alloc, src);
        }

        pub fn isValue() isValuePrivate {}
    };
}

pub const Lazy = packed struct {
    out: values.AnyType,

    pub const mtype: dyn.Type = .{ .type2 = Type2.Lazy };

    pub fn sizeOf() u32 {
        return @bitSizeOf(values.AnyProg);
    }

    pub fn sync(self: Lazy, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.out.sync(io, alloc, src, dst);
    }

    pub fn check(self: Lazy, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try values.check_value(values.AnyType, io, alloc, src, self.out);
    }

    pub fn isValue() isValuePrivate {}
};

pub const Proc = packed struct {
    in: values.AnyType,
    out: values.AnyType,

    pub const mtype: dyn.Type = .{ .type2 = Type2{ .code = TypeCode.PROC } };

    pub fn sizeOf() u32 {
        return @bitSizeOf(values.AnyProg);
    }

    pub fn sync(self: Proc, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.in.sync(io, alloc, src, dst);
        try self.out.sync(io, alloc, src, dst);
    }

    pub fn check(self: Proc, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try values.check_value(values.AnyType, io, alloc, src, self.in);
        try values.check_value(values.AnyType, io, alloc, src, self.out);
    }

    pub fn isValue() isValuePrivate {}
};

pub const Tree = packed struct {
    node: values.AnyType,

    pub const mtype: dyn.Type = .{ .type2 = Type2.Tree };

    pub fn sync(self: Tree, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.node.sync(io, alloc, src, dst);
    }

    pub fn check(self: Tree, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try values.check_value(values.AnyType, io, alloc, src, self.node);
    }

    pub fn isValue() isValuePrivate {}
};

pub const Port = packed struct {
    motor: values.AnyType = undefined,
    sensor: values.AnyType = undefined,

    pub const mtype: dyn.Type = .{ .type2 = Type2.Port };

    pub fn sync(self: Port, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.motor.sync(io, alloc, src, dst);
        try self.sensor.sync(io, alloc, src, dst);
    }

    pub fn check(self: Port, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try values.check_value(values.AnyType, io, alloc, src, self.motor);
        try values.check_value(values.AnyType, io, alloc, src, self.sensor);
    }

    pub fn isValue() isValuePrivate {}
};

pub const Distinct = packed struct {
    base: values.AnyType, // base is the underlying type that dictates behavior
    mark: values.AnyValue, // mark is a arbitrary distinction.

    pub const mtype: dyn.Type = .{ .type2 = Type2.Distinct };

    pub fn sizeOf(self: Distinct) u32 {
        return self.base.sizeOf();
    }

    pub fn sync(self: Distinct, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.base.sync(io, alloc, src, dst);
        try self.mark.sync(io, alloc, src, dst);
    }

    pub fn check(self: Distinct, io: std.Io, alloc: std.mem.Allocator, src: stores.RO) anyerror!void {
        try values.check_value(values.AnyType, io, alloc, src, self.base);
        try values.check_value(values.AnyValue, io, alloc, src, self.mark);
    }

    pub fn isValue() isValuePrivate {}
};

pub const AnyLazy = packed struct {
    pub const mtype: dyn.Type = .{ .type2 = Type2.AnyLazy };

    pub fn isValue() isValuePrivate {}
};

pub const AnyProg = packed struct {
    pub const mtype: dyn.Type = .{ .type2 = Type2.AnyProg };

    pub fn isValue() isValuePrivate {}
};

// AnyTypeType is the type of AnyType
pub const AnyType = packed struct {
    pub const mtype: dyn.Type = .{ .type2 = Type2.AnyType };

    pub fn isValue() isValuePrivate {}
};

// AnyValueType is the type of AnyValue
pub const AnyValue = packed struct {
    pub const mtype: dyn.Type = .{ .type2 = Type2.AnyValue };

    pub fn isValue() isValuePrivate {}
};

/// Opaques are values of unknown structure, and possibly unknown size.
/// Opaque values cannot be synced, or operated on, they can only be used in a Ref
/// This is the type of an opaque value, which takes up no bits, similar to AnyProg, AnyValue, and AnyType.
pub const Opaque = struct {
    bits: u32 = 0,

    pub fn init(bitlen: ?u32) Opaque {
        return .{ .bits = if (bitlen) |l| l else 0 };
    }

    pub fn size(self: Opaque) !u32 {
        return if (self.bits == 0) null else self.bits;
    }

    pub const mtype: dyn.Type = .{ .type2 = Type2.Opaque };
};

/// e.g.
/// isType(Bit) == true
/// isType(Array) == true
/// isType(u32) == false
pub fn isType(T: type) bool {
    if (!values.isValue(T)) return false;
    if (@typeInfo(T) != .@"struct" and @typeInfo(T) != .@"union" and @typeInfo(T) != .@"enum" and @typeInfo(T) != .@"opaque") return false;
    if (!@hasDecl(T, "mtype")) return false;
    // mtype must be a constant, not a method.
    if (@typeInfo(@TypeOf(T.mtype)) == .@"fn") return false;
    if (@TypeOf(T.mtype) != dyn.Type) return false;
    const dyntype: dyn.Type = T.mtype;
    return switch (dyntype) {
        .type2 => true,
        else => false,
    };
}

test "isType" {
    try std.testing.expect(isType(Bit));
    try std.testing.expect(isType(Array));
    try std.testing.expect(!isType(u32));
}

/// checkIsType checks if the zig type T holds a mycelium Type.
/// it analyzes a compile error if not.
pub inline fn checkIsType(comptime T: type) void {
    // comptime-forced: the call must be evaluated at compile time or the
    // @compileError below would be analyzed unconditionally.
    if (comptime !isType(T)) @compileError(std.fmt.comptimePrint("{any} is not a mycelium type", .{T}));
}

const isValuePrivate = values.isValuePrivate;
