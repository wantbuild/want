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
        /// post(x: T) => Ref[T]
        /// posts x to the store and returns a reference to it.
        POST = 3,
        /// load(ref: Ref[T]) => T
        /// loads and evaluates the value referenced by ref.
        LOAD = 4,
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
        /// eq(a: T, b: T) => Bit
        /// evaluates to 1 if a and b are equal, else 0.
        EQ,
        /// mux(table: Array[T, 2^n], sel: Array[Bit, n]) => T
        /// evaluates to table[sel]. The table is already evaluated.
        MUX,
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

    pub fn eq(self: *ProgBuilder, a: Node, b: Node) !Node {
        const r_a = try self.rel8(a);
        const r_b = try self.rel8(b);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .EQ, .arg0 = r_a, .arg1 = r_b } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn mux(self: *ProgBuilder, table: Node, sel: Node) !Node {
        const r_table = try self.rel8(table);
        const r_sel = try self.rel8(sel);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .MUX, .arg0 = r_table, .arg1 = r_sel } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn postRef(self: *ProgBuilder, x: Node) !Node {
        const r_x = try self.rel24(x);
        try self.buf.append(self.alloc, I{ .i1 = I1{ .op = .POST, .arg0 = r_x } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn loadRef(self: *ProgBuilder, ref: Node) !Node {
        const r_ref = try self.rel24(ref);
        try self.buf.append(self.alloc, I{ .i1 = I1{ .op = .LOAD, .arg0 = r_ref } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn root(self: *ProgBuilder) !Node {
        try self.buf.append(self.alloc, I{ .i0 = I0{ .op = .ROOT } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn selfNode(self: *ProgBuilder) !Node {
        try self.buf.append(self.alloc, I{ .i0 = I0{ .op = .SELF } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn uncraft(self: *ProgBuilder, x: Node) !Node {
        const r_x = try self.rel24(x);
        try self.buf.append(self.alloc, I{ .i1 = I1{ .op = .UNCRAFT, .arg0 = r_x } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn unite(self: *ProgBuilder, x: Node) !Node {
        const r_x = try self.rel24(x);
        try self.buf.append(self.alloc, I{ .i1 = I1{ .op = .UNITE, .arg0 = r_x } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn concat(self: *ProgBuilder, a: Node, b: Node) !Node {
        const r_a = try self.rel8(a);
        const r_b = try self.rel8(b);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .CONCAT, .arg0 = r_a, .arg1 = r_b } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn slot(self: *ProgBuilder, arr: Node, idx: Node) !Node {
        const r_arr = try self.rel8(arr);
        const r_idx = try self.rel8(idx);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .SLOT, .arg0 = r_arr, .arg1 = r_idx } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn field(self: *ProgBuilder, prod: Node, idx: Node) !Node {
        const r_prod = try self.rel8(prod);
        const r_idx = try self.rel8(idx);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .FIELD, .arg0 = r_prod, .arg1 = r_idx } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn cond(self: *ProgBuilder, gate: Node, x: Node) !Node {
        const r_gate = try self.rel8(gate);
        const r_x = try self.rel8(x);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .COND, .arg0 = r_gate, .arg1 = r_x } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn condNot(self: *ProgBuilder, gate: Node, x: Node) !Node {
        const r_gate = try self.rel8(gate);
        const r_x = try self.rel8(x);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .COND_NOT, .arg0 = r_gate, .arg1 = r_x } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn listSlot(self: *ProgBuilder, l: Node, idx: Node) !Node {
        const r_l = try self.rel8(l);
        const r_idx = try self.rel8(idx);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .LIST_SLOT, .arg0 = r_l, .arg1 = r_idx } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn listAppend(self: *ProgBuilder, l: Node, x: Node) !Node {
        const r_l = try self.rel8(l);
        const r_x = try self.rel8(x);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .LIST_APPEND, .arg0 = r_l, .arg1 = r_x } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn listConcat(self: *ProgBuilder, ls: Node) !Node {
        const r_ls = try self.rel8(ls);
        try self.buf.append(self.alloc, I{ .i2 = I2{ .op = .LIST_CONCAT, .arg0 = r_ls, .arg1 = 0 } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn procSep(self: *ProgBuilder, in_ty: Node, out_ty: Node, anyprog: Node) !Node {
        const r_in = try self.rel8(in_ty);
        const r_out = try self.rel8(out_ty);
        const r_prog = try self.rel8(anyprog);
        try self.buf.append(self.alloc, I{ .i3 = I3{ .op = .PROC, .arg0 = r_in, .arg1 = r_out, .arg2 = r_prog } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn section(self: *ProgBuilder, arr: Node, start: Node, len: Node) !Node {
        const r_arr = try self.rel8(arr);
        const r_start = try self.rel8(start);
        const r_len = try self.rel8(len);
        try self.buf.append(self.alloc, I{ .i3 = I3{ .op = .SECTION, .arg0 = r_arr, .arg1 = r_start, .arg2 = r_len } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn listSection(self: *ProgBuilder, l: Node, start: Node, len: Node) !Node {
        const r_l = try self.rel8(l);
        const r_start = try self.rel8(start);
        const r_len = try self.rel8(len);
        try self.buf.append(self.alloc, I{ .i3 = I3{ .op = .LIST_SECTION, .arg0 = r_l, .arg1 = r_start, .arg2 = r_len } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn setSlot(self: *ProgBuilder, arr: Node, idx: Node, x: Node) !Node {
        const r_arr = try self.rel8(arr);
        const r_idx = try self.rel8(idx);
        const r_x = try self.rel8(x);
        try self.buf.append(self.alloc, I{ .i3 = I3{ .op = .SET_SLOT, .arg0 = r_arr, .arg1 = r_idx, .arg2 = r_x } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn setField(self: *ProgBuilder, prod: Node, idx: Node, x: Node) !Node {
        const r_prod = try self.rel8(prod);
        const r_idx = try self.rel8(idx);
        const r_x = try self.rel8(x);
        try self.buf.append(self.alloc, I{ .i3 = I3{ .op = .SET_FIELD, .arg0 = r_prod, .arg1 = r_idx, .arg2 = r_x } });
        return @intCast(self.buf.items.len - 1);
    }

    pub fn flush(self: *ProgBuilder, io: std.Io, s: myc.WO, prog_data: myc.AnyValue) !myc.AnyProg {
        return myc.makeAnyProg(io, s, prog_data, self.buf.items);
    }
};
