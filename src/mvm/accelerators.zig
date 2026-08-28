const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const vm = @import("vm.zig");

const Node = myc.ProgBuilder.Node;

/// comptimeBuilder is the fixed-size builder used to construct accelerator
/// programs at comptime. A large comptime array is expensive to mutate, so
/// this is far smaller than the runtime max-size ProgBuilder.
const Builder = myc.Builder(4096);
const CNode = Builder.Node;

// io is never used: accelerator programs are built at comptime against
// `stores.Null`, which ignores the io. (undefined matches the established
// comptimeInit pattern; std.testing.io is unavailable outside test builds.)
const io: std.Io = undefined;

/// AccelFn is the native Zig implementation backing an accelerator. It takes
/// the caller's argument as the VM's internal Value representation and
/// returns the result as a Value.
pub const AccelFn = *const fn (vm: *vm.VM, arg: vm.Value) anyerror!vm.Value;

/// Accel pairs a mycelium program with the native Zig function that
/// accelerates it. The program's `myc.AnyProg` *is* the accelerator's
/// identity: an apply/eval is accelerated when the called program is
/// bit-equal to `prog`. Accelerators are purely a VM concept and are not part
/// of the mycelium API.
pub const Accel = struct {
    prog: myc.AnyProg,
    f: AccelFn,
};

const BIT_TY = myc.AnyType.comptimeInit(myc.Bit);
const B32_TY = myc.AnyType.comptimeInit(myc.Array(myc.Bit, 32));

/// buildBitOp builds the Proc[Product[Bit,Bit], Bit] program for a single-bit
/// truth table. The DATA is exactly the table, an Array[Bit, 4]; the body is
/// just MUX(DATA, INPUT) — the input Product[Bit,Bit] is equivalent to
/// Array[Bit,2], the MUX selector.
fn buildBitOp(comptime table: u4) myc.AnyProg {
    var b = Builder.init(undefined);
    defer b.deinit();
    const in = try b.input();
    const data = try b.data();
    _ = try b.mux(data, in);

    const DataT = myc.Array(myc.Bit, 4);
    const data_av = myc.AnyValue.init(DataT, io, stores.Null.wo(), table) catch unreachable;
    return b.flush(io, stores.Null.wo(), data_av) catch unreachable;
}

fn binBit(f: *const fn (u1, u1) u1) AccelFn {
    return struct {
        fn run(v: *vm.VM, arg: vm.Value) anyerror!vm.Value {
            const a: u1 = @truncate(arg.data[0] & 1);
            const b: u1 = @truncate((arg.data[0] >> 1) & 1);
            const buf = try v.alloc().alloc(u8, 1);
            buf[0] = f(a, b);
            return vm.Value{ ._type = BIT_TY, .data = buf };
        }
    }.run;
}

/// arbitraryBit builds a node for an n-bit constant `v` (at least `bits` bits)
/// as a single bit value, used as a SLOT/FIELD index. The lowest bit is the
/// LSB of the value; higher bits are CONCATed on, so the node's bytes are the
/// little-endian representation of `v`.
/// buildBytes builds a node for the value `v` as `bits` constant bits, used as
/// a SLOT/FIELD index. The lowest bit is the LSB of `v`; higher bits are
/// CONCATed on, so the node's bytes are the little-endian representation of
/// `v`. `z`/`o` are ZERO/ONE node references.
fn buildBytes(b: *Builder, z: CNode, o: CNode, v: u64, bits: u6) !CNode {
    var result = if ((v & 1) != 0) o else z;
    var k: u6 = 1;
    while (k < bits) : (k += 1) {
        const bit = if (((v >> k) & 1) != 0) o else z;
        result = try b.concat(result, bit);
    }
    return result;
}

/// buildFullAdder builds the Proc[Product[Array[Bit,32],Array[Bit,32]], Array[Bit,32]]
/// full-adder program. DATA holds the 1-bit sum and 1-bit carry look-up tables
/// (each Array[Bit,8], indexed by (cin, bi, ai)). The body ripples a carry
/// across all 32 bits, pulling each bit via SLOT with a constant index, and
/// MUX-selecting sum/carry from the tables. It writes the program blob (and its
/// data blob) to `wo`, so a caller can materialize the adder in a real store at
/// runtime; comptime callers pass `stores.Null.wo()`, which hashes but discards.

pub fn buildFullAdder(io_arg: std.Io, wo: stores.WO) !myc.AnyProg {
    @setEvalBranchQuota(10_000_000);
    var b = Builder.init(undefined);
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

        // Constant index `i` for this bit's SLOT.
        const idx = try buildBytes(&b, zN, oN, i, 6);

        const ai = try b.slot(aN, idx);
        const bi = try b.slot(bN, idx);

        // sel = (ai + 2*bi + 4*cin), LSB-first: concat(ai, bi, cin).
        const ci = try b.concat(ai, bi);
        const sel = try b.concat(ci, cN);

        const sumI = try b.mux(sumTable, sel);
        const carryI = try b.mux(carryTable, sel);

        result_node = if (result_node) |r| try b.concat(r, sumI) else sumI;
        carry = carryI;
    }

    return b.flush(io_arg, wo, try fullAdderData(io_arg, wo));
}

const FullAdderData = myc.Product(&.{ myc.Array(myc.Bit, 8), myc.Array(myc.Bit, 8) });

// sum[ai + 2bi + 4cin] = ai xor bi xor cin ; carry[ai+2bi+4cin] = majority.
fn fullAdderData(io_arg: std.Io, wo: stores.WO) !myc.AnyValue {
    const v: FullAdderData = .{ .data = .{
        .@"0" = 0b1001_0110, // sum table
        .@"1" = 0b1110_1000, // carry table
    } };
    return myc.AnyValue.init(FullAdderData, io_arg, wo, v);
}

/// Native 32-bit unsigned wrapping add. Referenced unqualified only from
/// Accels, so the field `Accel.nativeAdd32`... it lives at file scope.
fn nativeAdd32(v: *vm.VM, arg: vm.Value) anyerror!vm.Value {
    const a = std.mem.readInt(u32, arg.data[0..4], .little);
    const bgo = std.mem.readInt(u32, arg.data[4..8], .little);
    const buf = try v.alloc().alloc(u8, 4);
    std.mem.writeInt(u32, buf[0..4], a +% bgo, .little);
    return vm.Value{ ._type = B32_TY, .data = buf };
}

/// Accels is a namespace of all accelerators, keyed by nothing other than
/// each accelerator's program (`myc.AnyProg`).
pub const Accels = struct {
    pub const xor = Accel{ .prog = buildBitOp(0b0110), .f = binBit(xorFn) };
    pub const orr = Accel{ .prog = buildBitOp(0b1110), .f = binBit(orrFn) };
    pub const aand = Accel{ .prog = buildBitOp(0b1000), .f = binBit(aandFn) };
    pub const add32 = Accel{ .prog = buildFullAdder(undefined, stores.Null.wo()) catch unreachable, .f = nativeAdd32 };

    fn xorFn(a: u1, b: u1) u1 {
        return a ^ b;
    }
    fn orrFn(a: u1, b: u1) u1 {
        return a | b;
    }
    fn aandFn(a: u1, b: u1) u1 {
        return a & b;
    }

    /// lookup returns the accelerator for `prog`, if any, by comparing the
    /// whole AnyProg for bit equality.
    pub fn lookup(prog: myc.AnyProg) ?Accel {
        const all = [_]Accel{ xor, orr, aand, add32 };
        for (all) |acc| {
            if (acc.prog == prog) return acc;
        }
        return null;
    }
};

test {
    _ = @import("accelerators_test.zig");
}