//! full_adder builds the `#add` accelerator's program blob.
//!
//! This is a temporary copy of mvm.accelerators.buildFullAdder: the mvm
//! accelerators module has not been ported to the new VM yet, but codegen
//! needs the adder's program blob to emit an `#add`. The copied construction
//! only uses myc.Builder, so it works against the new VM. Delete this file and
//! go back to `mvm.accelerators.buildFullAdder` once accelerators are ported.
const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");

const Builder = myc.Builder;
const CNode = Builder.Node;

/// accel_buffer_size bounds the instruction buffer plus its serialized blob;
/// the full adder is the largest program and fits well within it.
const accel_buffer_size = 32 * 1024;

/// arr1 wraps a lone Bit as an Array[Bit, 1] (same bits, retyped by CRAFT).
/// The new analyzer's CONCAT accepts only Products and same-element Arrays, so
/// single bits must be widened before they can be concatenated. The type
/// operand is the Array[Bit,1] descriptor carried by DATA's last field.
fn arr1(b: *Builder, desc: CNode, bit: CNode) !CNode {
    return b.craft(desc, bit);
}

/// buildFullAdder builds the Proc[Product[Array[Bit,32],Array[Bit,32]], Array[Bit,32]]
/// full-adder program. DATA holds the 1-bit sum and 1-bit carry look-up tables
/// (each Array[Bit,8], indexed by (cin, bi, ai)). The body ripples a carry
/// across all 32 bits, pulling each bit via SLOT with a constant index, and
/// MUX-selecting sum/carry from the tables. It writes the program blob (and its
/// data blob) to `wo`.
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
// The last field is the Array[Bit,1] descriptor the arr1 CRAFTs name.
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
