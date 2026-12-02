pub const I0 = packed struct(u30) {
    /// Class discriminates the payload union. The enum is non-exhaustive so a
    /// corrupt or hostile program blob (class 3) reads back as an unnamed
    /// value instead of tripping an enum safety check; consumers must reject
    /// unnamed values.
    pub const Class = enum(u2) {
        SPECIAL = 0,
        BITARRAY_LITERAL = 1,
        SIZE_LITERAL = 2,
        BUNDLE = 3,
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

    /// Bundle is still *experimental*
    /// Bundle is a grouping of nodes.
    /// Bundles start with a begin node, which has type Empty.
    /// Bundles end with an end node, which has the type of the Bundle as a whole.
    /// Bundles must have corresponding begin and ends which each have the same length,
    /// and are exactly len away from one another.
    pub const Bundle = packed struct(u28) {
        pub const Mode = enum(u1) {
            ARRAY = 0,
            PRODUCT = 1,
        };
        /// mode is how the Bundle will be assembled.
        /// It is basically answering "are the types different?"
        mode: Mode,
        is_end: bool,
        /// len is the number of nodes in the Bundle
        len: u26,
    };

    /// class discriminates the payload union
    class: Class,
    payload: packed union(u28) {
        special: Special,
        bitarray: u28,
        // size_literals are zero extended to a full 32 bits.
        // size_literal has the low number bits.
        size_literal: u28,
        bundle: Bundle,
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
        // 1 is retired: it was UNCRAFT, replaced by CAST.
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
        /// MAP_ENTER (arr: Array[T, n]) => T
        /// MAP_ENTER begins a map scope: it evaluates to the current element
        /// of arr and sets the map context of the nodes that consume it. A
        /// matching MAP_EXIT closes the scope. MAP_ENTER is only defined for
        /// Arrays: a List's length is a runtime value, so mapping one has no
        /// statically-known result length.
        MAP_ENTER,
        /// MAP_EXIT (x: U) => Array[U, n]
        /// MAP_EXIT closes the innermost map scope of its operand: the
        /// scope's nodes are evaluated once per element of the MAP_ENTER's
        /// Array[T, n], and MAP_EXIT evaluates to the Array[U, n] of their
        /// results. MAP_EXIT itself is outside the scope it closes.
        MAP_EXIT,
    },
    arg0: u24,
};

pub const I2 = packed struct(u30) {
    op: enum(u14) {
        /// CAST (t: T, value) => T
        /// CAST retypes `value` as T without changing its bits. The target
        /// type is resolved statically from arg0's descriptor; arg0 must name
        /// a type of the same bit width as the value.
        ///
        /// Types with no Refs may be repacked arbitrarily at equal width
        /// (Array[Bit,8] <-> Product[u4, u4]). A Ref cannot be retyped: it
        /// must stay at the same bit offset, and its element type must itself
        /// be cast-compatible, recursively, with one exception: an element
        /// may become Opaque (never the reverse). Opaque only ever exists
        /// behind a Ref, so a cast can never put an Opaque value on the
        /// stack.
        CAST = 0,
        /// EQ(a: T, b: T) => Bit
        /// evaluates to 1 if a and b are equal, else 0.
        EQ,
        /// MUX (table: Array[T, 2^n], sel: Array[Bit, n]) => T
        /// evaluates to table[sel]. The table is already evaluated.
        MUX,
        /// CONCAT merges two values, the result is always the bitwise concatenation.
        /// CONCAT only operates on Products, and Arrays of the same type.
        /// to get a unit product or array, use CAST.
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

        /// COND(gate, x) => x | gate
        COND,
        /// COND_NOT(gate, x) evaluates to x | !gate
        COND_NOT,

        /// LIST_SLOT (l: List[T], slot: u32) => T
        LIST_SLOT,
        /// LIST_APPEND (l: List[T], x: T) => List[T]
        LIST_APPEND,
        /// unite(a: T, b: T) => T , with conditions removed.
        /// panics unless exactly one of a, b is defined.
        UNITE,
        /// UNWRAP (static R: Type, x: AnyValue | AnyType) => R
        /// checks an Any-family cell and evaluates to the content it holds,
        /// loaded from the store. The output type is exactly the type arg0
        /// denotes, the same rule as CAST; the cell's kind only selects the
        /// runtime check:
        ///
        ///   x : AnyValue -> arg0 denotes T, requires x._type == AnyType(T),
        ///       evaluates to the value of type T.
        ///   x : AnyType  -> arg0 denotes desc(T), requires x.type2 ==
        ///       T.mtype(), evaluates to T's type descriptor.
        ///
        /// A mismatch panics at runtime. Future Any-family kinds extend the
        /// same dispatch.
        UNWRAP,
        // Retired: was ANYTYPE_UNWRAP, folded into UNWRAP.
        /// MAKE_ANYTYPE (refT: Ref[T], t2: Type2) => AnyType
        /// assembles the AnyType format from its parts: a Ref to the type
        /// descriptor and the Type2 code. No store access.
        MAKE_ANYTYPE,
        /// BRACE_APPLY (proc: Proc[In, Out], input: In) => Sum[Out, AnyValue]
        /// BRACE_APPLY is APPLY with a panic boundary: a PANIC raised while
        /// the callee runs (at any depth, including after suspending on IO)
        /// evaluates to case 1 of the Sum, carrying the panic payload; a
        /// normal return evaluates to case 0 with the callee's result.
        BRACE_APPLY,
        /// CAST_DYN (static T: Type, value) => T
        /// CAST_DYN reinterprets `value`'s bits as T and then `check`s the
        /// result against T. Unlike CAST it imposes no static ref-layout
        /// requirement: any Ref may be retyped, including Ref[Opaque] to
        /// Ref[T] and casts whose Refs move offsets. The runtime check is
        /// the only gate: if a Ref's blob does not re-post to its CID under
        /// the target type, the machine faults (catchable by an enclosing
        /// BRACE_APPLY). A cast whose target contains no Refs always passes.
        CAST_DYN,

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
        /// make_sum (static T: Type2.Sum, static idx: B32, payload: elem(T, idx)) => T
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
