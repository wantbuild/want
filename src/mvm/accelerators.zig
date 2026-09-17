const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const vm = @import("vm_typechecker.zig");

const Node = myc.Builder.Node;

/// Builder is the non-generic program builder; accelerator programs are small,
/// so each is assembled into a stack-backed FixedBufferAllocator rather than a
/// heap allocation.
const Builder = myc.Builder;

/// accel_buffer_size bounds an accelerator's instruction buffer plus its
/// serialized blob; the full adder is the largest program and fits well within
/// it.
const accel_buffer_size = 32 * 1024;
const CNode = Builder.Node;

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

/// buildBitOp builds the Proc[Product[Bit,Bit], Bit] program for a single-bit
/// truth table. The DATA is exactly the table, an Array[Bit, 4]; the body is
/// just MUX(DATA, INPUT) — the input Product[Bit,Bit] is equivalent to
/// Array[Bit,2], the MUX selector.
fn buildBitOp(io: std.Io, wo: stores.WO, table: u4) !myc.AnyProg {
    var buf: [accel_buffer_size]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = Builder.init(fba.allocator());
    defer b.deinit();
    const in = try b.input();
    const data = try b.data();
    _ = try b.mux(data, in);

    const DataT = myc.Array(myc.Bit, 4);
    const data_av = try myc.AnyValue.init(DataT, io, wo, table);
    return b.flush(io, wo, data_av);
}

fn binBit(comptime f: *const fn (u1, u1) u1) AccelFn {
    return struct {
        fn run(v: *vm.VM, arg: vm.Value) anyerror!vm.Value {
            const a: u1 = @truncate(arg.data[0] & 1);
            const b: u1 = @truncate((arg.data[0] >> 1) & 1);
            const buf = try v.alloc().alloc(u8, 1);
            buf[0] = f(a, b);
            return vm.Value{ ._type = .{ .bit = .{} }, .data = buf };
        }
    }.run;
}

fn xorFn(a: u1, b: u1) u1 {
    return a ^ b;
}
fn orrFn(a: u1, b: u1) u1 {
    return a | b;
}
fn aandFn(a: u1, b: u1) u1 {
    return a & b;
}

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
    const v: FullAdderData = .{
        .data = .{
            .@"0" = 0b1001_0110, // sum table
            .@"1" = 0b1110_1000, // carry table
        },
    };
    return myc.AnyValue.init(FullAdderData, io_arg, wo, v);
}

/// Native 32-bit unsigned wrapping add. Referenced unqualified only from
/// Accels, so the field `Accel.nativeAdd32`... it lives at file scope.
fn nativeAdd32(v: *vm.VM, arg: vm.Value) anyerror!vm.Value {
    const a = std.mem.readInt(u32, arg.data[0..4], .little);
    const bgo = std.mem.readInt(u32, arg.data[4..8], .little);
    const buf = try v.alloc().alloc(u8, 4);
    std.mem.writeInt(u32, buf[0..4], a +% bgo, .little);
    return vm.Value{ ._type = try Accels.b32Type(), .data = buf };
}

/// Accels is a namespace of all accelerators, keyed by nothing other than
/// each accelerator's program (`myc.AnyProg`).
///
/// The accelerator fingerprints are built lazily at runtime on first use,
/// rather than at comptime: the post-refactor mycelium type model is runtime
/// (dyn.Type), so the `AnyProg` blobs cannot be constructed with comptime-only
/// stores. Building against `stores.Null` (which hashes content but discards
/// it) at runtime yields the exact same content-addressed `AnyProg` a real
/// store would. The cached state below is not thread-safe; the VM is used
/// single-threaded today.
pub const Accels = struct {
    var built: bool = false;
    var xor_prog: myc.AnyProg = undefined;
    var orr_prog: myc.AnyProg = undefined;
    var aand_prog: myc.AnyProg = undefined;
    var add32_prog: myc.AnyProg = undefined;
    var b32_ty: myc.DynType = undefined;

    fn ensureBuilt() !void {
        if (built) return;
        const wo = stores.Null.wo();
        xor_prog = try buildBitOp(undefined, wo, 0b0110);
        orr_prog = try buildBitOp(undefined, wo, 0b1110);
        aand_prog = try buildBitOp(undefined, wo, 0b1000);
        add32_prog = try buildFullAdder(undefined, wo);

        // The Array[Bit, 32] result type: element is the Bit type descriptor,
        // content-identical to what `AnyValue.init(Array(Bit, 32), ...)`
        // produces, so accelerated results compare equal to interpreted ones.
        const bit_at = try myc.AnyType.init(myc.BitType, undefined, wo, .{});
        b32_ty = .{ .array = .{ .elem = bit_at, .len = 32 } };
        built = true;
    }

    pub fn xor() !Accel {
        try ensureBuilt();
        return .{ .prog = xor_prog, .f = binBit(xorFn) };
    }
    pub fn orr() !Accel {
        try ensureBuilt();
        return .{ .prog = orr_prog, .f = binBit(orrFn) };
    }
    pub fn aand() !Accel {
        try ensureBuilt();
        return .{ .prog = aand_prog, .f = binBit(aandFn) };
    }
    pub fn add32() !Accel {
        try ensureBuilt();
        return .{ .prog = add32_prog, .f = nativeAdd32 };
    }
    pub fn b32Type() !myc.DynType {
        try ensureBuilt();
        return b32_ty;
    }

    /// lookup returns the accelerator for `prog`, if any, by comparing the
    /// whole AnyProg for bit equality. The fingerprints are built on first
    /// call.
    pub fn lookup(prog: myc.AnyProg) !?Accel {
        try ensureBuilt();
        const all = [_]Accel{
            .{ .prog = xor_prog, .f = binBit(xorFn) },
            .{ .prog = orr_prog, .f = binBit(orrFn) },
            .{ .prog = aand_prog, .f = binBit(aandFn) },
            .{ .prog = add32_prog, .f = nativeAdd32 },
        };
        for (all) |acc| {
            if (acc.prog == prog) return acc;
        }
        return null;
    }
};

test {
    _ = @import("accelerators_test.zig");
}
