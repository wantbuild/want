const std = @import("std");

pub const TypeCode = enum(u8) {
    Type2 = 0,
    Bit = 1,
    Array = 2,
    Tensor = 3,
    Ref = 4,
    Sum = 5,
    Product = 6,
    List = 7,
    Lazy = 8,
    Proc = 9,
    Fractal = 10,
    Distinct = 11,
    Port = 12,

    AnyType = 14,
    AnyValue = 15,
};

// Type2 is the type of a type in Mycelium.
pub const Type2 = packed struct(u32) {
    code: TypeCode,
    data: u24,
};

// Bit is either 0 or 1.
pub const Bit = u1;

// BitType is the type of a Bit;
pub const BitType = struct {};

pub const CID = u256;

// Ref is a reference to a Value in the store
pub const Ref = packed struct {
    cid: CID,
};

// RefType is the type of a Ref
pub const RefType = packed struct {
    elem: AnyType,
};

pub const ArrayType = packed struct {
    elem: AnyType,
    n: u32,
};

// pub fn SumType(n: comptime_int) [n]AnyType {};

// pub fn ProductType(n: comptime_int) [n]AnyType {};

pub const List = packed struct {
    // ref points to an Array in the store.
    ref: Ref,
    len: u32,
};

pub const ListType = struct {
    elem: AnyType,
};

// Proc is a procedure that can be called on input to produce output.
pub const Proc = struct {
    ref: Ref,
    len: u32,
};

pub const ProcType = struct {
    in: AnyType,
    out: AnyType,
};

// Port is used for IO.
pub const Port = packed struct(32) {
    token: u256,
};

pub const PortType = struct {
    req: AnyType,
    resp: AnyType,
};

// AnyType is a Value capable of storing any type.
pub const AnyType = packed struct {
    type2: Type2,
    // Ref points to an intance of the type.
    ref: Ref,
};

// AnyTypeType is the type of AnyType
pub const AnyTypeType = packed struct {};

// AnyValue returns the type of AnyValue.
pub const AnyValue = packed struct {
    _type: AnyType,
    ref: Ref,
};

// AnyValueType is the type of AnyValue
pub const AnyValueType = packed struct {};

// size_of returns the size of an instance of the Type in bits.
pub fn size_of(comptime T: anytype, x: T) u32 {
    _ = x;
    switch (T) {}
}

// bytesize_of returns the size of an instance of the Type in bytes.
pub fn bytesize_of(comptime T: anytype, x: T) u32 {
    return size_of(T, x) * 8;
}

pub const RO = struct {
    ptr: *anyopaque,
    loadFn: *const fn (ptr: *anyopaque, ref: Ref, buf: []u8) anyerror!void,
    existsFn: *const fn (ptr: *anyopaque, ref: Ref) bool,

    pub fn load(self: RO, ref: Ref, out: anytype) bool {
        const T = @TypeOf(out);
        if (@typeInfo(T) != .Pointer) @compileError("load expects a pointer to a mycelium type, got " ++ @typeName(T));
        if (@typeInfo(T).Pointer.is_const) @compileError("load expects a mutable pointer, got " ++ @typeName(T));
        const Child = @typeInfo(T).Pointer.child;
        if (!isMyceliumType(Child)) @compileError(@typeName(Child) ++ " is not a mycelium type");
        self.loadFn(self.ptr, ref, std.mem.asBytes(out)) catch return false;
        return true;
    }

    pub fn loadRaw(self: RO, ref: Ref, buf: []u8) bool {
        self.loadFn(self.ptr, ref, buf) catch return false;
        return true;
    }

    pub fn exists(self: RO, ref: Ref) bool {
        return self.existsFn(self.ptr, ref);
    }
};

pub const RW = struct {
    ptr: *anyopaque,
    postFn: *const fn (ptr: *anyopaque, ref: Ref, data: []const u8) anyerror!void,
    loadFn: *const fn (ptr: *anyopaque, ref: Ref) ?[]const u8,
    existsFn: *const fn (ptr: *anyopaque, ref: Ref) bool,

    pub fn post(self: RW, ref: Ref, value: anytype) anyerror!void {
        const T = @TypeOf(value);
        if (!isMyceliumType(T)) @compileError(@typeName(T) ++ " is not a mycelium type");
        return self.postFn(self.ptr, ref, std.mem.asBytes(&value));
    }

    pub fn postRaw(self: RW, ref: Ref, data: []const u8) anyerror!void {
        return self.postFn(self.ptr, ref, data);
    }

    pub fn load(self: RW, ref: Ref, out: anytype) bool {
        const T = @TypeOf(out);
        if (@typeInfo(T) != .Pointer) @compileError("load expects a pointer to a mycelium type, got " ++ @typeName(T));
        const Child = @typeInfo(T).Pointer.child;
        if (!isMyceliumType(Child)) @compileError(@typeName(Child) ++ " is not a mycelium type");
        if (self.loadFn(self.ptr, ref)) |data| {
            if (data.len < @sizeOf(Child)) return false;
            @memcpy(std.mem.asBytes(out), data[0..@sizeOf(Child)]);
            return true;
        }
        return false;
    }

    pub fn loadRaw(self: RW, ref: Ref) ?[]const u8 {
        return self.loadFn(self.ptr, ref);
    }

    pub fn exists(self: RW, ref: Ref) bool {
        return self.existsFn(self.ptr, ref);
    }
};

fn isMyceliumType(comptime T: type) bool {
    return T == TypeCode or T == Type2 or T == Bit or T == BitType or
        T == CID or T == Ref or T == RefType or T == ArrayType or
        T == List or T == ListType or T == Proc or T == ProcType or
        T == Port or T == PortType or T == AnyType or T == AnyTypeType or
        T == AnyValue or T == AnyValueType;
}

pub fn sync(rw: RW, ro: RO, av: AnyValue) anyerror!void {
    var buf: [@sizeOf(AnyValue)]u8 = undefined;
    if (ro.loadRaw(av.ref, buf[0..])) {
        try rw.postRaw(av.ref, buf[0..]);
    }
    var type_buf: [@sizeOf(AnyType)]u8 = undefined;
    if (ro.loadRaw(av._type.ref, type_buf[0..])) {
        try rw.postRaw(av._type.ref, type_buf[0..]);
    }
}
