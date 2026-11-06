//! accelerators.zig provides native implementations for canonical mycelium
//! procs.
//!
//! An accelerator is identified by its *proc*: a Proc whose program blob is
//! bit-equal to the accelerator's canonical program is compiled to the
//! accelerator's native state-transition function instead of being lowered
//! and interpreted. Accelerator contract:
//!
//!  * identity: an accelerator is fingerprinted by its canonical proc, the
//!    program blob plus its declared input descriptor (the output follows
//!    from the program and its input);
//!  * procs only: accelerators replace Procs, never Lazys;
//!  * equivalence: for every input the native function produces exactly the
//!    value the canonical program would. Accelerators are pure, so they never
//!    suspend or touch IO.
//!
//! Accelerators are per-domain: `install` builds the canonical programs and
//! registers them with the Translator that the Domain owns, so two domains
//! never share accelerator state.
const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");

const vm = @import("vm.zig");
const bc = @import("bytecode.zig");
const Pool = @import("Pool.zig");
const Translator = @import("Translator.zig");

const VM = vm.VM;
const STF = vm.STF;
const Cost = vm.Cost;
const Builder = myc.Builder;
const CNode = Builder.Node;

/// accel_buffer_size bounds an accelerator's instruction buffer plus its
/// serialized blob; the full adder is the largest program and fits well
/// within it.
const accel_buffer_size = 32 * 1024;

/// Bit is a leaf bit. Bit2 is a proc's input shape for the bit operations;
/// AddIn is the shape for add32. They are public so callers and tests can
/// build typed Proc values naming the canonical programs.
pub const Bit = myc.Bit;
pub const Bit2 = myc.Product(&.{ myc.Bit, myc.Bit });
pub const AddIn = myc.Product(&.{ u32, u32 });

/// Kind names each accelerator, in the order of Set.entries.
pub const Kind = enum { xor, orr, aand, add32 };

/// Accels declares the canonical accelerator procs: each namespace carries the
/// value types, the declared Proc type, the canonical program builder, and the
/// native function. `build` writes the exact program blob the VM accelerates,
/// so program producers (spore's codegen, tests, any emitter) can produce
/// accelerated programs without duplicating the construction. The VM's
/// fingerprint is the produced proc: its program bytes plus its declared input
/// (`In`).
pub const Accels = struct {
    pub const xor = struct {
        pub const kind: Kind = .xor;
        pub const In = Bit2;
        pub const Out = Bit;
        pub const ProcType = myc.Proc(In, Out);
        pub fn build(io: std.Io, wo: stores.WO) !myc.AnyProg {
            return buildBitOp(io, wo, 0b0110);
        }
        pub const native: *const fn (In) Out = xorFn;
    };

    pub const orr = struct {
        pub const kind: Kind = .orr;
        pub const In = Bit2;
        pub const Out = Bit;
        pub const ProcType = myc.Proc(In, Out);
        pub fn build(io: std.Io, wo: stores.WO) !myc.AnyProg {
            return buildBitOp(io, wo, 0b1110);
        }
        pub const native: *const fn (In) Out = orrFn;
    };

    pub const aand = struct {
        pub const kind: Kind = .aand;
        pub const In = Bit2;
        pub const Out = Bit;
        pub const ProcType = myc.Proc(In, Out);
        pub fn build(io: std.Io, wo: stores.WO) !myc.AnyProg {
            return buildBitOp(io, wo, 0b1000);
        }
        pub const native: *const fn (In) Out = aandFn;
    };

    pub const add32 = struct {
        pub const kind: Kind = .add32;
        pub const In = AddIn;
        pub const Out = u32;
        pub const ProcType = myc.Proc(In, Out);
        pub fn build(io: std.Io, wo: stores.WO) !myc.AnyProg {
            return buildFullAdder(io, wo);
        }
        pub const native: *const fn (In) Out = add32Fn;
    };
};

/// Accel is one canonical proc together with the native function that
/// implements it.
pub const Accel = struct {
    kind: Kind,
    /// prog is the canonical program blob; its content cid fingerprints the
    /// proc together with `in`.
    prog: myc.AnyProg,
    /// in and out are the proc's declared type descriptors.
    in: myc.AnyType,
    out: myc.AnyType,
    /// stf is the native state-transition function for this accelerator.
    stf: *const STF,
    cost: Cost,
};

/// Set is a domain-independent fingerprint table: the canonical programs and
/// native functions. `wo` selects where the canonical program blobs are
/// written. `stores.Null.wo()` fingerprints only (what install uses); a real
/// store materializes the blobs so the same programs can also be interpreted
/// (tests use this to compare native and interpreted runs).
pub const Set = struct {
    entries: [4]Accel,

    pub fn build(io: std.Io, wo: stores.WO) !Set {
        return .{ .entries = .{
            try entry(Accels.xor, io, wo),
            try entry(Accels.orr, io, wo),
            try entry(Accels.aand, io, wo),
            try entry(Accels.add32, io, wo),
        } };
    }

    /// entry materializes one accelerator declaration: its canonical program
    /// and its proc's declared type descriptors.
    fn entry(comptime A: type, io: std.Io, wo: stores.WO) !Accel {
        const proc_ty = try A.ProcType.syncMType(io, wo);
        return .{
            .kind = A.kind,
            .prog = try A.build(io, wo),
            .in = proc_ty.proc.in,
            .out = proc_ty.proc.out,
            .stf = &Native(A.In, A.Out, A.native).stf,
            .cost = .{ .steps = 1 },
        };
    }

    pub fn get(self: *const Set, kind: Kind) *const Accel {
        const acc = &self.entries[@backingInt(kind)];
        std.debug.assert(acc.kind == kind);
        return acc;
    }
};

/// install builds the canonical program fingerprints and registers each with
/// `tr`. It runs once per Domain, before any compile.
pub fn install(io: std.Io, tr: *Translator) !void {
    const set = try Set.build(io, stores.Null.wo());
    for (&set.entries) |*acc| {
        try tr.installAccel(
            .{ .prog = acc.prog.ref.cid, .in = acc.in.ref.cid, .out = acc.out.ref.cid },
            .{
                .stf = acc.stf,
                .userdata = @ptrCast(&native_userdata),
                .cost = acc.cost,
            },
        );
    }
}

/// native_userdata is a stable address for accelerators that need no
/// per-instance state: their behavior is fixed at comptime.
const native_userdata: u8 = 0;

/// Native builds the STF that replaces a canonical proc. A proc's frame input
/// is the single word at next.base, and it is the top of the stack when the
/// STF is entered (setApply pushes it; apply pops the proc handle above it).
/// The STF consumes that word -- releasing its pool reference -- and pushes
/// the result in its place, which is exactly Func.finish's normalization for
/// a proc.
fn Native(comptime In: type, comptime Out: type, comptime f: *const fn (In) Out) type {
    return struct {
        fn run(v: *VM, userdata: *const anyopaque) anyerror!void {
            _ = userdata;
            const raw = try v.pop();
            const input: In = if (comptime vm.isInterned(In))
                try v.values.getT(In, raw)
            else
                vm.convertFromWord(In, raw);
            if (comptime vm.isInterned(In)) bc.dropRaw(v, inPoolCode(In), raw);
            try v.pushT(Out, f(input));
        }
        const stf: STF = run;
    };
}

/// inPoolCode maps an accelerator input type to its pool code. Accelerator
/// inputs are Products (Bit2, AddIn), for which bytecode.codeFor's mapping
/// reduces to the word rule: inline at or below one word, MISC above it.
fn inPoolCode(comptime In: type) Pool.Code {
    return if (@bitSizeOf(In) <= vm.WORD_BITS) .NO_POOL else .MISC;
}

fn xorFn(x: Bit2) Bit {
    return x.data.@"0" != x.data.@"1";
}

fn orrFn(x: Bit2) Bit {
    return x.data.@"0" or x.data.@"1";
}

fn aandFn(x: Bit2) Bit {
    return x.data.@"0" and x.data.@"1";
}

/// add32Fn is the wrapping 32-bit add the full-adder program computes.
fn add32Fn(x: AddIn) u32 {
    return x.data.@"0" +% x.data.@"1";
}

/// arr1 wraps a lone Bit as an Array[Bit, 1] (same bits, retyped by CAST).
/// CONCAT accepts only Products and same-element Arrays, so single bits must
/// be widened before they can be joined. The type operand is the Array[Bit,1]
/// descriptor carried by DATA's last field.
fn arr1(b: *Builder, desc: CNode, bit: CNode) !CNode {
    return b.cast(desc, bit);
}

/// buildBitOp builds the Proc[Product[Bit, Bit], Bit] program for a
/// single-bit truth table. DATA holds the table, an Array[Bit, 4] indexed by
/// (a + 2*b), and the Array[Bit,1] descriptor for arr1; the body is
/// MUX(field 0, selector).
fn buildBitOp(io: std.Io, wo: stores.WO, table: u4) !myc.AnyProg {
    var buf: [accel_buffer_size]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = Builder.init(fba.allocator());
    defer b.deinit();

    const in = try b.input(); // Product[Bit, Bit]
    const a = try b.field(in, try b.zero());
    const b_bit = try b.field(in, try b.one());
    const data = try b.data();
    const desc1 = try b.field(data, try b.sizeConst(1)); // field 1: Array[Bit,1] descriptor
    // sel = a + 2*b, LSB-first: concat(a, b) as an Array[Bit, 2].
    const sel = try b.concat(try arr1(&b, desc1, a), try arr1(&b, desc1, b_bit));
    _ = try b.mux(try b.field(data, try b.zero()), sel);

    const bit_at = try myc.AnyType.init(myc.BitType, io, wo, .{});
    const arr1_at = try myc.AnyType.init(myc.ArrayType, io, wo, .{ .elem = bit_at, .len = 1 });
    const DataT = myc.Product(&.{ myc.Array(myc.Bit, 4), myc.AnyType });
    const v: DataT = .{ .data = .{ .@"0" = table, .@"1" = arr1_at } };
    b.setData(try myc.AnyValue.init(DataT, io, wo, v));
    return b.flush(io, wo);
}

/// buildFullAdder builds the Proc[Product[Array[Bit,32],Array[Bit,32]],
/// Array[Bit,32]] full-adder program: DATA holds the 1-bit sum and 1-bit
/// carry look-up tables (each Array[Bit,8], indexed by (cin, bi, ai)). The
/// body ripples a carry across all 32 bits, pulling each bit via SLOT with a
/// constant index, and MUX-selecting sum/carry from the tables.
///
/// This construction is the fingerprint spore's `#add` lowering emits, so it
/// must stay byte-identical to what codegen produces (spore carries a
/// temporary copy until it can import this function).
fn buildFullAdder(io_arg: std.Io, wo: stores.WO) !myc.AnyProg {
    @setEvalBranchQuota(10_000_000);
    var buf: [accel_buffer_size]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = Builder.init(fba.allocator());
    defer b.deinit();

    const in = try b.input(); // Product[Array[Bit,32], Array[Bit,32]]

    // The two 32-bit inputs.
    const a = try b.identity(try b.field(in, try b.zero()));
    const a2 = try b.identity(try b.field(in, try b.one()));

    var carry = try b.identity(try b.zero()); // carry-in, starts at 0

    var result_node: ?CNode = null; // CONCAT chain of sum bits, LSB-first
    var i: usize = 0;
    while (i < 32) : (i += 1) {
        // Keep frequently-referenced values within the short rel-offset range.
        const aN = try b.identity(a);
        const bN = try b.identity(a2);
        const dN = try b.data();
        const zN = try b.zero();
        const oN = try b.one();
        const cN = try b.identity(carry);

        const sumTable = try b.field(dN, zN); // field 0
        const carryTable = try b.field(dN, oN); // field 1
        const desc1 = try b.field(dN, try b.sizeConst(2)); // field 2: Array[Bit,1] descriptor

        // Constant 32-bit Size index for this bit's SLOT.
        const idx = try b.sizeConst(@intCast(i));

        const ai = try arr1(&b, desc1, try b.slot(aN, idx));
        const bi = try arr1(&b, desc1, try b.slot(bN, idx));

        // sel = (ai + 2*bi + 4*cin), LSB-first: concat(ai, bi, cin).
        const ci = try b.concat(ai, bi);
        const sel = try b.concat(ci, try arr1(&b, desc1, cN));

        const sumI = try b.mux(sumTable, sel);
        const carryI = try b.mux(carryTable, sel);

        const sum1 = try arr1(&b, desc1, sumI);
        result_node = if (result_node) |r| try b.concat(r, sum1) else sum1;
        carry = carryI;
    }

    b.setData(try fullAdderData(io_arg, wo));
    return b.flush(io_arg, wo);
}

const FullAdderData = myc.Product(&.{ myc.Array(myc.Bit, 8), myc.Array(myc.Bit, 8), myc.AnyType });

// sum[ai + 2bi + 4cin] = ai xor bi xor cin ; carry[ai+2bi+4cin] = majority.
// The last field is the Array[Bit,1] descriptor the arr1 CASTs name.
fn fullAdderData(io_arg: std.Io, wo: stores.WO) !myc.AnyValue {
    const bit_at = try myc.AnyType.init(myc.BitType, io_arg, wo, .{});
    const arr1_at = try myc.AnyType.init(myc.ArrayType, io_arg, wo, .{ .elem = bit_at, .len = 1 });
    const v: FullAdderData = .{
        .data = .{
            .@"0" = 0b1001_0110, // sum table
            .@"1" = 0b1110_1000, // carry table
            .@"2" = arr1_at,
        },
    };
    return myc.AnyValue.init(FullAdderData, io_arg, wo, v);
}
