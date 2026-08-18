pub const I0 = packed struct(u30) {
    op: enum(u30) {
        /// ROOT is the fixed point of typeOf.
        ROOT = 0,
        /// SELF evaluates to the current Proc, Lazy, or Fractal
        SELF = 1,
        /// INPUT is the input to the procedure, invaid in a lazy context.
        INPUT = 2,
        /// DATA evalutes to the program data.
        DATA = 3,
    },
};

pub const I1 = packed struct(u30) {
    op: enum(u6) {
        /// identity evaluates to the argument unchanged
        IDENTITY = 0,
        /// uncraft returns a product or array, deconstructing a crafted value into a canonical form.
        UNCRAFT = 1,
        /// unite(oneof: Array[T, _]) -> T , with conditions removed.
        /// panics unless only a single value is defined.
        UNITE = 2,
    },
    arg0: u24,
};

pub const I2 = packed struct(u30) {
    op: enum(u14) {
        /// craft (T: type, value) => T
        /// craft takes a type and value.  value must be the right number of bits for the type.
        CRAFT = 0,
        /// concat merges two values, the result is always the bitwise concatenation.
        CONCAT,
        /// SLOT (array, ) =>
        SLOT,
        /// FIELD (product, u32) => field
        FIELD,
        /// apply (proc, input) => output
        APPLY,
        /// eval (l: Lazy[T]) => T
        EVAL,

        // request response interaction on a port.
        // if the value is not used, then ask must be referenced by `do` to have an effect.
        ASK,
        /// do(effect, value) => evaluates to b, after all port effects implied by a have been
        /// completed.
        DO,

        /// cond(gate, x) => x | gate
        COND,
        /// condtNot(gate, x) evaluates to x | !gate
        COND_NOT,

        /// (l: List(T), slot: u32) => T
        LIST_SLOT,
        /// (l: List(T), x: T) => T
        LIST_APPEND,
        /// (ls: Array[List[T], _]) => List[T]
        LIST_CONCAT,
    },
    arg0: u8,
    arg1: u8,
};

pub const I3 = packed struct(u30) {
    op: enum(u6) {
        /// proc (input_type, output_type, anyprog)
        PROC,
        /// section returns a section from an Array.
        SECTION,
        /// evaluates to the section of an array.
        LIST_SECTION,
        // SET_SLOT(x: Array[T, _], i: u32, val: T) Array[T, _]
        SET_SLOT,
        // SET_SLOT(x: Product[... T ...], i: u32, val: T) => Product[... T ...]
        SET_FIELD,
    },
    arg0: u8,
    arg1: u8,
    arg2: u8,
};

/// I is an instruction
pub const I = union(enum(u2)) {
    i0: I0,
    i1: I1,
    i2: I2,
    i3: I3,
};

const std = @import("std");
const myc = @import("mycelium.zig");

/// used for building programs.
pub const ProgBuilder = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(I),

    pub fn init(alloc: std.mem.Allocator) ProgBuilder {
        return .{ .alloc = alloc, .buf = std.ArrayList(I).initCapacity(alloc, 0) catch unreachable };
    }

    pub fn deinit(self: *ProgBuilder) void {
        self.buf.deinit(self.alloc);
    }

    pub const Node = u32;

    pub fn at(self: ProgBuilder, idx: Node) !I {
        if (self.buf.items.len <= idx) {
            return error.NodeDoesNotExist;
        }
        return self.buf.items[idx];
    }

    fn rel8(self: *ProgBuilder, abs: Node) !u8 {
        _ = try self.at(abs);
        const curr = @as(u32, @intCast(self.buf.items.len));
        const diff = curr - 1 - abs;
        return std.math.cast(u8, diff) orelse error.OffsetTooLarge;
    }

    fn rel24(self: *ProgBuilder, abs: Node) !u24 {
        _ = try self.at(abs);
        const curr = @as(u32, @intCast(self.buf.items.len));
        const diff = curr - 1 - abs;
        return std.math.cast(u24, diff) orelse error.OffsetTooLarge;
    }

    pub fn craft(self: *ProgBuilder, ty: u32, val: u32) !Node {
        const r_ty = try self.rel8(ty);
        const r_val = try self.rel8(val);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .CRAFT, .arg0 = r_ty, .arg1 = r_val } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn input(self: *ProgBuilder) !Node {
        try self.buf.append(self.alloc, I{ .i0 = I0{ .op = .INPUT } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn data(self: *ProgBuilder) !Node {
        try self.buf.append(self.alloc, I{ .i0 = I0{ .op = .DATA } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn identity(self: *ProgBuilder, x: Node) !Node {
        const r_x = try self.rel24(x);
        try self.buf.append(self.alloc, I{ .i1 = I1{ .op = .IDENTITY, .arg0 = r_x } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn apply(self: *ProgBuilder, proc: Node, input_arg: Node) !u32 {
        const r_proc = try self.rel8(proc);
        const r_input = try self.rel8(input_arg);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .APPLY, .arg0 = r_proc, .arg1 = r_input } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn eval(self: *ProgBuilder, lazy: Node) !Node {
        const r_lazy = try self.rel8(lazy);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .EVAL, .arg0 = r_lazy, .arg1 = 0 } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn flush(self: *ProgBuilder, io: std.Io, s: myc.WO, prog_data: myc.AnyValue) !myc.AnyProg {
        return myc.makeAnyProg(io, s, prog_data, self.buf.items);
    }
};
