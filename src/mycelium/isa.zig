pub const I0 = packed struct(u30) {
    /// Class discriminates the payload union. The enum is non-exhaustive so a
    /// corrupt or hostile program blob (class 3) reads back as an unnamed
    /// value instead of tripping an enum safety check; consumers must reject
    /// unnamed values.
    pub const Class = enum(u2) {
        SPECIAL = 0,
        BITARRAY_LITERAL = 1,
        SIZE_LITERAL = 2,
        _,
    };

    /// Special enumerates the zero-operand SPECIAL ops. Non-exhaustive for
    /// the same reason as Class.
    pub const Special = enum(u28) {
        /// ZERO evaluates to the Bit 0.
        ZERO = 0,
        /// ONE evaluates to the Bit 1.
        ONE = 1,
        /// ROOT is the fixed point of typeOf.
        ROOT = 2,

        /// DATA evalutes to the program data.
        DATA = 3,
        /// INPUT is the input to the procedure, invaid in a lazy context.
        INPUT = 4,
        /// SELF evaluates to the current Proc or Lazy
        SELF = 5,
        /// SIZE_TYPE evaluates to the type of a Size, which is Array[Bit, 32]
        SIZE_TYPE = 6,
        _,
    };

    /// class discriminates the payload union
    class: Class,
    payload: packed union(u28) {
        special: Special,
        bitarray: u28,
        // size_literals are zero extended to a full 32 bits.
        // size_literal has the low number bits.
        size_literal: u28,
    },
};

/// bitArrayLen returns the length n of the Array[Bit, n] encoded by a
/// BITARRAY_LITERAL payload: the payload packs a sentinel 1 bit at position n
/// above the n data bits, so n is the position of the first (most
/// significant) 1 bit. The all-zero payload — the one value the sentinel
/// cannot represent, since 1 << 28 does not fit — encodes Array[Bit, 28]
/// holding 0.
pub fn bitArrayLen(payload: u28) u5 {
    if (payload == 0) return 28;
    return @intCast(27 - @clz(payload));
}

/// bitArrayData returns the Array[Bit, n] value encoded by a
/// BITARRAY_LITERAL payload: the low bitArrayLen(payload) bits, with element
/// i at payload bit i.
pub fn bitArrayData(payload: u28) u28 {
    const n = bitArrayLen(payload);
    const mask: u32 = (@as(u32, 1) << n) - 1;
    return @truncate(@as(u32, payload) & mask);
}

pub const I1 = packed struct(u30) {
    op: enum(u6) {
        /// IDENTITY evaluates to the argument unchanged
        IDENTITY = 0,
        /// UNCRAFT returns a product or array, deconstructing a crafted value into a canonical form.
        UNCRAFT = 1,
        /// EVAL (l: Lazy[T]) => T
        EVAL = 2,
        /// POST_RUN(x: Array[T, n]) => Ref[Run[T]]
        /// POST_RUN posts the packed element bits to the store and returns a
        /// Ref to a Run of them. Unlike POST it does not preserve the Array
        /// shape: the blob is keyed by the Run type (independent of n), so
        /// every list ref of a given element type shares one storeKey.
        POST_RUN = 3,
        /// POST(x: T) => Ref[T]
        /// posts x to the store and returns a reference to it.
        POST = 5,
        /// LOAD(ref: Ref[T]) => T
        /// loads and evaluates the value referenced by ref.
        LOAD = 6,
        /// LIST_CONCAT (ls: Array[List[T], n]) => List[T]
        /// - where n is compile time known
        /// LIST_CONCAT concatenates several Lists into a single list.
        /// The size of the Array passed to LIST_CONCAT must be known at compile time.
        LIST_CONCAT = 7,
        /// PANIC(x: T) => Sum[]
        /// PANIC is defined to return an instance of the empty Sum, which is impossible.
        /// panics with fault value x, halting the machine.
        PANIC = 8,
        /// WHICH (x: Sum[...]) => B32
        /// WHICH returns the index of the active case of a Sum as a 32-bit
        /// (Array[Bit, 32]) value.
        WHICH = 9,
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
        /// apply (proc, input) => output
        APPLY,

        // request response interaction on a port.
        // if the value is not used, then ask must be referenced by `do` to have an effect.
        // ASK(port: Port[In, Out], x: In) -> Out
        ASK,
        /// do(effect, value) => evaluates to b, after all port effects implied by a have been
        /// completed.
        DO,

        /// cond(gate, x) => x | gate
        COND,
        /// condtNot(gate, x) evaluates to x | !gate
        COND_NOT,

        /// LIST_SLOT (l: List[T], slot: u32) => T
        LIST_SLOT,
        /// LIST_APPEND (l: List[T], x: T) => List[T]
        LIST_APPEND,
        /// unite(a: T, b: T) => T , with conditions removed.
        /// panics unless exactly one of a, b is defined.
        UNITE,
        /// ANYVALUE_UNWRAP (static T: Type, x: AnyValue) => Ref[T]
        /// checks that the descriptor the AnyValue cell carries matches the
        /// expected type `T`, and returns the Ref to the value the cell holds.
        /// Panics on mismatch. It never loads the value; callers that need the
        /// value itself follow it with LOAD.
        ANYVALUE_UNWRAP,
        /// ANYTYPE_UNWRAP (static T: Type, x: AnyType) => Ref[T]
        /// checks that the Type2 the AnyType cell carries matches the expected
        /// type `T`, and returns the Ref to the type descriptor the cell holds.
        /// Panics on mismatch. It never loads the descriptor.
        ANYTYPE_UNWRAP,
        /// MAKE_ANYTYPE (refT: Ref[T], t2: Type2) => AnyType
        /// assembles the AnyType format from its parts: a Ref to the type
        /// descriptor and the Type2 code. No store access.
        MAKE_ANYTYPE,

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
        /// MAKE_ANYVALUE (refV: Ref[V], refT: Ref[T], t2: Type2) => AnyValue
        /// assembles the AnyValue format from its parts: a Ref to the value, a
        /// Ref to the value's type descriptor, and that descriptor's Type2
        /// code. No store access.
        MAKE_ANYVALUE = 8,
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

/// Builder assembles a program's instruction stream: each instruction packs
/// into a u32 slot, and node references are indices into that stream.
///
/// The slots are allocated from an arena taken in `init` and grown on demand,
/// so the builder is not generic over a capacity and holds no inline buffer.
/// `deinit` frees the whole arena. Callers that want a bounded builder pass a
/// `std.heap.FixedBufferAllocator` over a stack buffer as the arena's backing
/// allocator.
pub const Builder = struct {
    arena: std.heap.ArenaAllocator,
    /// buf holds the emitted instruction slots; it is grown geometrically.
    buf: []u32 = &.{},
    /// n is the number of instructions emitted so far.
    n: u32 = 0,

    pub fn init(alloc: std.mem.Allocator) Builder {
        return .{ .arena = std.heap.ArenaAllocator.init(alloc) };
    }

    pub fn deinit(self: *Builder) void {
        self.arena.deinit();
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

    fn emit(self: *@This(), ins: I) !void {
        if (self.n == self.buf.len) {
            const cap = if (self.buf.len == 0) 64 else self.buf.len * 2;
            self.buf = try self.arena.allocator().realloc(self.buf, cap);
        }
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
    /// TODO: add this to rel* above, remove from most methods calling it explicitly
    fn ensureNear(self: *@This(), abs: Node) !Node {
        if (self.n - 1 - abs <= 255) return abs;
        return self.identity(abs);
    }

    pub fn craft(self: *@This(), ty: u32, val: u32) !Node {
        const e_ty = try self.ensureNear(ty);
        const e_val = try self.ensureNear(val);
        const r_ty = try self.rel8(e_ty);
        const r_val = try self.rel8(e_val);
        try self.emit(I{ .i2 = I2{ .op = .CRAFT, .arg0 = r_ty, .arg1 = r_val } });
        return self.n - 1;
    }

    fn emitSpecial(self: *@This(), s: I0.Special) !void {
        try self.emit(I{ .i0 = I0{ .class = .SPECIAL, .payload = .{ .special = s } } });
    }

    pub fn input(self: *@This()) !Node {
        try self.emitSpecial(.INPUT);
        return self.n - 1;
    }

    pub fn data(self: *@This()) !Node {
        try self.emitSpecial(.DATA);
        return self.n - 1;
    }

    pub fn zero(self: *@This()) !Node {
        try self.emitSpecial(.ZERO);
        return self.n - 1;
    }

    pub fn one(self: *@This()) !Node {
        try self.emitSpecial(.ONE);
        return self.n - 1;
    }

    pub fn identity(self: *@This(), x: Node) !Node {
        const r_x = try self.rel24(x);
        try self.emit(I{ .i1 = I1{ .op = .IDENTITY, .arg0 = r_x } });
        return self.n - 1;
    }

    pub fn apply(self: *@This(), proc: Node, input_arg: Node) !u32 {
        const e_proc = try self.ensureNear(proc);
        const e_input = try self.ensureNear(input_arg);
        const r_proc = try self.rel8(e_proc);
        const r_input = try self.rel8(e_input);
        try self.emit(I{ .i2 = I2{ .op = .APPLY, .arg0 = r_proc, .arg1 = r_input } });
        return self.n - 1;
    }

    pub fn eval(self: *@This(), lazy: Node) !Node {
        const r_lazy = try self.rel24(lazy);
        try self.emit(I{ .i1 = I1{ .op = .EVAL, .arg0 = r_lazy } });
        return self.n - 1;
    }

    pub fn eq(self: *@This(), a: Node, b: Node) !Node {
        const e_a = try self.ensureNear(a);
        const e_b = try self.ensureNear(b);
        const r_a = try self.rel8(e_a);
        const r_b = try self.rel8(e_b);
        try self.emit(I{ .i2 = I2{ .op = .EQ, .arg0 = r_a, .arg1 = r_b } });
        return self.n - 1;
    }

    pub fn mux(self: *@This(), table: Node, sel: Node) !Node {
        const e_table = try self.ensureNear(table);
        const e_sel = try self.ensureNear(sel);
        const r_table = try self.rel8(e_table);
        const r_sel = try self.rel8(e_sel);
        try self.emit(I{ .i2 = I2{ .op = .MUX, .arg0 = r_table, .arg1 = r_sel } });
        return self.n - 1;
    }

    pub fn postRef(self: *@This(), x: Node) !Node {
        const r_x = try self.rel24(x);
        try self.emit(I{ .i1 = I1{ .op = .POST, .arg0 = r_x } });
        return self.n - 1;
    }

    /// postRun(x) posts the packed element bits of an Array[T, n] and returns
    /// a Ref[Run[T]], keyed independent of n (the list storeKey).
    pub fn postRun(self: *@This(), x: Node) !Node {
        const r_x = try self.rel24(x);
        try self.emit(I{ .i1 = I1{ .op = .POST_RUN, .arg0 = r_x } });
        return self.n - 1;
    }

    pub fn loadRef(self: *@This(), ref: Node) !Node {
        const r_ref = try self.rel24(ref);
        try self.emit(I{ .i1 = I1{ .op = .LOAD, .arg0 = r_ref } });
        return self.n - 1;
    }

    /// anyValueUnwrap(ty, av) checks an AnyValue cell's descriptor against the
    /// compile-time type node `ty` (panicking on mismatch) and evaluates to the
    /// Ref to the value the cell holds, typed by `ty`. It performs no load.
    pub fn anyValueUnwrap(self: *@This(), ty: Node, av: Node) !Node {
        const e_ty = try self.ensureNear(ty);
        const e_av = try self.ensureNear(av);
        const r_ty = try self.rel8(e_ty);
        const r_av = try self.rel8(e_av);
        try self.emit(I{ .i2 = I2{ .op = .ANYVALUE_UNWRAP, .arg0 = r_ty, .arg1 = r_av } });
        return self.n - 1;
    }

    /// anyTypeUnwrap(ty, at) checks an AnyType box's Type2 against the
    /// compile-time type node `ty` (panicking on mismatch) and evaluates to the
    /// Ref to the type descriptor the box holds, typed by `ty`. It performs no
    /// load.
    pub fn anyTypeUnwrap(self: *@This(), ty: Node, box: Node) !Node {
        const e_ty = try self.ensureNear(ty);
        const e_at = try self.ensureNear(box);
        const r_ty = try self.rel8(e_ty);
        const r_at = try self.rel8(e_at);
        try self.emit(I{ .i2 = I2{ .op = .ANYTYPE_UNWRAP, .arg0 = r_ty, .arg1 = r_at } });
        return self.n - 1;
    }

    /// makeAnyType(refT, t2) assembles an AnyType from a Ref to the type
    /// descriptor and its Type2 code. It performs no store access.
    pub fn makeAnyType(self: *@This(), ref_t: Node, t2: Node) !Node {
        const e_ref = try self.ensureNear(ref_t);
        const e_t2 = try self.ensureNear(t2);
        const r_ref = try self.rel8(e_ref);
        const r_t2 = try self.rel8(e_t2);
        try self.emit(I{ .i2 = I2{ .op = .MAKE_ANYTYPE, .arg0 = r_ref, .arg1 = r_t2 } });
        return self.n - 1;
    }

    /// makeAnyValue(refV, refT, t2) assembles an AnyValue from a Ref to the
    /// value, a Ref to the value's type descriptor, and that descriptor's
    /// Type2 code. It performs no store access.
    pub fn makeAnyValue(self: *@This(), ref_v: Node, ref_t: Node, t2: Node) !Node {
        const e_ref_v = try self.ensureNear(ref_v);
        const e_ref_t = try self.ensureNear(ref_t);
        const e_t2 = try self.ensureNear(t2);
        const r_ref_v = try self.rel8(e_ref_v);
        const r_ref_t = try self.rel8(e_ref_t);
        const r_t2 = try self.rel8(e_t2);
        try self.emit(I{ .i3 = I3{ .op = .MAKE_ANYVALUE, .arg0 = r_ref_v, .arg1 = r_ref_t, .arg2 = r_t2 } });
        return self.n - 1;
    }

    pub fn root(self: *@This()) !Node {
        try self.emitSpecial(.ROOT);
        return self.n - 1;
    }

    pub fn selfNode(self: *@This()) !Node {
        try self.emitSpecial(.SELF);
        return self.n - 1;
    }

    /// sizeType emits a SIZE_TYPE node evaluating to the type of a Size:
    /// the ArrayType Array[Bit, 32] descriptor.
    pub fn sizeType(self: *@This()) !Node {
        try self.emitSpecial(.SIZE_TYPE);
        return self.n - 1;
    }

    pub fn uncraft(self: *@This(), x: Node) !Node {
        const r_x = try self.rel24(x);
        try self.emit(I{ .i1 = I1{ .op = .UNCRAFT, .arg0 = r_x } });
        return self.n - 1;
    }

    pub fn panicOp(self: *@This(), x: Node) !Node {
        const r_x = try self.rel24(x);
        try self.emit(I{ .i1 = I1{ .op = .PANIC, .arg0 = r_x } });
        return self.n - 1;
    }

    pub fn unite(self: *@This(), a: Node, b: Node) !Node {
        const e_a = try self.ensureNear(a);
        const e_b = try self.ensureNear(b);
        const r_a = try self.rel8(e_a);
        const r_b = try self.rel8(e_b);
        try self.emit(I{ .i2 = I2{ .op = .UNITE, .arg0 = r_a, .arg1 = r_b } });
        return self.n - 1;
    }

    pub fn concat(self: *@This(), a: Node, b: Node) !Node {
        const e_a = try self.ensureNear(a);
        const e_b = try self.ensureNear(b);
        const r_a = try self.rel8(e_a);
        const r_b = try self.rel8(e_b);
        try self.emit(I{ .i2 = I2{ .op = .CONCAT, .arg0 = r_a, .arg1 = r_b } });
        return self.n - 1;
    }

    pub fn slot(self: *@This(), arr: Node, idx: Node) !Node {
        const e_arr = try self.ensureNear(arr);
        const e_idx = try self.ensureNear(idx);
        const r_arr = try self.rel8(e_arr);
        const r_idx = try self.rel8(e_idx);
        try self.emit(I{ .i2 = I2{ .op = .SLOT, .arg0 = r_arr, .arg1 = r_idx } });
        return self.n - 1;
    }

    pub fn field(self: *@This(), prod: Node, idx: Node) !Node {
        const e_prod = try self.ensureNear(prod);
        const e_idx = try self.ensureNear(idx);
        const r_prod = try self.rel8(e_prod);
        const r_idx = try self.rel8(e_idx);
        try self.emit(I{ .i2 = I2{ .op = .FIELD, .arg0 = r_prod, .arg1 = r_idx } });
        return self.n - 1;
    }

    pub fn cond(self: *@This(), gate: Node, x: Node) !Node {
        const e_gate = try self.ensureNear(gate);
        const e_x = try self.ensureNear(x);
        const r_gate = try self.rel8(e_gate);
        const r_x = try self.rel8(e_x);
        try self.emit(I{ .i2 = I2{ .op = .COND, .arg0 = r_gate, .arg1 = r_x } });
        return self.n - 1;
    }

    pub fn condNot(self: *@This(), gate: Node, x: Node) !Node {
        const e_gate = try self.ensureNear(gate);
        const e_x = try self.ensureNear(x);
        const r_gate = try self.rel8(e_gate);
        const r_x = try self.rel8(e_x);
        try self.emit(I{ .i2 = I2{ .op = .COND_NOT, .arg0 = r_gate, .arg1 = r_x } });
        return self.n - 1;
    }

    pub fn listSlot(self: *@This(), l: Node, idx: Node) !Node {
        const e_l = try self.ensureNear(l);
        const e_idx = try self.ensureNear(idx);
        const r_l = try self.rel8(e_l);
        const r_idx = try self.rel8(e_idx);
        try self.emit(I{ .i2 = I2{ .op = .LIST_SLOT, .arg0 = r_l, .arg1 = r_idx } });
        return self.n - 1;
    }

    pub fn listAppend(self: *@This(), l: Node, x: Node) !Node {
        const e_l = try self.ensureNear(l);
        const e_x = try self.ensureNear(x);
        const r_l = try self.rel8(e_l);
        const r_x = try self.rel8(e_x);
        try self.emit(I{ .i2 = I2{ .op = .LIST_APPEND, .arg0 = r_l, .arg1 = r_x } });
        return self.n - 1;
    }

    pub fn listConcat(self: *@This(), ls: Node) !Node {
        const e_ls = try self.ensureNear(ls);
        const r_ls = try self.rel8(e_ls);
        try self.emit(I{ .i1 = I1{ .op = .LIST_CONCAT, .arg0 = r_ls } });
        return self.n - 1;
    }

    /// ask(port, value) sends `value` to the host on `port` and
    /// evaluates to the response.
    pub fn ask(self: *@This(), port: Node, value: Node) !Node {
        const e_port = try self.ensureNear(port);
        const e_value = try self.ensureNear(value);
        const r_port = try self.rel8(e_port);
        const r_value = try self.rel8(e_value);
        try self.emit(I{ .i2 = I2{ .op = .ASK, .arg0 = r_port, .arg1 = r_value } });
        return self.n - 1;
    }

    pub fn procSep(self: *@This(), in_ty: Node, out_ty: Node, anyprog: Node) !Node {
        const e_in = try self.ensureNear(in_ty);
        const e_out = try self.ensureNear(out_ty);
        const e_prog = try self.ensureNear(anyprog);
        const r_in = try self.rel8(e_in);
        const r_out = try self.rel8(e_out);
        const r_prog = try self.rel8(e_prog);
        try self.emit(I{ .i3 = I3{ .op = .PROC, .arg0 = r_in, .arg1 = r_out, .arg2 = r_prog } });
        return self.n - 1;
    }

    pub fn section(self: *@This(), arr: Node, start: Node, end: Node) !Node {
        const e_arr = try self.ensureNear(arr);
        const e_start = try self.ensureNear(start);
        const e_end = try self.ensureNear(end);
        const r_arr = try self.rel8(e_arr);
        const r_start = try self.rel8(e_start);
        const r_end = try self.rel8(e_end);
        try self.emit(I{ .i3 = I3{ .op = .SECTION, .arg0 = r_arr, .arg1 = r_start, .arg2 = r_end } });
        return self.n - 1;
    }

    pub fn listSection(self: *@This(), l: Node, start: Node, end: Node) !Node {
        const e_l = try self.ensureNear(l);
        const e_start = try self.ensureNear(start);
        const e_end = try self.ensureNear(end);
        const r_l = try self.rel8(e_l);
        const r_start = try self.rel8(e_start);
        const r_end = try self.rel8(e_end);
        try self.emit(I{ .i3 = I3{ .op = .LIST_SECTION, .arg0 = r_l, .arg1 = r_start, .arg2 = r_end } });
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
        try self.emit(I{ .i3 = I3{ .op = .ARRAY_SLICE, .arg0 = r_a, .arg1 = r_beg, .arg2 = r_end } });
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
        try self.emit(I{ .i3 = I3{ .op = .LIST_SLICE, .arg0 = r_l, .arg1 = r_beg, .arg2 = r_end } });
        return self.n - 1;
    }

    pub fn setSlot(self: *@This(), arr: Node, idx: Node, x: Node) !Node {
        const e_arr = try self.ensureNear(arr);
        const e_idx = try self.ensureNear(idx);
        const e_x = try self.ensureNear(x);
        const r_arr = try self.rel8(e_arr);
        const r_idx = try self.rel8(e_idx);
        const r_x = try self.rel8(e_x);
        try self.emit(I{ .i3 = I3{ .op = .SET_SLOT, .arg0 = r_arr, .arg1 = r_idx, .arg2 = r_x } });
        return self.n - 1;
    }

    pub fn setField(self: *@This(), prod: Node, idx: Node, x: Node) !Node {
        const e_prod = try self.ensureNear(prod);
        const e_idx = try self.ensureNear(idx);
        const e_x = try self.ensureNear(x);
        const r_prod = try self.rel8(e_prod);
        const r_idx = try self.rel8(e_idx);
        const r_x = try self.rel8(e_x);
        try self.emit(I{ .i3 = I3{ .op = .SET_FIELD, .arg0 = r_prod, .arg1 = r_idx, .arg2 = r_x } });
        return self.n - 1;
    }

    /// bitArray emits a BITARRAY_LITERAL node evaluating to an
    /// Array[Bit, n] whose element i is bit i of `bits`. The payload packs
    /// the data under a sentinel 1 bit at position n, so n = 28 is
    /// representable only for the value 0 (the all-zero payload). Returns
    /// error.ValueTooWide when `bits` does not fit in n bits.
    pub fn bitArray(self: *@This(), n: u5, bits: u28) !Node {
        if (n > 28) return error.ValueTooWide;
        if (n == 28) {
            if (bits != 0) return error.ValueTooWide;
            try self.emit(I{ .i0 = I0{ .class = .BITARRAY_LITERAL, .payload = .{ .bitarray = 0 } } });
            return self.n - 1;
        }
        if (bits >> n != 0) return error.ValueTooWide;
        const payload: u28 = (@as(u28, 1) << n) | bits;
        try self.emit(I{ .i0 = I0{ .class = .BITARRAY_LITERAL, .payload = .{ .bitarray = payload } } });
        return self.n - 1;
    }

    /// sizeConst emits a SIZE_LITERAL node evaluating to `v` as a Size
    /// (Array[Bit, 32]): the payload zero-extends to 32 bits, low bits
    /// first.
    pub fn sizeConst(self: *@This(), v: u28) !Node {
        try self.emit(I{ .i0 = I0{ .class = .SIZE_LITERAL, .payload = .{ .size_literal = v } } });
        return self.n - 1;
    }

    /// indexConst emits a node evaluating to the constant integer `v` as
    /// an Array[Bit, 32]-style index (mycelium's usize). A value below
    /// 2^28 is a single SIZE_LITERAL; any value below 2^32 is the
    /// least-significant-first CONCAT chain of its 4-bit literals (up to
    /// eight concats). The constant rides in the literal payloads, so no
    /// instruction embeds a raw value immediate: every arg is a uniform
    /// relative node reference.
    pub fn indexConst(self: *@This(), v: u32) !Node {
        if (v < (1 << 28)) {
            return self.sizeConst(@intCast(v));
        }
        var nibs: [8]u4 = undefined;
        var n: usize = 0;
        var rest = v;
        while (rest != 0) : (n += 1) {
            nibs[n] = @truncate(rest);
            rest >>= 4;
        }
        var acc = try self.bitArray(4, nibs[0]);
        for (1..n) |k| {
            acc = try self.concat(acc, try self.bitArray(4, nibs[k]));
        }
        return acc;
    }

    /// which returns the index of the active case of a Sum value: the
    /// tag bits read as a B32 (Array[Bit, 32]) value.
    pub fn which(self: *@This(), x: Node) !Node {
        const r_x = try self.rel24(x);
        try self.emit(I{ .i1 = I1{ .op = .WHICH, .arg0 = r_x } });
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
        try self.emit(I{ .i3 = I3{ .op = .MAKE_SUM, .arg0 = r_ty, .arg1 = r_idx, .arg2 = r_payload } });
        return self.n - 1;
    }

    /// flush serializes the program into a byte blob (the `AnyValue` data
    /// bytes followed by the 4-byte instruction slots) and posts it,
    /// returning the content-addressed AnyProg. The blob is allocated from
    /// the builder's arena, so it lives until `deinit`.
    pub fn flush(self: *@This(), io: std.Io, s: myc.WO, prog_data: myc.AnyValue) !myc.AnyProg {
        const av_size = myc.ANY_VALUE_BYTES;
        const n: usize = self.n;
        const total = av_size + n * @sizeOf(u32);
        const buf = try self.arena.allocator().alloc(u8, total);
        @memcpy(buf[0..av_size], std.mem.asBytes(&prog_data)[0..av_size]);
        @memcpy(buf[av_size..total], std.mem.sliceAsBytes(self.buf[0..n]));
        const values = @import("values.zig");
        const sk = try values.AnyProg.progStoreKey(@intCast(n), io, s);
        const ref_cid = try s.post(io, sk, buf);
        return myc.AnyProg{
            .ref = .{ .cid = ref_cid },
            .len = @intCast(n),
            .has_data = true,
        };
    }
};

test "bitArrayLen and bitArrayData decode sentinel-packed literals" {
    // payload = (1 << n) | data: the first (most significant) 1 bit gives n.
    try std.testing.expectEqual(@as(u5, 4), bitArrayLen(1 << 4 | 0b1011));
    try std.testing.expectEqual(@as(u28, 0b1011), bitArrayData(1 << 4 | 0b1011));
    // the all-zero payload encodes Array[Bit, 28] holding 0
    try std.testing.expectEqual(@as(u5, 28), bitArrayLen(0));
    try std.testing.expectEqual(@as(u28, 0), bitArrayData(0));
    // only the sentinel bit: an empty Array[Bit, 0]
    try std.testing.expectEqual(@as(u5, 0), bitArrayLen(1));
    try std.testing.expectEqual(@as(u28, 0), bitArrayData(1));
}

test "bitArray builder rejects values wider than n" {
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = Builder.init(fba.allocator());
    defer b.deinit();
    try std.testing.expectError(error.ValueTooWide, b.bitArray(2, 0b100));
    _ = try b.bitArray(4, 0b1011);
    // n = 28 is representable only for the value 0.
    try std.testing.expectError(error.ValueTooWide, b.bitArray(28, 1));
    _ = try b.bitArray(28, 0);
    const ins28 = try b.at(1);
    try std.testing.expectEqual(@as(u28, 0), ins28.i0.payload.bitarray);
    try std.testing.expectEqual(@as(u5, 28), bitArrayLen(ins28.i0.payload.bitarray));
}

test "sizeConst encodes the payload verbatim" {
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = Builder.init(fba.allocator());
    defer b.deinit();
    const n = try b.sizeConst(0xABCDEF);
    const ins = try b.at(n);
    try std.testing.expect(ins == .i0);
    try std.testing.expectEqual(I0.Class.SIZE_LITERAL, ins.i0.class);
    try std.testing.expectEqual(@as(u28, 0xABCDEF), ins.i0.payload.size_literal);
}

test "indexConst emits a single size literal below 2^28" {
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = Builder.init(fba.allocator());
    defer b.deinit();
    const n = try b.indexConst(0x1234);
    const ins = try b.at(n);
    try std.testing.expect(ins == .i0);
    try std.testing.expectEqual(I0.Class.SIZE_LITERAL, ins.i0.class);
    try std.testing.expectEqual(@as(u28, 0x1234), ins.i0.payload.size_literal);
}

test "indexConst concats 4-bit literals least-significant-first for 28-bit+ values" {
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = Builder.init(fba.allocator());
    defer b.deinit();
    const n = try b.indexConst(0x12345678);
    const ins = try b.at(n);
    // concat chain of the nibbles 8,7,6,5,4,3,2,1, least-significant-first.
    try std.testing.expect(ins == .i2);
    try std.testing.expect(ins.i2.op == .CONCAT);
    // arg0 is the accumulated chain (still a CONCAT); arg1 is the top nibble.
    const hi = try b.at(n - 1 - ins.i2.arg1);
    try std.testing.expect(hi == .i0);
    try std.testing.expectEqual(I0.Class.BITARRAY_LITERAL, hi.i0.class);
    try std.testing.expectEqual(@as(u28, 1), bitArrayData(hi.i0.payload.bitarray));
}
