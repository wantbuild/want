pub const I0 = packed struct(u30) {
    pub const Op = enum(u30) {
        /// ROOT is the fixed point of typeOf.
        ROOT = 0,
        /// DATA evalutes to the program data.
        DATA = 1,
        /// INPUT is the input to the procedure, invaid in a lazy context.
        INPUT = 2,
        /// SELF evaluates to the current Proc or Lazy
        SELF = 3,
        /// ZERO evaluates to the Bit 0.
        ZERO = 4,
        /// ONE evaluates to the Bit 1.
        ONE = 5,
        /// SIZE evaluates to the type of a Size, which is Array[Bit, 32]
        SIZE = 6,
        /// B4_k (0 <= k <= 15) evaluates to an Array[Bit, 4] holding the
        /// 4-bit constant k. B4 opcodes carry the constant in their own
        /// opcode value, so every instruction arg stays a uniform relative
        /// node reference — no instruction embeds a raw value immediate.
        /// Larger integers are built by concatenating B4 nibbles
        /// least-significant-first with CONCAT (see Builder.indexConst).
        B4_0 = 7,
        B4_1 = 8,
        B4_2 = 9,
        B4_3 = 10,
        B4_4 = 11,
        B4_5 = 12,
        B4_6 = 13,
        B4_7 = 14,
        B4_8 = 15,
        B4_9 = 16,
        B4_10 = 17,
        B4_11 = 18,
        B4_12 = 19,
        B4_13 = 20,
        B4_14 = 21,
        B4_15 = 22,
    };
    op: Op,
};

/// b4OpValue returns the integer constant a B4_* I0 opcode carries: B4_k = k.
pub fn b4OpValue(op: I0.Op) u8 {
    return @intCast(@as(u30, @intFromEnum(op)) - @as(u30, @intFromEnum(I0.Op.B4_0)));
}

pub const I1 = packed struct(u30) {
    op: enum(u6) {
        /// IDENTITY evaluates to the argument unchanged
        IDENTITY = 0,
        /// UNCRAFT returns a product or array, deconstructing a crafted value into a canonical form.
        UNCRAFT = 1,
        /// EVAL (l: Lazy[T]) => T
        EVAL = 2,
        /// POST(x: T) => Ref[T]
        /// posts x to the store and returns a reference to it.
        POST = 5,
        /// LOAD(ref: Ref[T]) => T
        /// loads and evaluates the value referenced by ref.
        LOAD = 6,
        /// (ls: Array[List[T], _]) => List[T]
        LIST_CONCAT = 7,
    },
    arg0: u24,
};

pub const I2 = packed struct(u30) {
    op: enum(u14) {
        /// CRAFT (t: T, value) => T
        /// craft takes a node of the target type T itself (typically a
        /// compile-time constant) and a value. The type is known statically
        /// from arg0's type; value must be the right number of bits for T.
        CRAFT = 0,
        /// EQ(a: T, b: T) => Bit
        /// evaluates to 1 if a and b are equal, else 0.
        EQ,
        /// MUX (table: Array[T, 2^n], sel: Array[Bit, n]) => T
        /// evaluates to table[sel]. The table is already evaluated.
        MUX,
        /// CONCAT merges two values, the result is always the bitwise concatenation.
        /// CONCAT only operates on Products, and Arrays of the same type.
        /// to get a unit product or array, use CRAFT.
        CONCAT,
        /// SLOT (array: Array[T, n], idx: Size) => T
        /// SLOT does not work on lists, see LIST_SLOT
        SLOT,
        /// FIELD (product, u32) => field
        /// FIELD (sum, u32) => field
        FIELD,
        /// WHICH (x: Sum[...]) => B32
        /// WHICH returns the index of the active case of a Sum as a 32-bit
        /// (Array[Bit, 32]) value.
        WHICH,
        /// apply (proc, input) => output
        APPLY,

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
        /// interact (port: Port, value: AnyValue) => AnyValue
        /// sends `value` to the host on `port` and evaluates to the response.
        INTERACT,
        /// unite(a: T, b: T) => T , with conditions removed.
        /// panics unless exactly one of a, b is defined.
        UNITE,
        /// ANYVALUE_UNWRAP (static T: Type, x: AnyValue) => T
        /// loads the value referenced by an AnyValue cell, checking that the
        /// descriptor the AnyValue carries matches the expected type `T`.
        /// Panics on mismatch; otherwise yields the value typed by `T`.
        ANYVALUE_UNWRAP,
        /// ANYTYPE_UNWRAP (static T: Type2, x: AnyType) => T
        /// loads the runtime value in x, which must have type T.
        /// all the possible values stored in an AnyType have a type, which is a Type2.
        ANYTYPE_UNWRAP,

        // TODO: Add Lazy
        // LAZY (Out: Type, prog: AnyProg) -> Lazy[Out]
        // Lazy analyzes the prog to make sure it is valid to be used
        // in a Lazy that computes Outs.
        // If it is valid, then a Lazy value is returned.
    },
    arg0: u8,
    arg1: u8,
};

pub const I3 = packed struct(u30) {
    op: enum(u6) {
        /// PROC (In: Type, Out: Type, x: AnyProg) -> Proc[In, Out]
        /// PROC returns a new procedure after checking that x is valid
        /// for In and Out.
        /// In and Out must be compile time known.  They are not passed as AnyTypes
        PROC = 0,
        /// SECTION (a: Array[T, n], static beg: Size, static end: Size) -> Array[T, end-beg]
        /// beg and end must be statically-known constants, since the
        /// result type's length is fixed at static-analysis time.
        SECTION = 1,
        /// LIST_SECTION (l: List[T], static beg: Size, static end: Size) -> Array[T, end - beg]
        /// beg and end must be statically-known constants, since the
        /// result type's length is fixed at static-analysis time.
        LIST_SECTION = 2,
        // SET_SLOT(x: Array[T, _], i: u32, val: T) Array[T, _]
        SET_SLOT = 3,
        // SET_SLOT(x: Product[... T ...], i: u32, val: T) => Product[... T ...]
        SET_FIELD = 4,
        /// make_sum (ty: T, idx: B32, payload: elem(T, idx)) => T
        /// T is a statically-known Sum type carried by arg0; idx (a
        /// statically-known B32 index) names the case, and payload is a value
        /// of that case's type. The result is a T whose active case is idx:
        /// the payload at bit offset 0 and the tag in the tail bits, matching
        /// a Sum's value layout.
        MAKE_SUM = 5,
        /// ARRAY_SLICE (a: Array[T, n], beg: Size, end: Size) -> List[T]
        /// beg and end are dynamic (runtime) values, since the result is a
        /// List[T], whose length is a runtime B32.
        ARRAY_SLICE = 6,
        /// LIST_SLICE (l: List[T], beg: Size, end: Size) -> List[T]
        /// beg and end are dynamic (runtime) values, since the result is a
        /// List[T], whose length is a runtime B32.
        LIST_SLICE = 7,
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
const stores = @import("stores");
const myc = @import("mycelium.zig");

/// used for building programs.
///
/// Builder(cap) holds a fixed inline buffer of `cap` u32 slots (each
/// instruction packs into 32 bits) rather than a heap-backed ArrayList, so
/// programs can be built at comptime and their blobs serialized without a
/// runtime allocator. Runtime callers should use `ProgBuilder`, the max-size
/// instance; comptime construction (e.g. accelerators) should use a smaller
/// capacity, since a huge comptime array is expensive to mutate.
pub fn Builder(comptime cap: usize) type {
    return struct {
        /// The number of instructions this builder can hold.
        pub const MAX_LEN: usize = cap;

        buf: [cap]u32,
        /// n is the number of instructions emitted so far.
        n: u32,

        pub fn init(allocator: std.mem.Allocator) @This() {
            _ = allocator; // retained for API compatibility; no heap is used
            return .{ .buf = undefined, .n = 0 };
        }

        pub fn deinit(self: *@This()) void {
            _ = self;
        }

        pub const Node = u32;

        /// encode packs an instruction into a u32 slot: the 2-bit variant tag
        /// in the high bits and the instruction's 30-bit packed payload in the
        /// low bits. Every I variant is a `packed struct(u30)`, so lossless.
        pub fn encode(ins: I) u32 {
            return switch (ins) {
                .i0 => |v| @as(u32, @as(u30, @bitCast(v))),
                .i1 => |v| (@as(u32, 1) << 30) | @as(u32, @as(u30, @bitCast(v))),
                .i2 => |v| (@as(u32, 2) << 30) | @as(u32, @as(u30, @bitCast(v))),
                .i3 => |v| (@as(u32, 3) << 30) | @as(u32, @as(u30, @bitCast(v))),
            };
        }

        /// decode recovers the instruction stored in a u32 slot.
        pub fn decode(x: u32) I {
            const payload: u30 = @truncate(x);
            return switch (x >> 30) {
                0 => I{ .i0 = @bitCast(payload) },
                1 => I{ .i1 = @bitCast(payload) },
                2 => I{ .i2 = @bitCast(payload) },
                3 => I{ .i3 = @bitCast(payload) },
                else => unreachable,
            };
        }

        fn emit(self: *@This(), ins: I) void {
            std.debug.assert(self.n < self.buf.len);
            self.buf[self.n] = encode(ins);
            self.n += 1;
        }

        pub fn at(self: *@This(), idx: Node) !I {
            if (self.n <= idx) {
                return error.NodeDoesNotExist;
            }
            return decode(self.buf[idx]);
        }

        fn rel8(self: *@This(), abs: Node) !u8 {
            _ = try self.at(abs);
            const curr = self.n;
            const diff = curr - 1 - abs;
            return std.math.cast(u8, diff) orelse error.OffsetTooLarge;
        }

        fn rel24(self: *@This(), abs: Node) !u24 {
            _ = try self.at(abs);
            const curr = self.n;
            const diff = curr - 1 - abs;
            return std.math.cast(u24, diff) orelse error.OffsetTooLarge;
        }

        /// ensureNear returns the node that should be referenced by a rel8
        /// operand to evaluate `abs`: `abs` itself when it is still within
        /// rel8 range (255 nodes back) of the end of the program, otherwise a
        /// fresh IDENTITY node (rel24, effectively unbounded) copying `abs`
        /// close to the end. Every rel8 operand should be routed through it so
        /// a large flat body never fails with OffsetTooLarge; IDENTITY is
        /// type-transparent (checked and eval'd through its argument), so
        /// bridging is semantics-preserving.
        fn ensureNear(self: *@This(), abs: Node) !Node {
            if (self.n - 1 - abs <= 255) return abs;
            return self.identity(abs);
        }

        pub fn craft(self: *@This(), ty: u32, val: u32) !Node {
            const e_ty = try self.ensureNear(ty);
            const e_val = try self.ensureNear(val);
            const r_ty = try self.rel8(e_ty);
            const r_val = try self.rel8(e_val);
            self.emit(I{ .i2 = I2{ .op = .CRAFT, .arg0 = r_ty, .arg1 = r_val } });
            return self.n - 1;
        }

        pub fn input(self: *@This()) !Node {
            self.emit(I{ .i0 = I0{ .op = .INPUT } });
            return self.n - 1;
        }

        pub fn data(self: *@This()) !Node {
            self.emit(I{ .i0 = I0{ .op = .DATA } });
            return self.n - 1;
        }

        pub fn zero(self: *@This()) !Node {
            self.emit(I{ .i0 = I0{ .op = .ZERO } });
            return self.n - 1;
        }

        pub fn one(self: *@This()) !Node {
            self.emit(I{ .i0 = I0{ .op = .ONE } });
            return self.n - 1;
        }

        pub fn identity(self: *@This(), x: Node) !Node {
            const r_x = try self.rel24(x);
            self.emit(I{ .i1 = I1{ .op = .IDENTITY, .arg0 = r_x } });
            return self.n - 1;
        }

        pub fn apply(self: *@This(), proc: Node, input_arg: Node) !u32 {
            const e_proc = try self.ensureNear(proc);
            const e_input = try self.ensureNear(input_arg);
            const r_proc = try self.rel8(e_proc);
            const r_input = try self.rel8(e_input);
            self.emit(I{ .i2 = I2{ .op = .APPLY, .arg0 = r_proc, .arg1 = r_input } });
            return self.n - 1;
        }

        pub fn eval(self: *@This(), lazy: Node) !Node {
            const r_lazy = try self.rel24(lazy);
            self.emit(I{ .i1 = I1{ .op = .EVAL, .arg0 = r_lazy } });
            return self.n - 1;
        }

        pub fn eq(self: *@This(), a: Node, b: Node) !Node {
            const e_a = try self.ensureNear(a);
            const e_b = try self.ensureNear(b);
            const r_a = try self.rel8(e_a);
            const r_b = try self.rel8(e_b);
            self.emit(I{ .i2 = I2{ .op = .EQ, .arg0 = r_a, .arg1 = r_b } });
            return self.n - 1;
        }

        pub fn mux(self: *@This(), table: Node, sel: Node) !Node {
            const e_table = try self.ensureNear(table);
            const e_sel = try self.ensureNear(sel);
            const r_table = try self.rel8(e_table);
            const r_sel = try self.rel8(e_sel);
            self.emit(I{ .i2 = I2{ .op = .MUX, .arg0 = r_table, .arg1 = r_sel } });
            return self.n - 1;
        }

        pub fn postRef(self: *@This(), x: Node) !Node {
            const r_x = try self.rel24(x);
            self.emit(I{ .i1 = I1{ .op = .POST, .arg0 = r_x } });
            return self.n - 1;
        }

        pub fn loadRef(self: *@This(), ref: Node) !Node {
            const r_ref = try self.rel24(ref);
            self.emit(I{ .i1 = I1{ .op = .LOAD, .arg0 = r_ref } });
            return self.n - 1;
        }

        /// anyValueUnwrap(av, ty) derefs an AnyValue cell: it evaluates to the
        /// value the AnyValue references, checking its descriptor matches the
        /// expected type `ty` (panicking on mismatch).
        pub fn anyValueUnwrap(self: *@This(), av: Node, ty: Node) !Node {
            const e_av = try self.ensureNear(av);
            const e_ty = try self.ensureNear(ty);
            const r_av = try self.rel8(e_av);
            const r_ty = try self.rel8(e_ty);
            self.emit(I{ .i2 = I2{ .op = .ANYVALUE_UNWRAP, .arg0 = r_av, .arg1 = r_ty } });
            return self.n - 1;
        }

        pub fn root(self: *@This()) !Node {
            self.emit(I{ .i0 = I0{ .op = .ROOT } });
            return self.n - 1;
        }

        pub fn selfNode(self: *@This()) !Node {
            self.emit(I{ .i0 = I0{ .op = .SELF } });
            return self.n - 1;
        }

        pub fn uncraft(self: *@This(), x: Node) !Node {
            const r_x = try self.rel24(x);
            self.emit(I{ .i1 = I1{ .op = .UNCRAFT, .arg0 = r_x } });
            return self.n - 1;
        }

        pub fn unite(self: *@This(), a: Node, b: Node) !Node {
            const e_a = try self.ensureNear(a);
            const e_b = try self.ensureNear(b);
            const r_a = try self.rel8(e_a);
            const r_b = try self.rel8(e_b);
            self.emit(I{ .i2 = I2{ .op = .UNITE, .arg0 = r_a, .arg1 = r_b } });
            return self.n - 1;
        }

        pub fn concat(self: *@This(), a: Node, b: Node) !Node {
            const e_a = try self.ensureNear(a);
            const e_b = try self.ensureNear(b);
            const r_a = try self.rel8(e_a);
            const r_b = try self.rel8(e_b);
            self.emit(I{ .i2 = I2{ .op = .CONCAT, .arg0 = r_a, .arg1 = r_b } });
            return self.n - 1;
        }

        pub fn slot(self: *@This(), arr: Node, idx: Node) !Node {
            const e_arr = try self.ensureNear(arr);
            const e_idx = try self.ensureNear(idx);
            const r_arr = try self.rel8(e_arr);
            const r_idx = try self.rel8(e_idx);
            self.emit(I{ .i2 = I2{ .op = .SLOT, .arg0 = r_arr, .arg1 = r_idx } });
            return self.n - 1;
        }

        pub fn field(self: *@This(), prod: Node, idx: Node) !Node {
            const e_prod = try self.ensureNear(prod);
            const e_idx = try self.ensureNear(idx);
            const r_prod = try self.rel8(e_prod);
            const r_idx = try self.rel8(e_idx);
            self.emit(I{ .i2 = I2{ .op = .FIELD, .arg0 = r_prod, .arg1 = r_idx } });
            return self.n - 1;
        }

        pub fn cond(self: *@This(), gate: Node, x: Node) !Node {
            const e_gate = try self.ensureNear(gate);
            const e_x = try self.ensureNear(x);
            const r_gate = try self.rel8(e_gate);
            const r_x = try self.rel8(e_x);
            self.emit(I{ .i2 = I2{ .op = .COND, .arg0 = r_gate, .arg1 = r_x } });
            return self.n - 1;
        }

        pub fn condNot(self: *@This(), gate: Node, x: Node) !Node {
            const e_gate = try self.ensureNear(gate);
            const e_x = try self.ensureNear(x);
            const r_gate = try self.rel8(e_gate);
            const r_x = try self.rel8(e_x);
            self.emit(I{ .i2 = I2{ .op = .COND_NOT, .arg0 = r_gate, .arg1 = r_x } });
            return self.n - 1;
        }

        pub fn listSlot(self: *@This(), l: Node, idx: Node) !Node {
            const e_l = try self.ensureNear(l);
            const e_idx = try self.ensureNear(idx);
            const r_l = try self.rel8(e_l);
            const r_idx = try self.rel8(e_idx);
            self.emit(I{ .i2 = I2{ .op = .LIST_SLOT, .arg0 = r_l, .arg1 = r_idx } });
            return self.n - 1;
        }

        pub fn listAppend(self: *@This(), l: Node, x: Node) !Node {
            const e_l = try self.ensureNear(l);
            const e_x = try self.ensureNear(x);
            const r_l = try self.rel8(e_l);
            const r_x = try self.rel8(e_x);
            self.emit(I{ .i2 = I2{ .op = .LIST_APPEND, .arg0 = r_l, .arg1 = r_x } });
            return self.n - 1;
        }

        pub fn listConcat(self: *@This(), ls: Node) !Node {
            const e_ls = try self.ensureNear(ls);
            const r_ls = try self.rel8(e_ls);
            self.emit(I{ .i1 = I1{ .op = .LIST_CONCAT, .arg0 = r_ls } });
            return self.n - 1;
        }

        pub fn interact(self: *@This(), port: Node, value: Node) !Node {
            const e_port = try self.ensureNear(port);
            const e_value = try self.ensureNear(value);
            const r_port = try self.rel8(e_port);
            const r_value = try self.rel8(e_value);
            self.emit(I{ .i2 = I2{ .op = .INTERACT, .arg0 = r_port, .arg1 = r_value } });
            return self.n - 1;
        }

        pub fn procSep(self: *@This(), in_ty: Node, out_ty: Node, anyprog: Node) !Node {
            const e_in = try self.ensureNear(in_ty);
            const e_out = try self.ensureNear(out_ty);
            const e_prog = try self.ensureNear(anyprog);
            const r_in = try self.rel8(e_in);
            const r_out = try self.rel8(e_out);
            const r_prog = try self.rel8(e_prog);
            self.emit(I{ .i3 = I3{ .op = .PROC, .arg0 = r_in, .arg1 = r_out, .arg2 = r_prog } });
            return self.n - 1;
        }

        pub fn section(self: *@This(), arr: Node, start: Node, end: Node) !Node {
            const e_arr = try self.ensureNear(arr);
            const e_start = try self.ensureNear(start);
            const e_end = try self.ensureNear(end);
            const r_arr = try self.rel8(e_arr);
            const r_start = try self.rel8(e_start);
            const r_end = try self.rel8(e_end);
            self.emit(I{ .i3 = I3{ .op = .SECTION, .arg0 = r_arr, .arg1 = r_start, .arg2 = r_end } });
            return self.n - 1;
        }

        pub fn listSection(self: *@This(), l: Node, start: Node, end: Node) !Node {
            const e_l = try self.ensureNear(l);
            const e_start = try self.ensureNear(start);
            const e_end = try self.ensureNear(end);
            const r_l = try self.rel8(e_l);
            const r_start = try self.rel8(e_start);
            const r_end = try self.rel8(e_end);
            self.emit(I{ .i3 = I3{ .op = .LIST_SECTION, .arg0 = r_l, .arg1 = r_start, .arg2 = r_end } });
            return self.n - 1;
        }

        /// arraySlice returns a List containing elements a[beg..end] of an
        /// Array. beg and end are dynamic runtime values.
        pub fn arraySlice(self: *@This(), a: Node, beg: Node, end: Node) !Node {
            const e_a = try self.ensureNear(a);
            const e_beg = try self.ensureNear(beg);
            const e_end = try self.ensureNear(end);
            const r_a = try self.rel8(e_a);
            const r_beg = try self.rel8(e_beg);
            const r_end = try self.rel8(e_end);
            self.emit(I{ .i3 = I3{ .op = .ARRAY_SLICE, .arg0 = r_a, .arg1 = r_beg, .arg2 = r_end } });
            return self.n - 1;
        }

        /// listSlice returns a List containing elements l[beg..end] of a List.
        /// beg and end are dynamic runtime values.
        pub fn listSlice(self: *@This(), l: Node, beg: Node, end: Node) !Node {
            const e_l = try self.ensureNear(l);
            const e_beg = try self.ensureNear(beg);
            const e_end = try self.ensureNear(end);
            const r_l = try self.rel8(e_l);
            const r_beg = try self.rel8(e_beg);
            const r_end = try self.rel8(e_end);
            self.emit(I{ .i3 = I3{ .op = .LIST_SLICE, .arg0 = r_l, .arg1 = r_beg, .arg2 = r_end } });
            return self.n - 1;
        }

        pub fn setSlot(self: *@This(), arr: Node, idx: Node, x: Node) !Node {
            const e_arr = try self.ensureNear(arr);
            const e_idx = try self.ensureNear(idx);
            const e_x = try self.ensureNear(x);
            const r_arr = try self.rel8(e_arr);
            const r_idx = try self.rel8(e_idx);
            const r_x = try self.rel8(e_x);
            self.emit(I{ .i3 = I3{ .op = .SET_SLOT, .arg0 = r_arr, .arg1 = r_idx, .arg2 = r_x } });
            return self.n - 1;
        }

        pub fn setField(self: *@This(), prod: Node, idx: Node, x: Node) !Node {
            const e_prod = try self.ensureNear(prod);
            const e_idx = try self.ensureNear(idx);
            const e_x = try self.ensureNear(x);
            const r_prod = try self.rel8(e_prod);
            const r_idx = try self.rel8(e_idx);
            const r_x = try self.rel8(e_x);
            self.emit(I{ .i3 = I3{ .op = .SET_FIELD, .arg0 = r_prod, .arg1 = r_idx, .arg2 = r_x } });
            return self.n - 1;
        }

        /// indexConst emits a node evaluating to the constant integer `v` as
        /// an Array[Bit, 32]-style index (mycelium's usize). A value below 16
        /// is a single B4_* opcode; any value below 2^32 is the
        /// least-significant-first CONCAT chain of its B4 nibbles (up to
        /// eight concats). The constant rides in the opcodes themselves, so
        /// no instruction embeds a raw value immediate: every arg is a
        /// uniform relative node reference.
        pub fn indexConst(self: *@This(), v: u32) !Node {
            if (v < 16) {
                const base: u30 = @intFromEnum(I0.Op.B4_0);
                self.emit(I{ .i0 = I0{ .op = @enumFromInt(base + @as(u30, @intCast(v))) } });
                return self.n - 1;
            }
            var nibs: [8]u4 = undefined;
            var n: usize = 0;
            var rest = v;
            while (rest != 0) : (n += 1) {
                nibs[n] = @truncate(rest);
                rest >>= 4;
            }
            var acc = try self.indexConst(nibs[0]);
            for (1..n) |k| {
                acc = try self.concat(acc, try self.indexConst(nibs[k]));
            }
            return acc;
        }

        /// which returns the index of the active case of a Sum value: the
        /// tag bits read as a B32 (Array[Bit, 32]) value.
        pub fn which(self: *@This(), x: Node) !Node {
            const e_x = try self.ensureNear(x);
            const r_x = try self.rel8(e_x);
            self.emit(I{ .i2 = I2{ .op = .WHICH, .arg0 = r_x, .arg1 = 0 } });
            return self.n - 1;
        }

        /// makeSum builds a Sum value: `ty` is a node of the target (statically
        /// known) Sum type, `idx` is a statically-known B32 case index, and
        /// `payload` is a value of that case's type. The result is a value of
        /// ty's type with idx as the active case.
        pub fn makeSum(self: *@This(), ty: Node, idx: Node, payload: Node) !Node {
            const e_ty = try self.ensureNear(ty);
            const e_idx = try self.ensureNear(idx);
            const e_payload = try self.ensureNear(payload);
            const r_ty = try self.rel8(e_ty);
            const r_idx = try self.rel8(e_idx);
            const r_payload = try self.rel8(e_payload);
            self.emit(I{ .i3 = I3{ .op = .MAKE_SUM, .arg0 = r_ty, .arg1 = r_idx, .arg2 = r_payload } });
            return self.n - 1;
        }

        /// flush serializes the program into a byte blob (the `AnyValue` data
        /// bytes followed by the 4-byte instruction slots) and posts it,
        /// returning the content-addressed AnyProg. No heap allocation is used, so
        /// this works at comptime when `s` is a comptime-capable store such as
        /// `stores.Null`.
        pub fn flush(self: *@This(), io: std.Io, s: myc.WO, prog_data: myc.AnyValue) !myc.AnyProg {
            const av_size = myc.ANY_VALUE_BYTES;
            const n: usize = self.n;
            const total = av_size + n * @sizeOf(u32);
            var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
            @memcpy(buf[0..av_size], std.mem.asBytes(&prog_data)[0..av_size]);
            @memcpy(buf[av_size..total], std.mem.sliceAsBytes(self.buf[0..n]));
            const ref_cid = try s.post(io, buf[0..total]);
            return myc.AnyProg{
                .ref = .{ .cid = ref_cid },
                .len = @intCast(n),
                .has_data = true,
            };
        }
    };
}

/// maxLen is the largest number of instructions a serialized program can
/// hold, given the max blob size and 4 bytes per instruction slot.
pub const maxLen: usize = (stores.MAX_BLOB_SIZE - (@bitSizeOf(myc.AnyValue) / 8)) / @sizeOf(u32);

/// ProgBuilder is the max-size builder for runtime program construction.
pub const ProgBuilder = Builder(maxLen);

test "b4OpValue maps B4 opcodes to their carried nibble" {
    try std.testing.expectEqual(@as(u8, 0), b4OpValue(I0.Op.B4_0));
    try std.testing.expectEqual(@as(u8, 15), b4OpValue(I0.Op.B4_15));
}

test "indexConst emits a single B4 opcode for values below 16" {
    var b: Builder(16) = Builder(16).init(std.testing.allocator);
    defer b.deinit();
    const n = try b.indexConst(0);
    const ins = try b.at(n);
    try std.testing.expect(ins == .i0);
    try std.testing.expectEqual(I0.Op.B4_0, ins.i0.op);
}

test "indexConst concats B4 nibbles least-significant-first for wider values" {
    var b: Builder(16) = Builder(16).init(std.testing.allocator);
    defer b.deinit();
    const n = try b.indexConst(0x1234);
    const ins = try b.at(n);
    // concat(B4_4, B4_3, B4_2, B4_1): 0x1234 = little-endian nibbles 4,3,2,1.
    try std.testing.expect(ins == .i2);
    try std.testing.expect(ins.i2.op == .CONCAT);
}
