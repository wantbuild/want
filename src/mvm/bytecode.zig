const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");

const vmmod = @import("vm.zig");
const VM = vmmod.VM;
const STF = vmmod.STF;
const Pool = @import("Pool.zig");

pub const OpCode = enum(u8) {
    /// evaluates to a u32 on the stack
    /// can be used for any value with bitlength <= 32
    imm32,

    /// (ref: Ref[T]) => T
    /// params: pool_code, bitlen
    /// pops the ref, reads T's bits from the store, and pushes the value in
    /// the pool `pool_code` names (NO_POOL for values that fit in a word).
    /// `bitlen` is T's bit width.
    load,

    /// (x: T) => Ref[T]
    /// params: typeidx
    /// posts x to the store and pushes a Ref[T]; typeidx indexes the
    /// Func's type table (see Func.types), which holds T's AnyType.
    post,
    /// post_run(x: Array[T, n]) => Ref[Run[T]]
    /// params: typeidx
    /// posts x's packed element bits keyed by Run[T]'s descriptor (0 when T
    /// carries no refs) and pushes the Ref. typeidx indexes the Func's type
    /// table and names the Array[T, n] operand type.
    post_run,
    /// (sum) => Array[Bit, 32]
    /// params: max_bits, tag_bits
    /// pushes the active tag of a sum as a B32.
    which,

    /// params: pool_code, result_code, span
    /// pops one value from stack, and pushes the selected bytes
    /// from within that value. pool_code names the operand's
    /// representation; result_code names the representation the selected
    /// bytes are pushed in (only used when the selection is wider than a
    /// word). span is in bytes.
    pick_bytes,
    /// params: pool_code, result_code, span
    /// same as PICK_BYTES except the span is in bits,
    /// this may be slower, and the translator should prefer to emit PICK_BYTES where possible.
    pick_bits,
    /// params: left_code, left_bits, right_code, right_bits
    /// pops 2 (left, right).  left is deeper, right is on top.
    /// pushes the bitwise concatenation of left and right.
    /// if the bitlength of left and right is larger than 32 then this will
    /// result in a new entry in the misc pool.
    bitconcat,

    /// params: delta
    /// adjusts the program counter by delta, instead of incrementing by 1.
    jump,
    /// params: delta
    /// (a, b) =>
    /// pop 2 values from the stack, if they are equal
    /// then the instruction becomes jump(delta)
    /// otherwise proceed normally.
    branch_eq,
    apply,
    /// (port: Port[In, Out], x: In) => Out
    /// params: motor_bits, sensor_bits
    /// suspends the VM waiting for the host to serve the port (see
    /// VM.serveIOTyped with a matching Motor/Sensor width). The port token
    /// moves to io_state.wait_on; the request stays on the stack for the
    /// host to pop, and serveIOTyped replaces it with the response.
    ask,

    /// pushes the program's data value: Func.data, represented as
    /// Func.data_code (NO_POOL when it fits in a word). The value bytes are
    /// already in the store, so no store access is needed.
    data,
    /// pushes a copy of the current frame's procedure input (Func.run moves
    /// the input into vm.inputs at entry). No params.
    copy_input,
    /// pushes the running function's own compiled handle (the current
    /// continuation's COMPILED_PROC ref), for SELF values.
    self,
    /// (x: AnyValue | AnyType) => Ref[T]
    /// params: operand, is_type
    /// checks the cell against the expected type and pushes the ref to its
    /// content. An AnyValue is checked against the full interned `typeidx`
    /// AnyType; an AnyType is checked against the `type2` code. A following
    /// `load` recovers the result value.
    unwrap,
    /// (refV: Ref[V], box: AnyType) => AnyValue
    /// assembles an AnyValue cell from a ref to the value and its AnyType box.
    /// The box supplies both the descriptor ref and the Type2, so no runtime
    /// unwrap is needed. No store access.
    make_anyvalue,

    /// params: tag_bitlen, field_bits, tag, value_code
    /// pops 1 value from the stack and creates a Sum with the tag'th field
    /// set to it. field_bits is the width of the sum's widest case (the tag's
    /// offset), value_code names the popped value's representation.
    mksum,
    /// pops 1 Proc value and compiles it in the context of Proc[in, out],
    /// pushing a compiled handle (a COMPILED_PROC pool entry) that `apply`
    /// consumes.
    /// params: in_typeidx, out_typeidx, which index the Func's type table.
    mkproc,
    /// mklazy
    /// pops 2 values from the stack,
    /// (Out, prog) => Lazy[Out]
    /// Needs a way to materialize type operands; not lowered yet.
    mklazy,
    /// (a: T, b: T) => Bit
    /// params: pool_code, bits
    /// pops 2 values of the same static type and pushes 1 when they are equal,
    /// 0 otherwise.
    eq,
    /// (array: Array[T, n], slot: Size) => T
    /// params: pool_code, result_code, elem_bits, len
    /// pops a runtime index, picks that element out of the array. This is
    /// MUX with a runtime selector; a static selector lowers to PICK_*.
    array_slot,
    /// (array: Array[T, n], slot: Size, x: T) => Array[T, n]
    /// params: pool_code, value_code, elem_bits, len
    /// pops x and a runtime index, and pushes a copy of the array with slot
    /// replaced by x.
    set_slot,
    /// set_slot_owned is SET_SLOT for an array the lowerer proved single-use:
    /// the array's pooled slot is mutated in place instead of copied.
    set_slot_owned,
    /// (product, static idx, x: T) => product
    /// params: pool_code, value_code, off, bits
    /// pops x and pushes a copy of the product with the field at bit offset
    /// `off` replaced by x. The index is a compile-time constant.
    set_field,
    /// set_field_owned is SET_FIELD for a product the lowerer proved
    /// single-use: the product's pooled slot is mutated in place.
    set_field_owned,
    /// (sum, static idx) => field
    /// params: typeidx, tag, tag_bits
    /// extracts the payload of case `tag` (the low bits of the sum). Errors
    /// with InactiveSumField when the runtime tag differs.
    field_sum,
    /// (list: List[T], slot: Size) => T
    /// params: result_code, elem_bits, inner_bits
    /// pops a runtime index and the list, and pushes element `slot`. elem_bits
    /// is T's width (byte-aligned); when T is itself a List, inner_bits is
    /// that list's element width.
    list_slot,
    /// (list: List[T], x: T) => List[T]
    /// params: value_code, elem_bits
    /// appends x to the list. If the list's refcount == 1 it is appended in
    /// place, otherwise CoW.
    list_append,
    /// (ls: Array[List[T], n]) => List[T]
    /// params: elem_bits, n
    /// concatenates n lists, each a {ref, len} cell.
    list_concat,
    /// (cell: {ref: Ref[Run[T]], len: B32}) => List[T]
    /// params: elem_bits
    /// internals a canonical list cell into a LIST pool entry.
    list_init,
    /// (list: List[T]) => {ref: Ref[Run[T]], len: B32}
    /// params: typeidx (the List[T] type)
    /// flushes the entry: posts its element bytes under the Run[T] key and
    /// pushes the canonical cell as raw bytes. The type index is needed for
    /// the store key, which is the element type descriptor's cid.
    list_cell,
    /// (arr: Array[T, n]) => (map state)
    /// params: array_typeidx, out_typeidx
    /// pops the input array and pushes the map state onto the VM's map stack.
    /// A MAP_ENTER/MAP_EXIT scope compiles to the
    /// map_next/body/map_collect loop that follows, so its elements are not
    /// unrolled into the instruction stream.
    map_init,
    /// (map state) => Array[U, n] | (loop continues)
    /// params: delta (the loop exit, patched by the lowerer)
    /// loop head: once the array is exhausted, pushes the mapped array, pops
    /// the map state, and jumps to the exit; otherwise falls through into the
    /// scope body.
    map_next,
    /// (map state, depth) => T
    /// params: depth
    /// pushes a copy of the current element of the map `depth` levels down
    /// the map stack (0 is the innermost running loop).
    map_current,
    /// (U) => (map state)
    /// params: back
    /// pops the scope body's result, accumulates it, and jumps back to the
    /// loop head by `back` (a negative delta).
    map_collect,
    /// (payload: AnyValue) => (faults)
    /// ends the computation, moving the payload to VM.fault and setting the
    /// status to FAULT. Nothing is pushed.
    panic,
    /// (proc: CompProc, input: In) => Sum[Out, AnyValue]
    /// params: out_code, out_bits, out_typeidx
    /// BRACE_APPLY is APPLY with a panic boundary: PANIC during the callee's
    /// run (at any depth, including after an IO suspension) is caught at the
    /// brace and evaluates to case 1 of the result Sum carrying the panic
    /// payload; a normal return is case 0 with the callee's result. out_*
    /// name the callee's declared output (case 0's type); out_typeidx indexes
    /// the Func's type table, for flushing a List result.
    brace_apply,

    /// (x: T) => T
    /// params: typeidx
    /// pops x's canonical bytes, runs mycelium check on it against the
    /// interned type T, and leaves it on the stack. A failed check fault the
    /// VM with the offending value as an AnyValue, so an enclosing
    /// BRACE_APPLY catches it like a PANIC.
    check,
    /// params: count
    /// pushes `count` frame-local slots, each a (initialized flag, value)
    /// pair of zero words. Shared nodes use these to evaluate once and copy
    /// their value at each use.
    alloc_locals,
    /// params: slot, code
    /// pushes a copy of frame local `slot` (bumping its pool reference).
    local_get,
    /// params: slot, code
    /// pops a value into frame local `slot`, releasing any prior value.
    local_set,
    /// params: slot
    /// pushes the local slot's initialized flag (0 or 1).
    local_isset,
};

/// IX is the instruction format: a u64 payload plus the opcode, packed into
/// 72 bits.
///
/// The payload is a plain u64 rather than a union: non-packed unions have no
/// bit-packed representation, so the opcode selects a payload struct below
/// and the handler decodes it with @bitCast.
pub const IX = packed struct(u72) {
    // data is the instruction's payload; unused bits are zero.
    data: u64,
    opcode: OpCode,

    /// post: typeidx indexes the Func's type table.
    pub const Post = packed struct(u64) { typeidx: u32, _reserved: u32 = 0 };
    pub const PostRun = packed struct(u64) { typeidx: u32, _reserved: u32 = 0 };
    /// which: max_bits is the sum's widest case, tag_bits its tag width.
    pub const Which = packed struct(u64) { max_bits: u24, tag_bits: u8, _reserved: u32 = 0 };
    /// load: pool_code names T's representation, bitlen is T's bit width.
    /// elem_bits is T's element width when T is a List (0 otherwise).
    pub const Load = packed struct(u64) { pool_code: Pool.Code, bitlen: u32, elem_bits: u24 };
    /// mksum: field_bits is the sum's widest case, tag_bitlen its tag width.
    pub const MkSum = packed struct(u64) { value_code: Pool.Code, tag_bitlen: u8, field_bits: u24, tag: u24 };
    /// pick_bytes/pick_bits: pool_code names the operand's representation,
    /// result_code the result's, span the selected range.
    pub const Pick = packed struct(u64) { pool_code: Pool.Code, result_code: Pool.Code, span: Span };
    /// bitconcat: left's bits stay in the low bits, right's go above.
    pub const BitConcat = packed struct(u64) { left_code: Pool.Code, right_code: Pool.Code, left_bits: u24, right_bits: u24 };
    /// unwrap: operand is the index into Func.types (the expected AnyType T)
    /// for the AnyValue form, or the expected Type2 code for the AnyType form;
    /// is_type selects the AnyType form.
    pub const Unwrap = packed struct(u64) {
        operand: u32,
        is_type: bool,
        _reserved: u31 = 0,
    };
    /// eq: code names the operands' representation, bits their width.
    pub const Eq = packed struct(u64) { pool_code: Pool.Code, bits: u32, _reserved: u24 = 0 };
    /// array_slot: pool_code names the array's representation, result_code the
    /// element's.
    pub const ArraySlot = packed struct(u64) { pool_code: Pool.Code, result_code: Pool.Code, elem_bits: u24, len: u24 };
    /// set_slot: pool_code names the array's representation, value_code x's.
    pub const SetSlot = packed struct(u64) { pool_code: Pool.Code, value_code: Pool.Code, elem_bits: u24, len: u24 };
    /// set_field: pool_code names the product's representation, value_code x's.
    pub const SetField = packed struct(u64) { pool_code: Pool.Code, value_code: Pool.Code, off: u24, bits: u24 };
    /// field_sum: typeidx indexes the sum type, tag the case to extract.
    pub const FieldSum = packed struct(u64) { typeidx: u32, tag: u24, tag_bits: u8 };
    /// list_slot: result_code names T's representation. inner_bits is the
    /// nested list's element width when T is a List.
    pub const ListSlot = packed struct(u64) { result_code: Pool.Code, inner_bits: u24, _reserved: u32 = 0 };
    /// list_append: value_code names x's representation. When x is itself a
    /// list, typeidx names its List[E] type so the handler can flush it under
    /// E's Run key before packing its canonical {ref, len} cell.
    pub const ListAppend = packed struct(u64) { value_code: Pool.Code, typeidx: u32, _reserved: u24 = 0 };
    /// list_concat: elem_bits is T's width, n the number of input lists.
    pub const ListConcat = packed struct(u64) { elem_bits: u24, n: u24, _reserved: u16 = 0 };
    /// list_init: elem_bits is T's width; the value is a {ref, len} cell.
    pub const ListInit = packed struct(u64) { elem_bits: u24, _reserved: u40 = 0 };
    /// list_cell: typeidx indexes the List[T] type (for the Run store key).
    pub const ListType = packed struct(u64) { typeidx: u32, _reserved: u32 = 0 };
    /// mkproc: the in/out type indices for the compiled Proc.
    pub const MkProc = packed struct(u64) { in_typeidx: u32, out_typeidx: u32 };
    /// brace_apply: out_code/out_bits describe the callee's declared output
    /// (the Sum's case-0 payload); out_typeidx indexes the Func's type table
    /// and names that output type, for flushing a List result.
    pub const BraceApply = packed struct(u64) { out_code: Pool.Code, out_bits: u32, out_typeidx: u24 };
    /// map_init: array_typeidx names the Array[T, n] operand (n and T's width
    /// and representation come from its metadata), out_typeidx names U.
    pub const Map = packed struct(u64) { array_typeidx: u32, out_typeidx: u32 };
    /// map_current: depth is the distance from the innermost running map.
    pub const MapCurrent = packed struct(u64) { depth: u32, _reserved: u32 = 0 };
    /// map_collect: back is the negative delta from the collect instruction to
    /// the map_next loop head.
    pub const MapCollect = packed struct(u64) { back: i32, _reserved: u32 = 0 };
    /// ask: motor_bits/sensor_bits are the port's request/response widths.
    pub const Ask = packed struct(u64) { motor_bits: u32, sensor_bits: u32 };
    /// check: typeidx indexes the Func's type table and names the target T.
    pub const Check = packed struct(u64) { typeidx: u32, _reserved: u32 = 0 };
    /// alloc_locals: count is the number of (flag, value) local slot pairs.
    pub const AllocLocals = packed struct(u64) { count: u24, _reserved: u40 = 0 };
    /// local_get/local_set: slot indexes Func.local_codes; code is the value's
    /// pool representation for reference counting.
    pub const Local = packed struct(u64) { slot: u16, code: Pool.Code, _reserved: u40 = 0 };

    /// A Span of bits or bytes, at most 2^24-1 units.
    pub const Span = packed struct(u48) { beg: u24, end: u24 };

    comptime {
        // The format currently packs into 72 bits (a u64 payload plus the
        // opcode). 128 is the hard limit; widen a payload only up to it.
        if (@bitSizeOf(IX) > 128) @compileError("IX exceeds the 128-bit hard limit");
    }

    fn imm(ix: IX) u32 {
        return @truncate(ix.data);
    }

    fn delta(ix: IX) i32 {
        return @bitCast(@as(u32, @truncate(ix.data)));
    }

    pub inline fn do(ix: IX, vm: *VM, func: *const Func, pc: usize, base: usize) !i32 {
        switch (ix.opcode) {
            .imm32 => try vm.pushT(u32, imm(ix)),
            .data => try doData(vm, func),
            .copy_input => try doCopyInput(vm, func, base),
            .self => try doSelf(vm),
            .post => try doPost(vm, func, @bitCast(ix.data)),
            .post_run => try doPostRun(vm, func, @bitCast(ix.data)),
            .which => try doWhich(vm, @bitCast(ix.data)),
            .load => try doLoad(vm, @bitCast(ix.data)),
            .unwrap => try doUnwrap(vm, func, @bitCast(ix.data)),
            .pick_bytes => {
                const p: Pick = @bitCast(ix.data);
                try doPick(vm, p.pool_code, p.result_code, @as(u64, p.span.beg) * 8, @as(u64, p.span.end) * 8);
            },
            .pick_bits => {
                const p: Pick = @bitCast(ix.data);
                try doPick(vm, p.pool_code, p.result_code, p.span.beg, p.span.end);
            },
            .bitconcat => try doBitConcat(vm, @bitCast(ix.data)),
            // jump's delta replaces the +1 increment.
            .jump => return delta(ix),
            .branch_eq => {
                const b = try vm.pop();
                const a = try vm.pop();
                if (a == b) return delta(ix);
            },
            .apply => {
                // Push the caller's continuation first: if the callee
                // suspends on IO, the frame keeps where to resume and owns
                // the caller's compiled reference. The running pc/base are
                // local to runFrom, so write the return point into the copy.
                var caller = vm.next;
                caller.pc = @intCast(pc + 1);
                caller.base = @intCast(base);
                try vm.frames.append(vm.alloc, caller);
                try vm.apply();
                // A callee that returned while RUNNING completed and already
                // normalized its own frame: release its handle and restore
                // the caller. A callee that stopped for IO keeps its
                // continuation in next; run resumes it and pops the frame
                // when it finishes.
                if (vm.status == .RUNNING) {
                    if (vm.next.handle) |h| vm.values.incrRC(Pool.Index(.COMPILED_PROC){ .data = h }, -1);
                    vm.next = vm.frames.pop().?;
                }
            },
            .mkproc => try doMkProc(vm, func, @bitCast(ix.data)),
            .mksum => try doMkSum(vm, @bitCast(ix.data)),
            .make_anyvalue => try doMakeAnyValue(vm),
            .eq => try doEq(vm, @bitCast(ix.data)),
            .array_slot => try doArraySlot(vm, @bitCast(ix.data)),
            .set_slot => try doSetSlot(vm, @bitCast(ix.data)),
            .set_slot_owned => try doSetSlotOwned(vm, @bitCast(ix.data)),
            .set_field => try doSetField(vm, @bitCast(ix.data)),
            .set_field_owned => try doSetFieldOwned(vm, @bitCast(ix.data)),
            .field_sum => try doFieldSum(vm, func, @bitCast(ix.data)),
            .list_slot => try doListSlot(vm, @bitCast(ix.data)),
            .list_append => try doListAppend(vm, func, @bitCast(ix.data)),
            .list_concat => try doListConcat(vm, @bitCast(ix.data)),
            .list_init => try doListInit(vm, @bitCast(ix.data)),
            .list_cell => try doListCell(vm, func, @bitCast(ix.data)),
            .map_init => try doMapInit(vm, func, @bitCast(ix.data)),
            .map_next => return try doMapNext(vm, delta(ix)),
            .map_current => try doMapCurrent(vm, @bitCast(ix.data)),
            .map_collect => return try doMapCollect(vm, @bitCast(ix.data)),
            .panic => {
                // The payload is an AnyValue cell; copy it out before
                // dropping the popped reference. The pool entry may be freed,
                // but the copied cell only references store blobs.
                const raw = try vm.pop();
                vm.fault = vm.values.anyvalues.get(raw);
                vm.values.incrRC(Pool.Index(.ANYVALUE){ .data = raw }, -1);
                vm.status = .FAULT;
            },
            .alloc_locals => {
                const a: AllocLocals = @bitCast(ix.data);
                var k: u32 = 0;
                while (k < a.count * 2) : (k += 1) try vm.push(0);
            },
            .local_get => try doLocalGet(vm, func, base, @bitCast(ix.data)),
            .local_set => try doLocalSet(vm, func, base, @bitCast(ix.data)),
            .local_isset => try doLocalIsSet(vm, func, base, @bitCast(ix.data)),
            .brace_apply => try doBraceApply(vm, func, pc, base, @bitCast(ix.data)),
            .check => try doCheck(vm, func, @bitCast(ix.data)),
            .ask => {
                const a: Ask = @bitCast(ix.data);
                if (vm.stack.items.len < 2) return error.StackUnderflow;
                // Stack: [..., port, request]. The request stays on top for
                // the host to pop; the port token beneath it names the port.
                const request = try vm.pop();
                const port_raw = try vm.pop();
                const port = try vm.values.getT(myc.Port(void, void), port_raw);
                // A Port is always a 256-bit token, so its representation is
                // always the misc pool.
                dropRaw(vm, .MISC, port_raw);
                try vm.push(request);
                vm.io_state = .{
                    .wait_on = port.token,
                    .motor_bits = a.motor_bits,
                    .sensor_bits = a.sensor_bits,
                };
                // Resume this frame just after the ask; the continuation
                // keeps owning the function's reference while suspended.
                vm.next = .{ .stf = &Func.run, .userdata = func, .pc = @intCast(pc + 1), .base = @intCast(base), .handle = vm.next.handle };
                vm.status = .IO;
            },
            // These need operands nothing produces yet.
            .mklazy,
            => return error.NotImplemented,
        }
        return 1;
    }

    /// wordBytes returns a word's packed value bytes, least significant
    /// first: mycelium's canonical bit layout.
    fn wordBytes(w: u32) [4]u8 {
        return .{
            @truncate(w),
            @truncate(w >> 8),
            @truncate(w >> 16),
            @truncate(w >> 24),
        };
    }

    /// wordFromBytes is wordBytes' inverse; at most four bytes are read.
    fn wordFromBytes(b: []const u8) u32 {
        var w: u32 = 0;
        for (b, 0..) |v, i| w |= @as(u32, v) << @intCast(8 * i);
        return w;
    }

    /// nbytesOf rounds a bit width up to whole bytes.
    pub fn nbytesOf(bits: u64) usize {
        return @intCast((bits + 7) / 8);
    }

    /// maskTail zeroes the padding bits above `bits` in a value's last byte.
    fn maskTail(buf: []u8, bits: u64) void {
        if (bits % 8 != 0) {
            buf[nbytesOf(bits) - 1] &= (@as(u8, 1) << @intCast(bits % 8)) - 1;
        }
    }

    /// pickBits copies len bits starting at bit beg of src into dst, packed
    /// least-significant-first. dst is zeroed and must be large enough.
    fn pickBits(src: []const u8, beg: u64, len: u64, dst: []u8) void {
        // Byte-aligned spans (the common case for elements of whole bytes)
        // copy directly; only sub-byte or unaligned spans need the bit loop.
        if (beg % 8 == 0 and len % 8 == 0) {
            const n = @as(usize, @intCast(len / 8));
            if (dst.len > n) @memset(dst, 0);
            @memcpy(dst[0..n], src[@intCast(beg / 8)..][0..n]);
            return;
        }
        @memset(dst, 0);
        var i: u64 = 0;
        while (i < len) : (i += 1) {
            const bit = beg + i;
            const v = (src[@intCast(bit / 8)] >> @intCast(bit % 8)) & 1;
            if (v != 0) dst[@intCast(i / 8)] |= @as(u8, 1) << @intCast(i % 8);
        }
    }

    /// writeBitsAt replaces len bits at bit_off in dst with src's low bits.
    fn writeBitsAt(dst: []u8, bit_off: u64, len: u64, src: []const u8) void {
        if (bit_off % 8 == 0 and len % 8 == 0) {
            const n = @as(usize, @intCast(len / 8));
            @memcpy(dst[@intCast(bit_off / 8)..][0..n], src[0..n]);
            return;
        }
        var i: u64 = 0;
        while (i < len) : (i += 1) {
            const d = bit_off + i;
            const mask = @as(u8, 1) << @intCast(d % 8);
            if (((src[@intCast(i / 8)] >> @intCast(i % 8)) & 1) != 0) {
                dst[@intCast(d / 8)] |= mask;
            } else {
                dst[@intCast(d / 8)] &= ~mask;
            }
        }
    }

    /// copyValueBytes copies the canonical bytes of the value `raw`, whose
    /// representation is `code`, into buf, returning the number of bytes
    /// written. Inline values copy up to four bytes.
    pub fn copyValueBytes(vm: *VM, code: Pool.Code, raw: u32, buf: []u8) !usize {
        switch (code) {
            .NO_POOL => {
                const w = wordBytes(raw);
                const n = @min(buf.len, 4);
                @memcpy(buf[0..n], w[0..n]);
                return n;
            },
            .MISC => {
                const src = vm.values.misc.get(raw);
                if (src.len > buf.len) return error.BadInstruction;
                @memcpy(buf[0..src.len], src);
                return src.len;
            },
            .REF => return copyFixed(myc.Ref(myc.Opaque), .{ .cid = vm.values.refs.get(raw) }, buf),
            .ANYPROG => return copyFixed(myc.AnyProg, vm.values.anyprogs.get(raw), buf),
            .ANYVALUE => return copyFixed(myc.AnyValue, vm.values.anyvalues.get(raw), buf),
            .ANYTYPE => return copyFixed(myc.AnyType, vm.values.anytypes.get(raw), buf),
            .ANYLAZY => return copyFixed(myc.AnyLazy, vm.values.anylazys.get(raw), buf),
            else => return error.NotImplemented,
        }
    }

    /// copyFixed copies a fixed-width value's bytes into buf.
    fn copyFixed(comptime T: type, x: T, buf: []u8) !usize {
        const n = @bitSizeOf(T) / 8;
        if (buf.len < n) return error.BadInstruction;
        var y = x;
        @memcpy(buf[0..n], myc.asBytes(T, &y));
        return n;
    }

    /// dropValue releases the stack's reference to the value `raw`.
    fn dropValue(vm: *VM, code: Pool.Code, raw: u32) void {
        dropRaw(vm, code, raw);
    }

    /// copyInput pushes a copy of the current frame's procedure input. The
    /// input stays on the data stack in place (at `base`), so every INPUT use
    /// copies it (bumping the pool reference for pooled inputs).
    fn doCopyInput(vm: *VM, func: *const Func, base: usize) !void {
        if (base >= vm.stack.items.len) return error.StackUnderflow;
        const w = vm.stack.items[base];
        if (func.input_code != .NO_POOL) {
            switch (func.input_code) {
                .MISC => vm.values.incrRC(Pool.Index(.MISC){ .data = w }, 1),
                .REF => vm.values.incrRC(Pool.Index(.REF){ .data = w }, 1),
                .LIST => vm.values.incrRC(Pool.Index(.LIST){ .data = w }, 1),
                .ANYPROG => vm.values.incrRC(Pool.Index(.ANYPROG){ .data = w }, 1),
                .ANYVALUE => vm.values.incrRC(Pool.Index(.ANYVALUE){ .data = w }, 1),
                .ANYTYPE => vm.values.incrRC(Pool.Index(.ANYTYPE){ .data = w }, 1),
                .ANYLAZY => vm.values.incrRC(Pool.Index(.ANYLAZY){ .data = w }, 1),
                else => return error.NotImplemented,
            }
        }
        try vm.push(w);
    }

    /// localIndex resolves frame local `slot`'s flag word on the data stack.
    /// A proc's input sits at base and its locals begin at base + 1; a lazy
    /// has no input, so its locals begin at base.
    fn localIndex(func: *const Func, base: usize, slot: u16) usize {
        const start = base + @as(usize, if (func.has_input) 1 else 0);
        return start + @as(usize, slot) * 2;
    }

    /// copyLocalValue pushes a copy of the local value `raw`, bumping its
    /// pool reference when it is pooled.
    fn copyLocalValue(vm: *VM, code: Pool.Code, raw: u32) !void {
        switch (code) {
            .NO_POOL => {},
            .MISC => vm.values.incrRC(Pool.Index(.MISC){ .data = raw }, 1),
            .REF => vm.values.incrRC(Pool.Index(.REF){ .data = raw }, 1),
            .LIST => vm.values.incrRC(Pool.Index(.LIST){ .data = raw }, 1),
            .ANYPROG => vm.values.incrRC(Pool.Index(.ANYPROG){ .data = raw }, 1),
            .ANYVALUE => vm.values.incrRC(Pool.Index(.ANYVALUE){ .data = raw }, 1),
            .ANYTYPE => vm.values.incrRC(Pool.Index(.ANYTYPE){ .data = raw }, 1),
            .ANYLAZY => vm.values.incrRC(Pool.Index(.ANYLAZY){ .data = raw }, 1),
            else => return error.NotImplemented,
        }
        try vm.push(raw);
    }

    fn doLocalGet(vm: *VM, func: *const Func, base: usize, data: Local) !void {
        const idx = localIndex(func, base, data.slot);
        if (idx + 1 >= vm.stack.items.len) return error.BadInstruction;
        if (vm.stack.items[idx] == 0) return error.UninitializedLocal;
        try copyLocalValue(vm, data.code, vm.stack.items[idx + 1]);
    }

    fn doLocalIsSet(vm: *VM, func: *const Func, base: usize, data: Local) !void {
        const idx = localIndex(func, base, data.slot);
        if (idx + 1 >= vm.stack.items.len) return error.BadInstruction;
        try vm.push(vm.stack.items[idx]);
    }

    fn doLocalSet(vm: *VM, func: *const Func, base: usize, data: Local) !void {
        const raw = try vm.pop();
        const idx = localIndex(func, base, data.slot);
        if (idx + 1 >= vm.stack.items.len) {
            dropRaw(vm, data.code, raw);
            return error.BadInstruction;
        }
        if (vm.stack.items[idx] != 0) dropRaw(vm, data.code, vm.stack.items[idx + 1]);
        vm.stack.items[idx] = 1;
        vm.stack.items[idx + 1] = raw;
    }

    /// doData pushes the running function's data-section value. A pooled data
    /// value is interned once per VM and thereafter shared with a reference
    /// bump, since the function's bytes are immutable.
    fn doData(vm: *VM, func: *const Func) !void {
        if (func.data_code == .NO_POOL) return pushValue(vm, func.data_code, func.data);
        const key = @intFromPtr(func);
        if (vm.data_cache.get(key)) |ref| {
            vm.values.incrCode(ref.code, ref.slot, 1);
            try vm.push(ref.slot);
            return;
        }
        // pushValue gives the stack a reference; keep that one as the cache's
        // reference and take a second for the value about to be popped.
        if (func.data_code == .LIST) {
            try pushListCell(vm, func.data_elem_bits, func.data);
        } else {
            try pushValue(vm, func.data_code, func.data);
        }
        const slot = try vm.peek();
        try vm.data_cache.put(vm.alloc, key, .{ .code = func.data_code, .slot = slot });
        vm.values.incrCode(func.data_code, slot, 1);
    }

    /// doSelf pushes a new reference to the running function's compiled
    /// handle. next always names the function currently executing, so its
    /// handle is the SELF value.
    fn doSelf(vm: *VM) !void {
        const h = vm.next.handle orelse return error.BadInstruction;
        vm.values.incrRC(Pool.Index(.COMPILED_PROC){ .data = h }, 1);
        try vm.push(h);
    }

    /// pushValue pushes a value represented by `bytes` in the pool `code`
    /// names. NO_POOL pushes up to one word; every other code requires bytes
    /// whose length is exactly the pool's value layout.
    fn pushValue(vm: *VM, code: Pool.Code, bytes: []const u8) !void {
        switch (code) {
            .NO_POOL => {
                if (bytes.len > 4) return error.BadInstruction;
                try vm.push(wordFromBytes(bytes));
            },
            .MISC => {
                const dup = try vm.alloc.dupe(u8, bytes);
                errdefer vm.alloc.free(dup);
                const slot = try vm.values.misc.create(vm.alloc, dup);
                errdefer vm.values.incrRC(Pool.Index(.MISC){ .data = slot }, -1);
                try vm.push(slot);
            },
            .REF => {
                if (bytes.len != myc.REF_BITS / 8) return error.BadInstruction;
                const slot = try vm.values.refs.create(vm.alloc, @bitCast(bytes[0 .. myc.REF_BITS / 8].*));
                errdefer vm.values.incrRC(Pool.Index(.REF){ .data = slot }, -1);
                try vm.push(slot);
            },
            .ANYPROG => {
                if (bytes.len != myc.ANY_PROG_BITS / 8) return error.BadInstruction;
                const slot = try vm.values.anyprogs.create(vm.alloc, @bitCast(bytes[0 .. myc.ANY_PROG_BITS / 8].*));
                errdefer vm.values.incrRC(Pool.Index(.ANYPROG){ .data = slot }, -1);
                try vm.push(slot);
            },
            .ANYVALUE => {
                if (bytes.len != myc.ANY_VALUE_BITS / 8) return error.BadInstruction;
                const slot = try vm.values.anyvalues.create(vm.alloc, @bitCast(bytes[0 .. myc.ANY_VALUE_BITS / 8].*));
                errdefer vm.values.incrRC(Pool.Index(.ANYVALUE){ .data = slot }, -1);
                try vm.push(slot);
            },
            .ANYTYPE => {
                if (bytes.len != myc.ANY_TYPE_BITS / 8) return error.BadInstruction;
                const slot = try vm.values.anytypes.create(vm.alloc, @bitCast(bytes[0 .. myc.ANY_TYPE_BITS / 8].*));
                errdefer vm.values.incrRC(Pool.Index(.ANYTYPE){ .data = slot }, -1);
                try vm.push(slot);
            },
            .ANYLAZY => {
                if (bytes.len != myc.ANY_LAZY_BITS / 8) return error.BadInstruction;
                const slot = try vm.values.anylazys.create(vm.alloc, @bitCast(bytes[0 .. myc.ANY_LAZY_BITS / 8].*));
                errdefer vm.values.incrRC(Pool.Index(.ANYLAZY){ .data = slot }, -1);
                try vm.push(slot);
            },
            // LIST needs a length; TYPE and COMPILED_PROC are not value
            // representations.
            else => return error.NotImplemented,
        }
    }

    /// pushValueOwned is pushValue for a caller-owned buffer, which it always
    /// consumes: MISC takes ownership of the exact bytes (no duplicate), every
    /// other code copies the bits into its typed pool and frees the buffer.
    fn pushValueOwned(vm: *VM, code: Pool.Code, bytes: []u8) !void {
        if (code != .MISC) {
            defer vm.alloc.free(bytes);
            return pushValue(vm, code, bytes);
        }
        const slot = vm.values.misc.create(vm.alloc, bytes) catch |err| {
            vm.alloc.free(bytes);
            return err;
        };
        errdefer vm.values.incrRC(Pool.Index(.MISC){ .data = slot }, -1);
        try vm.push(slot);
    }

    /// incrRaw adjusts the reference count of the value `raw` in `code`'s pool.
    fn incrRaw(vm: *VM, code: Pool.Code, raw: u32, d: i32) void {
        vm.values.incrCode(code, raw, d);
    }

    /// doPick pops the value `in_code` names and pushes the bits [beg, end)
    /// of it. Results that fit in a word are pushed inline; wider results are
    /// pushed in the pool `result_code` names.
    fn doPick(vm: *VM, in_code: Pool.Code, result_code: Pool.Code, beg: u64, end: u64) !void {
        if (end < beg) return error.BadInstruction;
        const len = end - beg;
        if (len > stores.MAX_BLOB_SIZE * 8) return error.BadInstruction;

        const raw = try vm.pop();
        // The input is consumed whether or not the pick succeeds, so its
        // bytes are copied out (into `fixed` for fixed-width pools) before it
        // is dropped.
        defer dropValue(vm, in_code, raw);
        var word: [4]u8 = undefined;
        var fixed: [myc.ANY_LAZY_BITS / 8]u8 = undefined;
        var src: []const u8 = undefined;
        switch (in_code) {
            .NO_POOL => {
                word = wordBytes(raw);
                src = &word;
            },
            .MISC => src = vm.values.misc.get(raw),
            .REF => {
                _ = try copyFixed(myc.Ref(myc.Opaque), .{ .cid = vm.values.refs.get(raw) }, &fixed);
                src = fixed[0 .. myc.REF_BITS / 8];
            },
            .ANYPROG => {
                _ = try copyFixed(myc.AnyProg, vm.values.anyprogs.get(raw), &fixed);
                src = fixed[0 .. myc.ANY_PROG_BITS / 8];
            },
            .ANYVALUE => {
                _ = try copyFixed(myc.AnyValue, vm.values.anyvalues.get(raw), &fixed);
                src = fixed[0 .. myc.ANY_VALUE_BITS / 8];
            },
            .ANYTYPE => {
                _ = try copyFixed(myc.AnyType, vm.values.anytypes.get(raw), &fixed);
                src = fixed[0 .. myc.ANY_TYPE_BITS / 8];
            },
            .ANYLAZY => {
                _ = try copyFixed(myc.AnyLazy, vm.values.anylazys.get(raw), &fixed);
                src = fixed[0 .. myc.ANY_LAZY_BITS / 8];
            },
            // LIST needs its element count; TYPE and COMPILED_PROC are not
            // value representations.
            else => return error.NotImplemented,
        }

        if (beg + len > @as(u64, src.len) * 8) return error.BadInstruction;

        const nbytes = nbytesOf(len);
        if (len <= 32) {
            var out: [4]u8 = .{ 0, 0, 0, 0 };
            pickBits(src, beg, len, out[0..nbytes]);
            try vm.push(wordFromBytes(out[0..nbytes]));
            return;
        }
        const buf = try vm.alloc.alloc(u8, nbytes);
        pickBits(src, beg, len, buf);
        try pushValueOwned(vm, result_code, buf);
    }

    /// doBitConcat pops (left, right) and pushes left ++ right: left's bits in
    /// the low bits of the result, right's shifted above them. Both operands
    /// are consumed. A result that is at most one word wide is inline; wider
    /// results go to the misc pool, the canonical pool for arrays and
    /// products.
    fn doBitConcat(vm: *VM, data: BitConcat) !void {
        const left_bits: u64 = data.left_bits;
        const right_bits: u64 = data.right_bits;
        const total = left_bits + right_bits;
        if (total > stores.MAX_BLOB_SIZE * 8) return error.BadInstruction;

        const rraw = try vm.pop();
        const lraw = try vm.pop();
        defer dropValue(vm, data.left_code, lraw);
        defer dropValue(vm, data.right_code, rraw);

        var lstack: [4]u8 = undefined;
        var rstack: [4]u8 = undefined;
        var lbuf: []u8 = &lstack;
        var rbuf: []u8 = &rstack;
        var lheap = false;
        var rheap = false;
        defer if (lheap) vm.alloc.free(lbuf);
        defer if (rheap) vm.alloc.free(rbuf);
        if (left_bits > 32) {
            lbuf = try vm.alloc.alloc(u8, nbytesOf(left_bits));
            lheap = true;
        }
        if (right_bits > 32) {
            rbuf = try vm.alloc.alloc(u8, nbytesOf(right_bits));
            rheap = true;
        }
        if (try copyValueBytes(vm, data.left_code, lraw, lbuf) < nbytesOf(left_bits)) return error.BadInstruction;
        if (try copyValueBytes(vm, data.right_code, rraw, rbuf) < nbytesOf(right_bits)) return error.BadInstruction;
        maskTail(lbuf, left_bits);
        maskTail(rbuf, right_bits);

        const total_bytes = nbytesOf(total);
        const result_code: Pool.Code = if (total <= 32) .NO_POOL else .MISC;
        var stack_out: [4]u8 = .{ 0, 0, 0, 0 };
        const out: []u8 = if (result_code == .MISC) blk: {
            const heap = try vm.alloc.alloc(u8, total_bytes);
            @memset(heap, 0);
            break :blk heap;
        } else &stack_out;
        @memcpy(out[0..nbytesOf(left_bits)], lbuf[0..nbytesOf(left_bits)]);
        var i: u64 = 0;
        while (i < right_bits) : (i += 1) {
            if ((rbuf[@intCast(i / 8)] >> @intCast(i % 8)) & 1 == 0) continue;
            const bit = left_bits + i;
            out[@intCast(bit / 8)] |= @as(u8, 1) << @intCast(bit % 8);
        }
        if (result_code == .MISC) {
            try pushValueOwned(vm, .MISC, out);
        } else {
            try vm.push(wordFromBytes(out[0..total_bytes]));
        }
    }

    /// doMkSum pops the payload and pushes the sum value `payload | tag <<
    /// field_bits`. A result that is at most one word wide is inline; wider
    /// results go to the misc pool, the canonical pool for sums.
    fn doMkSum(vm: *VM, data: MkSum) !void {
        const field_bits: u64 = data.field_bits;
        const tag_bits: u64 = data.tag_bitlen;
        if (tag_bits > 24) return error.BadInstruction;
        const total = field_bits + tag_bits;
        if (total > stores.MAX_BLOB_SIZE * 8) return error.BadInstruction;

        const raw = try vm.pop();
        defer dropValue(vm, data.value_code, raw);

        var stack: [4]u8 = undefined;
        var buf: []u8 = &stack;
        var heap = false;
        defer if (heap) vm.alloc.free(buf);
        if (field_bits > 32) {
            buf = try vm.alloc.alloc(u8, nbytesOf(field_bits));
            heap = true;
        }
        // A payload narrower than field_bits leaves the high bits zero.
        @memset(buf, 0);
        _ = try copyValueBytes(vm, data.value_code, raw, buf);

        const total_bytes = nbytesOf(total);
        const result_code: Pool.Code = if (total <= 32) .NO_POOL else .MISC;
        var stack_out: [4]u8 = .{ 0, 0, 0, 0 };
        const out: []u8 = if (result_code == .MISC) blk: {
            const heap_out = try vm.alloc.alloc(u8, total_bytes);
            @memset(heap_out, 0);
            break :blk heap_out;
        } else &stack_out;
        @memcpy(out[0..nbytesOf(field_bits)], buf[0..nbytesOf(field_bits)]);
        var i: u64 = 0;
        while (i < tag_bits) : (i += 1) {
            if ((data.tag >> @intCast(i)) & 1 == 0) continue;
            const bit = field_bits + i;
            out[@intCast(bit / 8)] |= @as(u8, 1) << @intCast(bit % 8);
        }
        if (result_code == .MISC) {
            try pushValueOwned(vm, .MISC, out);
        } else {
            try vm.push(wordFromBytes(out[0..total_bytes]));
        }
    }

    /// doPost pops the value x, posts its bytes to the store under the key its
    /// type requires, and pushes the resulting Ref.
    fn doPost(vm: *VM, func: *const Func, data: Post) !void {
        if (data.typeidx >= func.metas.len) return error.BadInstruction;
        const meta = func.metas[data.typeidx];
        const at = func.types[data.typeidx];
        const io = vm.run_io;
        const nbytes = nbytesOf(meta.bits);
        if (nbytes > stores.MAX_BLOB_SIZE) return error.BadInstruction;

        const raw = try vm.pop();
        defer dropValue(vm, meta.code, raw);

        if (meta.code == .LIST) {
            // Flush the entry: post its element bytes under the Run[T] key,
            // then post the canonical {ref, len} cell.
            const want_bits: u24 = std.math.cast(u24, meta.list_elem_bits) orelse return error.BadInstruction;
            const entry = vm.values.lists.get(raw);
            if (entry.elem_bits != want_bits) return error.BadInstruction;
            if (entry.elem_bits < 8) return error.NotImplemented;
            const item_cid = try vm.store.post(io, meta.list_run_key, entry.items.items);
            var cell: [myc.LIST_BITS / 8]u8 = undefined;
            @memcpy(cell[0 .. myc.REF_BITS / 8], std.mem.asBytes(&item_cid));
            std.mem.writeInt(u32, cell[myc.REF_BITS / 8 ..][0..4], entry.count(), .little);
            const cid = try vm.store.post(io, at.ref.cid, &cell);
            const slot = try vm.values.refs.create(vm.alloc, cid);
            errdefer vm.values.incrRC(Pool.Index(.REF){ .data = slot }, -1);
            try vm.push(slot);
            return;
        }

        // A MISC value already holds its canonical packed bytes in the pool,
        // so it can be posted directly instead of copied through a scratch
        // buffer.
        if (meta.code == .MISC) {
            const src = vm.values.misc.get(raw);
            if (src.len == nbytes) {
                const cid = try vm.store.post(io, meta.store_key, src);
                const slot = try vm.values.refs.create(vm.alloc, cid);
                errdefer vm.values.incrRC(Pool.Index(.REF){ .data = slot }, -1);
                try vm.push(slot);
                return;
            }
        }

        const buf = try vm.alloc.alloc(u8, @max(nbytes, 1));
        defer vm.alloc.free(buf);
        @memset(buf, 0);
        _ = try copyValueBytes(vm, meta.code, raw, buf[0..nbytes]);

        const cid = try vm.store.post(io, meta.store_key, buf[0..nbytes]);

        const slot = try vm.values.refs.create(vm.alloc, cid);
        errdefer vm.values.incrRC(Pool.Index(.REF){ .data = slot }, -1);
        try vm.push(slot);
    }

    /// doCheck verifies the top of stack as a value of the interned type T,
    /// leaving it in place. A failed check moves the offending value into
    /// vm.fault and faults, so BRACE_APPLY catches it like a PANIC.
    fn doCheck(vm: *VM, func: *const Func, data: Check) !void {
        if (data.typeidx >= func.types.len) return error.BadInstruction;
        if (vm.stack.items.len == 0) return error.StackUnderflow;
        const meta = func.metas[data.typeidx];
        const at = func.types[data.typeidx];
        const io = vm.run_io;
        const raw = vm.stack.items[vm.stack.items.len - 1];

        var mt = myc.ManagedType.init(io, vm.alloc, vm.store.ro(), at) catch return error.BadInstruction;
        defer mt.deinit();

        const nbytes = nbytesOf(meta.bits);
        const buf = try vm.alloc.alloc(u8, @max(nbytes, 1));
        defer vm.alloc.free(buf);
        @memset(buf, 0);
        try canonicalBytes(vm, meta, raw, buf[0..nbytes]);

        const result = if (meta.code == .LIST) blk: {
            const entry = vm.values.lists.get(raw);
            break :blk myc.checkListItems(io, vm.alloc, vm.store.ro(), mt.x.list, entry.items.items, entry.count(), entry.elem_bits);
        } else myc.checkBytes(io, vm.alloc, vm.store.ro(), mt.x, buf[0..nbytes]);

        result catch {
            const cid = try vm.store.post(io, meta.store_key, buf[0..nbytes]);
            vm.fault = .{ .ref = .{ .cid = cid }, ._type = at };
            vm.status = .FAULT;
        };
    }

    /// canonicalBytes writes the canonical packed bytes of the value `raw`
    /// (represented by `meta.code`) into buf. LIST values are materialized as
    /// their {item_cid, len} cell without touching the store.
    fn canonicalBytes(vm: *VM, meta: TypeMeta, raw: u32, buf: []u8) !void {
        switch (meta.code) {
            .LIST => {
                const entry = vm.values.lists.get(raw);
                const item_cid = try stores.Null.wo().post(vm.run_io, meta.list_run_key, entry.items.items);
                @memcpy(buf[0 .. myc.REF_BITS / 8], std.mem.asBytes(&item_cid));
                std.mem.writeInt(u32, buf[myc.REF_BITS / 8 ..][0..4], entry.count(), .little);
            },
            else => _ = try copyValueBytes(vm, meta.code, raw, buf),
        }
    }

    /// doUnwrap pops an AnyValue cell or AnyType box. For an AnyValue it
    /// checks the full interned AnyType and pushes the Ref to the content
    /// (recovered by a following `load`); for an AnyType it checks the Type2
    /// code and pushes the AnyType box itself, so `#unwrap T (#anyType T)`
    /// recovers the descriptor.
    fn doUnwrap(vm: *VM, func: *const Func, data: Unwrap) !void {
        if (data.is_type) {
            const want: myc.Type2 = @bitCast(data.operand);
            const raw = try vm.pop();
            const at = vm.values.anytypes.get(raw);
            if (at.type2 != want) {
                vm.values.incrRC(Pool.Index(.ANYTYPE){ .data = raw }, -1);
                return error.AnyTypeUnwrapFail;
            }
            // An AnyType unwraps to the boxed AnyType itself: the runtime
            // check proved the descriptor names T, and `#unwrap` recovers the
            // descriptor. Ownership transfers back to the stack, so the RC is
            // not decremented here.
            try vm.push(raw);
        } else {
            if (data.operand >= func.types.len) return error.BadInstruction;
            const want = func.types[data.operand];
            const raw = try vm.pop();
            defer vm.values.incrRC(Pool.Index(.ANYVALUE){ .data = raw }, -1);
            const av = vm.values.anyvalues.get(raw);
            if (av._type != want) return error.AnyValueUnwrapFail;
            const slot = try vm.values.refs.create(vm.alloc, av.ref.cid);
            errdefer vm.values.incrRC(Pool.Index(.REF){ .data = slot }, -1);
            try vm.push(slot);
        }
    }

    /// doMakeAnyValue pops (refV: Ref[V], box: AnyType) and pushes the
    /// assembled AnyValue cell whose _type is the box.
    fn doMakeAnyValue(vm: *VM) !void {
        const box_raw = try vm.pop();
        defer vm.values.incrRC(Pool.Index(.ANYTYPE){ .data = box_raw }, -1);
        const ref_v_raw = try vm.pop();
        defer vm.values.incrRC(Pool.Index(.REF){ .data = ref_v_raw }, -1);
        const av = myc.AnyValue{
            .ref = .{ .cid = vm.values.refs.get(ref_v_raw) },
            ._type = vm.values.anytypes.get(box_raw),
        };
        const slot = try vm.values.anyvalues.create(vm.alloc, av);
        errdefer vm.values.incrRC(Pool.Index(.ANYVALUE){ .data = slot }, -1);
        try vm.push(slot);
    }

    /// doMkProc pops a Proc value (an AnyProg), compiles it under the in/out
    /// types the lowerer interned, and pushes the compiled handle `apply`
    /// consumes.
    fn doMkProc(vm: *VM, func: *const Func, data: MkProc) !void {
        if (data.in_typeidx >= func.types.len or data.out_typeidx >= func.types.len) {
            return error.BadInstruction;
        }
        const raw = try vm.pop();
        defer vm.values.incrRC(Pool.Index(.ANYPROG){ .data = raw }, -1);
        const prog = vm.values.anyprogs.get(raw);

        // The type table already holds the resolved AnyType descriptors, so
        // compile them directly without re-resolving them via ManagedType.
        const compiled = try vm.domain.translator.compileProcAny(
            func.types[data.in_typeidx],
            func.types[data.out_typeidx],
            prog,
        );
        const slot = try vm.values.compiledprocs.create(vm.alloc, compiled);
        errdefer vm.values.incrRC(Pool.Index(.COMPILED_PROC){ .data = slot }, -1);
        try vm.push(slot);
    }

    /// doBraceApply is the runtime of BRACE_APPLY: it records the fault
    /// boundary, applies the proc, and leaves Sum[Out, AnyValue] where the
    /// input was — case 0 with the callee's result, or case 1 with the panic
    /// payload when the callee (or anything it calls) faults.
    fn doBraceApply(vm: *VM, func: *const Func, pc: usize, base: usize, data: BraceApply) !void {
        if (data.out_typeidx >= func.metas.len) return error.BadInstruction;
        // The stack holds [..., input, proc]; the callee consumes the input
        // and leaves its result in that slot, one below the handle.
        if (vm.stack.items.len == 0) return error.StackUnderflow;
        const c: Catch = .{
            .frames_len = @intCast(vm.frames.items.len),
            .maps_len = @intCast(vm.maps.items.len),
            .stack_len = @intCast(vm.stack.items.len - 1),
            .field_bits = @max(data.out_bits, @as(u32, myc.ANY_VALUE_BITS)),
            .out_code = data.out_code,
            .out_bits = data.out_bits,
            .out_typeidx = data.out_typeidx,
            .func = func,
        };
        try vm.catches.append(vm.alloc, c);

        // Push the caller's continuation first, exactly like the apply
        // instruction: a callee that suspends on IO resumes through it, and
        // the catch stays live until the callee finishes.
        var caller = vm.next;
        caller.pc = @intCast(pc + 1);
        caller.base = @intCast(base);
        try vm.frames.append(vm.alloc, caller);

        try vm.apply();

        switch (vm.status) {
            .RUNNING => {
                // The callee completed inline: release its handle, restore
                // the caller, and replace the result with the Sum's case 0.
                if (vm.next.handle) |h| vm.values.incrRC(Pool.Index(.COMPILED_PROC){ .data = h }, -1);
                vm.next = vm.frames.pop().?;
                std.debug.assert(vm.catches.items.len > 0);
                _ = vm.catches.pop();
                try finishBraceOkay(vm, c);
            },
            // The callee faulted: take this brace's catch and continue from
            // after the brace.
            .FAULT => try catchFault(vm),
            // IO: the callee is suspended; the catch and the caller frame
            // stay live until run resumes the callee.
            else => {},
        }
    }

    /// finishBraceOkay replaces the callee's completed result on top of the
    /// data stack with the Sum's case 0: the result payload at bit 0, tag 0.
    pub fn finishBraceOkay(vm: *VM, c: Catch) !void {
        if (vm.stack.items.len == 0) return error.StackUnderflow;
        const top = vm.stack.items.len - 1;
        const raw = vm.stack.items[top];
        const buf = try vm.alloc.alloc(u8, nbytesOf(@as(u64, c.field_bits) + 1));
        errdefer vm.alloc.free(buf);
        @memset(buf, 0);
        try copyBracePayload(vm, c, raw, buf);
        dropRaw(vm, c.out_code, raw);
        const slot = try vm.values.misc.create(vm.alloc, buf);
        vm.stack.items[top] = slot;
    }

    /// copyBracePayload copies the callee's output value `raw` into the Sum
    /// payload area of `buf`. A List output is flushed to its canonical
    /// {ref, len} cell first: the Sum's field holds that cell, not the
    /// in-memory list entry.
    fn copyBracePayload(vm: *VM, c: Catch, raw: u32, buf: []u8) !void {
        const payload_nbytes = nbytesOf(c.out_bits);
        if (c.out_code == .LIST) {
            const meta = c.func.metas[c.out_typeidx];
            const entry = vm.values.lists.get(raw);
            if (entry.elem_bits < 8) return error.NotImplemented;
            const item_cid = try vm.store.post(vm.run_io, meta.list_run_key, entry.items.items);
            var cell: [myc.LIST_BITS / 8]u8 = undefined;
            @memcpy(cell[0 .. myc.REF_BITS / 8], std.mem.asBytes(&item_cid));
            std.mem.writeInt(u32, cell[myc.REF_BITS / 8 ..][0..4], entry.count(), .little);
            @memcpy(buf[0..cell.len], &cell);
            return;
        }
        _ = try copyValueBytes(vm, c.out_code, raw, buf[0..payload_nbytes]);
        maskTail(buf, c.out_bits);
    }

    /// catchFault resolves a FAULT against the innermost brace catch: it
    /// releases the abandoned continuations, drops any map loops the unwound
    /// frames left behind, replaces the callee's input slot with the Sum's
    /// case 1 (the panic payload), and resumes the brace's caller at the
    /// instruction after the brace.
    pub fn catchFault(vm: *VM) !void {
        const c = vm.catches.pop() orelse return error.NoCatch;

        // Release the abandoned continuations. Ownership of a frame's handle
        // sits with the frame entry, so each popped frame releases its own;
        // the panicking continuation (vm.next) releases its handle too.
        if (vm.next.handle) |h| vm.values.incrRC(Pool.Index(.COMPILED_PROC){ .data = h }, -1);
        vm.next.handle = null;
        while (vm.frames.items.len > c.frames_len + 1) {
            const f = vm.frames.pop().?;
            if (f.handle) |h| vm.values.incrRC(Pool.Index(.COMPILED_PROC){ .data = h }, -1);
        }
        // The brace's caller resumes after the brace and keeps owning its
        // handle, so it is popped, not released.
        std.debug.assert(vm.frames.items.len == c.frames_len + 1);
        vm.next = vm.frames.pop().?;

        vm.dropMapsFrom(c.maps_len);

        // The stack below the brace is intact; the callee's input and any
        // evaluation temporaries above it are abandoned.
        vm.stack.items.len = c.stack_len - 1;
        const fault = vm.fault orelse return error.PanicWithoutPayload;
        try pushBraceError(vm, c, fault);
        vm.fault = null;
        vm.status = .RUNNING;
    }

    /// pushBraceError pushes the Sum's case 1: the panic payload's AnyValue
    /// bits at bit 0 and tag 1 above them.
    fn pushBraceError(vm: *VM, c: Catch, fault: myc.AnyValue) !void {
        const buf = try vm.alloc.alloc(u8, nbytesOf(@as(u64, c.field_bits) + 1));
        errdefer vm.alloc.free(buf);
        @memset(buf, 0);
        var f = fault;
        const src = myc.asBytes(myc.AnyValue, &f);
        @memcpy(buf[0..src.len], src);
        const tag_bit = @as(u64, c.field_bits);
        buf[@intCast(tag_bit / 8)] |= @as(u8, 1) << @intCast(tag_bit % 8);
        const slot = try vm.values.misc.create(vm.alloc, buf);
        try vm.push(slot);
    }

    /// doEq pops b then a and pushes 1 when they are equal, else 0. Both
    /// operands share the static type, so they share a representation code.
    fn doEq(vm: *VM, data: Eq) !void {
        const b = try vm.pop();
        const a = try vm.pop();
        defer dropValue(vm, data.pool_code, a);
        defer dropValue(vm, data.pool_code, b);

        var equal = false;
        if (data.pool_code == .LIST) {
            const ea = vm.values.lists.get(a);
            const eb = vm.values.lists.get(b);
            equal = ea.elem_bits == eb.elem_bits and std.mem.eql(u8, ea.items.items, eb.items.items);
        } else if (data.bits <= 32) {
            equal = a == b;
        } else {
            const nbytes = nbytesOf(data.bits);
            const abuf = try vm.alloc.alloc(u8, nbytes);
            defer vm.alloc.free(abuf);
            const bbuf = try vm.alloc.alloc(u8, nbytes);
            defer vm.alloc.free(bbuf);
            @memset(abuf, 0);
            @memset(bbuf, 0);
            _ = try copyValueBytes(vm, data.pool_code, a, abuf);
            _ = try copyValueBytes(vm, data.pool_code, b, bbuf);
            equal = std.mem.eql(u8, abuf, bbuf);
        }
        try vm.push(@intFromBool(equal));
    }

    /// doArraySlot pops a runtime index then the array, and pushes the
    /// selected element (a dynamic PICK).
    fn doArraySlot(vm: *VM, data: ArraySlot) !void {
        const idx = try vm.pop();
        const raw = try vm.pop();
        defer dropValue(vm, data.pool_code, raw);
        if (idx >= data.len) return error.IndexOutOfBounds;

        const total_bits: u64 = @as(u64, data.elem_bits) * data.len;
        var word: [4]u8 = undefined;
        const src = try valueSlice(vm, data.pool_code, raw, total_bits, &word);

        const elem_bits: u64 = data.elem_bits;
        const rnbytes = nbytesOf(elem_bits);
        const beg = @as(u64, idx) * elem_bits;
        if (elem_bits <= 32) {
            var out: [4]u8 = .{ 0, 0, 0, 0 };
            pickBits(src, beg, elem_bits, out[0..rnbytes]);
            try vm.push(wordFromBytes(out[0..rnbytes]));
            return;
        }
        const buf = try vm.alloc.alloc(u8, rnbytes);
        pickBits(src, beg, elem_bits, buf);
        try pushValueOwned(vm, data.result_code, buf);
    }

    /// doSetSlot pops x, a runtime index, and the array, and pushes a copy of
    /// the array with that element replaced by x.
    fn doSetSlot(vm: *VM, data: SetSlot) !void {
        const vraw = try vm.pop();
        defer dropValue(vm, data.value_code, vraw);
        const idx = try vm.pop();
        const araw = try vm.pop();
        defer dropValue(vm, data.pool_code, araw);
        if (idx >= data.len) return error.IndexOutOfBounds;

        const total_bits: u64 = @as(u64, data.elem_bits) * data.len;
        const vbytes = try readBits(vm, data.value_code, vraw, data.elem_bits);
        defer vm.alloc.free(vbytes);

        const total_bytes = nbytesOf(total_bits);
        if (data.pool_code == .NO_POOL) {
            var out = wordBytes(araw);
            writeBitsAt(&out, @as(u64, idx) * data.elem_bits, data.elem_bits, vbytes);
            try vm.push(wordFromBytes(&out));
            return;
        }
        var scratch: [4]u8 = undefined;
        const src = try valueSlice(vm, data.pool_code, araw, total_bits, &scratch);
        const buf = try vm.alloc.alloc(u8, total_bytes);
        @memcpy(buf, src[0..total_bytes]);
        writeBitsAt(buf, @as(u64, idx) * data.elem_bits, data.elem_bits, vbytes);
        try pushValueOwned(vm, data.pool_code, buf);
    }

    /// doSetSlotOwned is doSetSlot for an array the lowerer proved single-use:
    /// the array's pooled slot is mutated in place and pushed, so no copy or
    /// alloc/free is needed. The ownership predicate guarantees the stack
    /// holds the only reference; the assert documents the invariant.
    fn doSetSlotOwned(vm: *VM, data: SetSlot) !void {
        const vraw = try vm.pop();
        defer dropValue(vm, data.value_code, vraw);
        const idx = try vm.pop();
        const araw = try vm.pop();
        if (idx >= data.len) return error.IndexOutOfBounds;

        const total_bits: u64 = @as(u64, data.elem_bits) * data.len;
        const vbytes = try readBits(vm, data.value_code, vraw, data.elem_bits);
        defer vm.alloc.free(vbytes);

        if (data.pool_code == .NO_POOL) {
            var out = wordBytes(araw);
            writeBitsAt(&out, @as(u64, idx) * data.elem_bits, data.elem_bits, vbytes);
            try vm.push(wordFromBytes(&out));
            return;
        }
        if (data.pool_code != .MISC) return error.NotImplemented;
        const total_bytes = nbytesOf(total_bits);
        std.debug.assert(vm.values.misc.values.items[araw].ref_count == 1);
        const entry = vm.values.misc.getPtr(araw);
        if (entry.*.len != total_bytes) return error.BadInstruction;
        writeBitsAt(@constCast(entry.*), @as(u64, idx) * data.elem_bits, data.elem_bits, vbytes);
        try vm.push(araw);
    }

    /// doSetField pops x and the product, and pushes a copy of the product
    /// with the field at bit offset `off` replaced by x.
    fn doSetField(vm: *VM, data: SetField) !void {
        const vraw = try vm.pop();
        defer dropValue(vm, data.value_code, vraw);
        const praw = try vm.pop();
        defer dropValue(vm, data.pool_code, praw);

        const vbytes = try readBits(vm, data.value_code, vraw, data.bits);
        defer vm.alloc.free(vbytes);

        if (data.pool_code == .NO_POOL) {
            var out = wordBytes(praw);
            writeBitsAt(&out, data.off, data.bits, vbytes);
            try vm.push(wordFromBytes(&out));
            return;
        }
        var scratch: [4]u8 = undefined;
        const src = try valueSlice(vm, data.pool_code, praw, @as(u64, data.off) + data.bits, &scratch);
        const buf = try vm.alloc.alloc(u8, src.len);
        @memcpy(buf, src);
        writeBitsAt(buf, data.off, data.bits, vbytes);
        try pushValueOwned(vm, data.pool_code, buf);
    }

    /// doSetFieldOwned is doSetField for a product the lowerer proved
    /// single-use: the product's pooled slot is mutated in place and pushed.
    fn doSetFieldOwned(vm: *VM, data: SetField) !void {
        const vraw = try vm.pop();
        defer dropValue(vm, data.value_code, vraw);
        const praw = try vm.pop();

        const vbytes = try readBits(vm, data.value_code, vraw, data.bits);
        defer vm.alloc.free(vbytes);

        if (data.pool_code == .NO_POOL) {
            var out = wordBytes(praw);
            writeBitsAt(&out, data.off, data.bits, vbytes);
            try vm.push(wordFromBytes(&out));
            return;
        }
        if (data.pool_code != .MISC) return error.NotImplemented;
        const need = nbytesOf(@as(u64, data.off) + data.bits);
        std.debug.assert(vm.values.misc.values.items[praw].ref_count == 1);
        const entry = vm.values.misc.getPtr(praw);
        if (entry.*.len < need) return error.BadInstruction;
        writeBitsAt(@constCast(entry.*), data.off, data.bits, vbytes);
        try vm.push(praw);
    }

    /// pushBits pushes `bits` bits at bit `beg` of src, in the pool `code`
    /// names (inline when at most a word wide). When `code` is LIST the
    /// extracted value is a canonical {ref, len} cell and `elem_bits` is the
    /// list's element width.
    fn pushBits(vm: *VM, code: Pool.Code, elem_bits: u24, src: []const u8, beg: u64, bits: u64) !void {
        const nbytes = nbytesOf(bits);
        if (bits <= 32) {
            var out: [4]u8 = .{ 0, 0, 0, 0 };
            pickBits(src, beg, bits, out[0..nbytes]);
            try vm.push(wordFromBytes(out[0..nbytes]));
            return;
        }
        const buf = try vm.alloc.alloc(u8, nbytes);
        pickBits(src, beg, bits, buf);
        if (code == .LIST) {
            defer vm.alloc.free(buf);
            try pushListCell(vm, elem_bits, buf);
        } else {
            try pushValueOwned(vm, code, buf);
        }
    }

    /// doFieldSum pops a sum and pushes the payload of case `tag`, erroring
    /// when the runtime tag differs (an inactive case has no value).
    fn doFieldSum(vm: *VM, func: *const Func, data: FieldSum) !void {
        if (data.typeidx >= func.metas.len) return error.BadInstruction;
        const meta = func.metas[data.typeidx];
        if (data.tag >= meta.sum_field_bits.len) return error.BadInstruction;

        const max_bits: u64 = meta.sum_max_bits;
        const field_bits: u64 = meta.sum_field_bits[@intCast(data.tag)];
        const sum_bits: u64 = max_bits + data.tag_bits;

        const raw = try vm.pop();
        defer dropValue(vm, meta.code, raw);
        var scratch: [4]u8 = undefined;
        const src = try valueSlice(vm, meta.code, raw, sum_bits, &scratch);

        var tag: u64 = 0;
        var i: u8 = 0;
        while (i < data.tag_bits) : (i += 1) {
            const bit = max_bits + i;
            const b = (src[@intCast(bit / 8)] >> @intCast(bit % 8)) & 1;
            if (b != 0) tag |= @as(u64, 1) << @intCast(i);
        }
        if (tag != data.tag) return error.InactiveSumField;
        try pushBits(vm, meta.sum_field_codes[@intCast(data.tag)], @intCast(meta.sum_field_list_bits[@intCast(data.tag)]), src, 0, field_bits);
    }

    /// doPostRun pops an Array[T, n], posts its packed bits keyed by Run[T]
    /// (0 when T carries no refs), and pushes the resulting Ref[Run[T]].
    fn doPostRun(vm: *VM, func: *const Func, data: PostRun) !void {
        if (data.typeidx >= func.metas.len) return error.BadInstruction;
        const meta = func.metas[data.typeidx];
        const io = vm.run_io;
        const bits: u64 = meta.bits;
        const nbytes = nbytesOf(bits);
        if (nbytes > stores.MAX_BLOB_SIZE) return error.BadInstruction;

        const raw = try vm.pop();
        defer dropValue(vm, meta.code, raw);

        // A MISC array already holds its canonical packed bytes in the pool,
        // so it can be posted directly.
        if (meta.code == .MISC) {
            const src = vm.values.misc.get(raw);
            if (src.len == nbytes) {
                const cid = try vm.store.post(io, meta.array_run_key, src);
                const slot = try vm.values.refs.create(vm.alloc, cid);
                errdefer vm.values.incrRC(Pool.Index(.REF){ .data = slot }, -1);
                try vm.push(slot);
                return;
            }
        }

        const buf = try vm.alloc.alloc(u8, @max(nbytes, 1));
        defer vm.alloc.free(buf);
        @memset(buf, 0);
        _ = try copyValueBytes(vm, meta.code, raw, buf[0..nbytes]);
        maskTail(buf, bits);

        const cid = try vm.store.post(io, meta.array_run_key, buf[0..nbytes]);
        const slot = try vm.values.refs.create(vm.alloc, cid);
        errdefer vm.values.incrRC(Pool.Index(.REF){ .data = slot }, -1);
        try vm.push(slot);
    }

    /// doWhich pops a sum and pushes its active tag as a 32-bit word.
    fn doWhich(vm: *VM, data: Which) !void {
        const total: u64 = @as(u64, data.max_bits) + data.tag_bits;
        const code: Pool.Code = if (total <= 32) .NO_POOL else .MISC;
        const raw = try vm.pop();
        defer dropValue(vm, code, raw);
        var scratch: [4]u8 = undefined;
        const src = try valueSlice(vm, code, raw, total, &scratch);
        var tag: u32 = 0;
        var i: u8 = 0;
        while (i < data.tag_bits) : (i += 1) {
            const bit = @as(u64, data.max_bits) + i;
            if (((src[@intCast(bit / 8)] >> @intCast(bit % 8)) & 1) != 0) tag |= @as(u32, 1) << @intCast(i);
        }
        try vm.push(tag);
    }

    /// pushListCell interns a canonical {ref: Ref[Run[T]], len: B32} cell as a
    /// LIST pool entry, loading its element blob from the store.
    fn pushListCell(vm: *VM, elem_bits: u24, cell: []const u8) !void {
        if (cell.len != myc.LIST_BITS / 8) return error.BadInstruction;
        const cid: u256 = @bitCast(cell[0 .. myc.REF_BITS / 8].*);
        const len = std.mem.readInt(u32, cell[myc.REF_BITS / 8 ..][0..4], .little);
        const nbytes: usize = @intCast(nbytesOf(@as(u64, len) * elem_bits));
        var items: std.ArrayList(u8) = .empty;
        errdefer items.deinit(vm.alloc);
        try items.resize(vm.alloc, nbytes);
        if (nbytes > 0) {
            const got = try vm.store.get(vm.run_io, cid, items.items);
            if (got != nbytes) return error.ShortRead;
        }
        const slot = try vm.values.lists.create(vm.alloc, .{ .items = items, .elem_bits = elem_bits });
        try vm.push(slot);
    }

    /// doListSlot pops a runtime index and the list, and pushes element `slot`.
    fn doListSlot(vm: *VM, data: ListSlot) !void {
        const idx = try vm.pop();
        const raw = try vm.pop();
        defer dropValue(vm, .LIST, raw);
        const entry = vm.values.lists.get(raw);
        if (entry.elem_bits < 8) return error.NotImplemented;
        const count: u64 = entry.count();
        if (idx >= count) return error.IndexOutOfBounds;

        const nbytes = nbytesOf(entry.elem_bits);
        const beg = @as(u64, idx) * entry.elem_bits;
        if (entry.elem_bits <= 32) {
            var out: [4]u8 = .{ 0, 0, 0, 0 };
            pickBits(entry.items.items, beg, entry.elem_bits, out[0..nbytes]);
            try vm.push(wordFromBytes(out[0..nbytes]));
            return;
        }
        const buf = try vm.alloc.alloc(u8, nbytes);
        if (data.result_code == .LIST) {
            defer vm.alloc.free(buf);
            pickBits(entry.items.items, beg, entry.elem_bits, buf);
            try pushListCell(vm, data.inner_bits, buf);
        } else {
            pickBits(entry.items.items, beg, entry.elem_bits, buf);
            try pushValueOwned(vm, data.result_code, buf);
        }
    }

    /// doListAppend pops x and the list, and pushes the list with x appended
    /// (copy-on-write when the entry is shared). A nested list x is flushed
    /// to the store and appended as its canonical {ref, len} cell.
    fn doListAppend(vm: *VM, func: *const Func, data: ListAppend) !void {
        const vraw = try vm.pop();
        defer dropValue(vm, data.value_code, vraw);
        const lraw = try vm.pop();
        var owned = true;
        errdefer if (owned) dropValue(vm, .LIST, lraw);

        const elem_bits = vm.values.lists.get(lraw).elem_bits;
        if (elem_bits < 8) return error.NotImplemented;
        const count: u64 = vm.values.lists.get(lraw).count();

        var cell: [myc.LIST_BITS / 8]u8 = undefined;
        var heap: ?[]u8 = null;
        defer if (heap) |h| vm.alloc.free(h);
        const vnew: []const u8 = if (data.value_code == .LIST) blk: {
            if (data.typeidx >= func.metas.len) return error.BadInstruction;
            const meta = func.metas[data.typeidx];
            const io = vm.run_io;
            if (meta.bits != elem_bits) return error.BadInstruction;
            const flushed = try vm.values.flushList(io, vm.store.wo(), meta.list_run_key, .{ .data = vraw });
            var cid = flushed.ref.cid;
            @memcpy(cell[0 .. myc.REF_BITS / 8], std.mem.asBytes(&cid));
            std.mem.writeInt(u32, cell[myc.REF_BITS / 8 ..][0..4], flushed.len, .little);
            break :blk cell[0..];
        } else blk: {
            heap = try readBits(vm, data.value_code, vraw, elem_bits);
            break :blk heap.?;
        };

        const new_nbytes: usize = @intCast(nbytesOf((count + 1) * elem_bits));
        const shared = vm.values.lists.values.items[lraw].ref_count > 1;
        if (shared) {
            var items: std.ArrayList(u8) = .empty;
            errdefer items.deinit(vm.alloc);
            try items.appendSlice(vm.alloc, vm.values.lists.get(lraw).items.items);
            try items.resize(vm.alloc, new_nbytes);
            writeBitsAt(items.items, count * elem_bits, elem_bits, vnew);
            // resize leaves new bytes uninitialized; zero the padding above
            // the last element.
            maskTail(items.items, (count + 1) * elem_bits);
            const slot = try vm.values.lists.create(vm.alloc, .{ .items = items, .elem_bits = elem_bits });
            owned = false;
            dropValue(vm, .LIST, lraw);
            try vm.push(slot);
        } else {
            const entry = vm.values.lists.getPtr(lraw);
            try entry.items.resize(vm.alloc, new_nbytes);
            writeBitsAt(entry.items.items, count * elem_bits, elem_bits, vnew);
            maskTail(entry.items.items, (count + 1) * elem_bits);
            owned = false;
            try vm.push(lraw);
        }
    }

    /// doListConcat pops an array of n {ref, len} list cells and pushes the
    /// concatenated list.
    fn doListConcat(vm: *VM, data: ListConcat) !void {
        const raw = try vm.pop();
        defer dropValue(vm, .MISC, raw);
        if (data.elem_bits < 8) return error.NotImplemented;
        var scratch: [4]u8 = undefined;
        const bits = @as(u64, data.n) * myc.LIST_BITS;
        const src = try valueSlice(vm, .MISC, raw, bits, &scratch);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(vm.alloc);
        var total_count: u64 = 0;
        var i: u32 = 0;
        while (i < data.n) : (i += 1) {
            const off: usize = @as(usize, i) * (myc.LIST_BITS / 8);
            const cid: u256 = @bitCast(src[off..][0..32].*);
            const len = std.mem.readInt(u32, src[off + myc.REF_BITS / 8 ..][0..4], .little);
            if (len == 0) continue;
            const nbytes: usize = @intCast(nbytesOf(@as(u64, len) * data.elem_bits));
            const buf = try vm.alloc.alloc(u8, nbytes);
            defer vm.alloc.free(buf);
            const got = try vm.store.get(vm.run_io, cid, buf);
            if (got != nbytes) return error.ShortRead;
            try out.resize(vm.alloc, @intCast(nbytesOf((total_count + len) * data.elem_bits)));
            writeBitsAt(out.items, total_count * data.elem_bits, @as(u64, len) * data.elem_bits, buf);
            total_count += len;
        }
        // resize leaves new bytes uninitialized; zero the padding above the
        // last element.
        maskTail(out.items, total_count * data.elem_bits);
        const slot = try vm.values.lists.create(vm.alloc, .{ .items = out, .elem_bits = data.elem_bits });
        try vm.push(slot);
    }

    /// doListInit pops a canonical {ref, len} cell and interns it as a LIST
    /// pool entry.
    fn doListInit(vm: *VM, data: ListInit) !void {
        const raw = try vm.pop();
        defer dropValue(vm, .MISC, raw);
        var scratch: [4]u8 = undefined;
        const cell = try valueSlice(vm, .MISC, raw, myc.LIST_BITS, &scratch);
        try pushListCell(vm, data.elem_bits, cell);
    }

    /// doListCell pops a LIST entry, flushes its element bytes to the store
    /// under the Run[T] key, and pushes the canonical {ref, len} cell.
    fn doListCell(vm: *VM, func: *const Func, data: ListType) !void {
        if (data.typeidx >= func.metas.len) return error.BadInstruction;
        const meta = func.metas[data.typeidx];
        const io = vm.run_io;
        const want_bits: u24 = std.math.cast(u24, meta.list_elem_bits) orelse return error.BadInstruction;

        const raw = try vm.pop();
        defer dropValue(vm, .LIST, raw);
        const entry = vm.values.lists.get(raw);
        if (entry.elem_bits != want_bits) return error.BadInstruction;
        if (entry.elem_bits < 8) return error.NotImplemented;
        const item_cid = try vm.store.post(io, meta.list_run_key, entry.items.items);
        var cell: [myc.LIST_BITS / 8]u8 = undefined;
        @memcpy(cell[0 .. myc.REF_BITS / 8], std.mem.asBytes(&item_cid));
        std.mem.writeInt(u32, cell[myc.REF_BITS / 8 ..][0..4], entry.count(), .little);
        try pushValue(vm, .MISC, &cell);
    }

    /// doMapInit starts a MAP loop: it pops the input array, builds the map
    /// state, and pushes it onto the VM's map stack. The
    /// map_next/body/map_collect loop that follows consumes it; the state
    /// stays on the stack across any IO suspension until the loop ends.
    fn doMapInit(vm: *VM, func: *const Func, data: Map) !void {
        if (data.array_typeidx >= func.metas.len or data.out_typeidx >= func.metas.len) return error.BadInstruction;
        const ameta = func.metas[data.array_typeidx];
        const ometa = func.metas[data.out_typeidx];
        if (@as(u64, ameta.bits) > stores.MAX_BLOB_SIZE * 8) return error.BadInstruction;
        if (ameta.array_elem_code == .LIST and ameta.array_elem_list_bits < 8) return error.NotImplemented;
        if (ometa.code == .LIST and ometa.list_elem_bits < 8) return error.NotImplemented;
        const total_bits: u64 = @as(u64, ometa.bits) * ameta.array_len;
        if (total_bits > stores.MAX_BLOB_SIZE * 8) return error.BadInstruction;

        const araw = try vm.pop();
        const m = try vm.alloc.create(VM.MapState);
        // The state owns the array reference from here on; every failure below
        // releases it again.
        m.* = .{
            .array_code = if (ameta.bits <= 32) .NO_POOL else .MISC,
            .array_raw = araw,
            .array_total_bits = ameta.bits,
            .elem_bits = ameta.array_elem_bits,
            .elem_code = ameta.array_elem_code,
            .elem_list_bits = ameta.array_elem_list_bits,
            .out_bits = ometa.bits,
            .out_code = ometa.code,
            .out_list_key = ometa.list_run_key,
            .n = ameta.array_len,
            .i = 0,
            .out = &.{},
        };
        m.out = vm.alloc.alloc(u8, @max(nbytesOf(total_bits), 1)) catch |e| {
            mapRelease(vm, m);
            vm.alloc.destroy(m);
            return e;
        };
        @memset(m.out, 0);
        vm.maps.append(vm.alloc, m) catch |e| {
            mapRelease(vm, m);
            vm.alloc.destroy(m);
            return e;
        };
    }

    /// doMapNext is the loop head: once the array is exhausted it pushes the
    /// mapped array, releases the state, and jumps to the loop exit
    /// (`done_delta`); otherwise it falls through into the scope body.
    fn doMapNext(vm: *VM, done_delta: i32) !i32 {
        if (vm.maps.items.len == 0) return error.BadInstruction;
        const m = vm.maps.items[vm.maps.items.len - 1];
        if (m.i >= m.n) {
            try mapFinish(vm, m);
            return done_delta;
        }
        return 1;
    }

    /// doMapCurrent pushes a copy of the current element of the map `depth`
    /// levels down the map stack, in that map's element representation. It
    /// lowers each reference to a MAP_ENTER inside its scope.
    fn doMapCurrent(vm: *VM, data: MapCurrent) !void {
        if (data.depth >= vm.maps.items.len) return error.BadInstruction;
        const m = vm.maps.items[vm.maps.items.len - 1 - data.depth];
        try mapElement(vm, m);
    }

    /// doMapCollect pops the scope body's result, accumulates it into the
    /// output, and returns the payload delta back to the loop head. A body
    /// that suspended on IO resumes here through its caller continuation.
    fn doMapCollect(vm: *VM, data: MapCollect) !i32 {
        if (vm.maps.items.len == 0) return error.BadInstruction;
        const m = vm.maps.items[vm.maps.items.len - 1];
        try mapAccumulate(vm, m);
        return data.back;
    }

    /// mapElement pushes element m.i in the element representation.
    fn mapElement(vm: *VM, m: *VM.MapState) !void {
        var scratch: [4]u8 = undefined;
        const src = try valueSlice(vm, m.array_code, m.array_raw, m.array_total_bits, &scratch);
        const beg = @as(u64, m.i) * m.elem_bits;
        if (m.elem_code == .LIST) {
            const nbytes = nbytesOf(m.elem_bits);
            const buf = try vm.alloc.alloc(u8, nbytes);
            defer vm.alloc.free(buf);
            pickBits(src, beg, m.elem_bits, buf);
            const inner_bits: u24 = std.math.cast(u24, m.elem_list_bits) orelse return error.BadInstruction;
            try pushListCell(vm, inner_bits, buf);
        } else {
            const buf = try vm.alloc.alloc(u8, @max(nbytesOf(m.elem_bits), 1));
            pickBits(src, beg, m.elem_bits, buf);
            try pushValueOwned(vm, m.elem_code, buf);
        }
    }

    /// mapAccumulate pops the last application's result, converts it to its
    /// canonical bits, and writes it into the output at element m.i.
    fn mapAccumulate(vm: *VM, m: *VM.MapState) !void {
        const raw = try vm.pop();
        const off = @as(u64, m.i) * m.out_bits;
        if (m.out_code == .LIST) {
            defer vm.values.incrRC(Pool.Index(.LIST){ .data = raw }, -1);
            const cell = try vm.values.flushList(vm.run_io, vm.store.wo(), m.out_list_key, .{ .data = raw });
            var c = cell;
            writeBitsAt(m.out, off, m.out_bits, myc.asBytes(myc.List(myc.Opaque), &c));
            m.i += 1;
            return;
        }
        defer vm.values.incrCode(m.out_code, raw, -1);
        const nbytes = nbytesOf(m.out_bits);
        var stack: [4]u8 = undefined;
        var heap: ?[]u8 = null;
        defer if (heap) |h| vm.alloc.free(h);
        var buf: []u8 = &stack;
        if (nbytes > stack.len) {
            heap = try vm.alloc.alloc(u8, nbytes);
            buf = heap.?;
        }
        @memset(buf[0..nbytes], 0);
        _ = try copyValueBytes(vm, m.out_code, raw, buf[0..nbytes]);
        writeBitsAt(m.out, off, m.out_bits, buf);
        m.i += 1;
    }

    /// mapFinish pushes the completed Array[U, n] and releases the map state,
    /// unlinking it from the map stack.
    fn mapFinish(vm: *VM, m: *VM.MapState) !void {
        const total: u64 = @as(u64, m.out_bits) * m.n;
        maskTail(m.out, total);
        if (total <= 32) {
            vm.push(wordFromBytes(m.out[0..nbytesOf(total)])) catch |e| {
                mapDestroy(vm, m);
                return e;
            };
            vm.alloc.free(m.out);
            m.out = &.{};
        } else {
            pushValueOwned(vm, .MISC, m.out) catch |e| {
                // pushValueOwned frees a misc buffer that it cannot store.
                m.out = &.{};
                mapDestroy(vm, m);
                return e;
            };
            m.out = &.{};
        }
        mapDestroy(vm, m);
    }

    /// mapRelease releases the references and buffers a map state owns. It
    /// does not unlink the state from vm.maps.
    fn mapRelease(vm: *VM, m: *VM.MapState) void {
        if (m.array_code == .MISC) vm.values.incrCode(m.array_code, m.array_raw, -1);
        if (m.out.len > 0) vm.alloc.free(m.out);
    }

    /// mapDestroy releases a map state and destroys it, unlinking it from
    /// vm.maps first. The state is always the top of the map stack.
    fn mapDestroy(vm: *VM, m: *VM.MapState) void {
        for (vm.maps.items, 0..) |x, k| {
            if (x == m) {
                _ = vm.maps.swapRemove(k);
                break;
            }
        }
        mapRelease(vm, m);
        vm.alloc.destroy(m);
    }

    /// valueSlice returns the value's bytes: the scratch word for NO_POOL, or
    /// the pool entry's bytes for MISC. bits is the minimum width the caller
    /// needs.
    fn valueSlice(vm: *VM, code: Pool.Code, raw: u32, bits: u64, scratch: *[4]u8) ![]const u8 {
        switch (code) {
            .NO_POOL => {
                scratch.* = wordBytes(raw);
                if (bits > 32) return error.BadInstruction;
                return scratch[0..];
            },
            .MISC => {
                const src = vm.values.misc.get(raw);
                if (bits > @as(u64, src.len) * 8) return error.BadInstruction;
                return src;
            },
            else => return error.NotImplemented,
        }
    }

    /// readBits copies a value's low `bits` bits into a fresh buffer.
    fn readBits(vm: *VM, code: Pool.Code, raw: u32, bits: u64) ![]u8 {
        const nbytes = nbytesOf(bits);
        const buf = try vm.alloc.alloc(u8, @max(nbytes, 1));
        @memset(buf, 0);
        _ = try copyValueBytes(vm, code, raw, buf[0..nbytes]);
        maskTail(buf, bits);
        return buf;
    }

    /// doLoad pops a ref, reads its value's bits from the store, and pushes
    /// the value in the pool `data.pool_code` names. The lowerer derives
    /// pool_code and bitlen from the loaded value's static type, so NO_POOL
    /// means the value fits in a word.
    fn doLoad(vm: *VM, data: Load) !void {
        // A Ref value is a cid; the stack holds it as a refs-pool index.
        const raw = try vm.pop();
        defer vm.values.incrRC(Pool.Index(.REF){ .data = raw }, -1);
        const cid = vm.values.refs.get(raw);

        const bitlen: u64 = data.bitlen;
        const nbytes = nbytesOf(bitlen);
        if (nbytes > stores.MAX_BLOB_SIZE) return error.BadInstruction;
        const io = vm.run_io;
        const buf = try vm.alloc.alloc(u8, @max(nbytes, 1));
        @memset(buf, 0);
        if (nbytes > 0) {
            const got = vm.store.get(io, cid, buf[0..nbytes]) catch |err| {
                vm.alloc.free(buf);
                return err;
            };
            if (got != nbytes) {
                vm.alloc.free(buf);
                return error.ShortRead;
            }
        }
        // Zero the padding above bitlen so the value is canonical.
        maskTail(buf, bitlen);
        if (data.pool_code == .LIST) {
            pushListCell(vm, data.elem_bits, buf[0..nbytes]) catch |err| {
                vm.alloc.free(buf);
                return err;
            };
            vm.alloc.free(buf);
            return;
        }
        try pushValueOwned(vm, data.pool_code, buf);
    }
};

/// codeFor maps a value type to the pool holding its canonical
/// representation. Types that fit in a stack word have no pool.
pub fn codeFor(ty: myc.DynType, bits: myc.Size) Pool.Code {
    if (bits <= 32) return .NO_POOL;
    return switch (ty) {
        .list => .LIST,
        .ref => .REF,
        .lazy, .proc => .ANYPROG,
        .any_value => .ANYVALUE,
        .any_type => .ANYTYPE,
        .any_lazy => .ANYLAZY,
        else => .MISC,
    };
}

/// dropRaw releases one reference to the value `raw`, represented by `code`.
pub fn dropRaw(vm: *VM, code: Pool.Code, raw: u32) void {
    switch (code) {
        .NO_POOL => {},
        .MISC => vm.values.incrRC(Pool.Index(.MISC){ .data = raw }, -1),
        .REF => vm.values.incrRC(Pool.Index(.REF){ .data = raw }, -1),
        .LIST => vm.values.incrRC(Pool.Index(.LIST){ .data = raw }, -1),
        .ANYPROG => vm.values.incrRC(Pool.Index(.ANYPROG){ .data = raw }, -1),
        .ANYVALUE => vm.values.incrRC(Pool.Index(.ANYVALUE){ .data = raw }, -1),
        .ANYTYPE => vm.values.incrRC(Pool.Index(.ANYTYPE){ .data = raw }, -1),
        .ANYLAZY => vm.values.incrRC(Pool.Index(.ANYLAZY){ .data = raw }, -1),
        else => {},
    }
}

/// TypeMeta is the runtime metadata for one entry of Func.types, computed once
/// at translation time. Handlers read it instead of resolving the AnyType
/// against a store on every execution.
pub const TypeMeta = struct {
    /// Canonical bit width of the type.
    bits: u32 = 0,
    /// Pool holding a value's canonical representation.
    code: Pool.Code = .NO_POOL,
    /// Store key a posted value of this type uses: 0 unless the type carries
    /// refs, in which case it is the type descriptor's cid.
    store_key: stores.CID = 0,
    /// List[T]: T's bit width.
    list_elem_bits: u32 = 0,
    /// List[T]: the Run[T] store key used when flushing (0 when T has no refs).
    list_run_key: stores.CID = 0,
    /// Array[T, n]: the Run[T] store key used by post_run (0 when T has none).
    array_run_key: stores.CID = 0,
    /// Array[T, n]: n, and T's width and canonical representation. When T is
    /// a List, array_elem_list_bits is that list's element width.
    array_len: u32 = 0,
    array_elem_bits: u32 = 0,
    array_elem_code: Pool.Code = .NO_POOL,
    array_elem_list_bits: u32 = 0,
    /// Sum: width of the widest case, plus the per-case widths and codes.
    sum_max_bits: u32 = 0,
    sum_field_bits: []const u32 = &.{},
    sum_field_codes: []const Pool.Code = &.{},
    /// Sum: for each case whose code is LIST, the list's element width.
    sum_field_list_bits: []const u32 = &.{},

    pub fn deinit(self: TypeMeta, alloc: std.mem.Allocator) void {
        if (self.sum_field_bits.len > 0) alloc.free(self.sum_field_bits);
        if (self.sum_field_codes.len > 0) alloc.free(self.sum_field_codes);
        if (self.sum_field_list_bits.len > 0) alloc.free(self.sum_field_list_bits);
    }

    /// compute resolves `at` and records everything the handlers need. Run
    /// descriptor keys are minted into `wo`.
    pub fn compute(io: std.Io, alloc: std.mem.Allocator, reads: stores.RO, wo: stores.WO, at: myc.AnyType) !TypeMeta {
        var mt = myc.ManagedType.init(io, alloc, reads, at) catch return error.NotImplemented;
        defer mt.deinit();
        const bits = mt.x.sizeOf(io, alloc, reads) catch return error.NotImplemented;

        var meta: TypeMeta = .{};
        meta.bits = std.math.cast(u32, bits) orelse return error.NotImplemented;
        meta.code = codeFor(mt.x, bits);
        if (mt.x.containsRefs(io, alloc, reads) catch return error.NotImplemented) {
            meta.store_key = at.ref.cid;
        }
        switch (mt.x) {
            .list => |l| {
                var et = myc.ManagedType.init(io, alloc, reads, l.elem) catch return error.NotImplemented;
                defer et.deinit();
                const eb = et.x.sizeOf(io, alloc, reads) catch return error.NotImplemented;
                meta.list_elem_bits = std.math.cast(u32, eb) orelse return error.NotImplemented;
                if (et.x.containsRefs(io, alloc, reads) catch return error.NotImplemented) {
                    meta.list_run_key = (try myc.AnyType.initDyn(io, wo, .{ .run = .{ .elem = l.elem } })).ref.cid;
                }
            },
            .array => |a| {
                var et = myc.ManagedType.init(io, alloc, reads, a.elem) catch return error.NotImplemented;
                defer et.deinit();
                const eb = et.x.sizeOf(io, alloc, reads) catch return error.NotImplemented;
                meta.array_len = a.len;
                meta.array_elem_bits = std.math.cast(u32, eb) orelse return error.NotImplemented;
                meta.array_elem_code = codeFor(et.x, eb);
                if (et.x == .list) {
                    var it = myc.ManagedType.init(io, alloc, reads, et.x.list.elem) catch return error.NotImplemented;
                    defer it.deinit();
                    const ib = it.x.sizeOf(io, alloc, reads) catch return error.NotImplemented;
                    meta.array_elem_list_bits = std.math.cast(u32, ib) orelse return error.NotImplemented;
                }
                if (et.x.containsRefs(io, alloc, reads) catch return error.NotImplemented) {
                    meta.array_run_key = (try myc.AnyType.initDyn(io, wo, .{ .run = .{ .elem = a.elem } })).ref.cid;
                }
            },
            .sum => |fields| {
                const fbits = try alloc.alloc(u32, fields.len);
                errdefer alloc.free(fbits);
                const fcodes = try alloc.alloc(Pool.Code, fields.len);
                errdefer alloc.free(fcodes);
                const flbits = try alloc.alloc(u32, fields.len);
                errdefer alloc.free(flbits);
                var max_bits: u32 = 0;
                for (fields, 0..) |f, i| {
                    var ft = myc.ManagedType.init(io, alloc, reads, f) catch return error.NotImplemented;
                    defer ft.deinit();
                    const fb = ft.x.sizeOf(io, alloc, reads) catch return error.NotImplemented;
                    fbits[i] = std.math.cast(u32, fb) orelse return error.NotImplemented;
                    fcodes[i] = codeFor(ft.x, fb);
                    flbits[i] = 0;
                    if (fcodes[i] == .LIST) {
                        var it = myc.ManagedType.init(io, alloc, reads, ft.x.list.elem) catch return error.NotImplemented;
                        defer it.deinit();
                        const ib = it.x.sizeOf(io, alloc, reads) catch return error.NotImplemented;
                        flbits[i] = std.math.cast(u32, ib) orelse return error.NotImplemented;
                    }
                    max_bits = @max(max_bits, fbits[i]);
                }
                meta.sum_max_bits = max_bits;
                meta.sum_field_bits = fbits;
                meta.sum_field_codes = fcodes;
                meta.sum_field_list_bits = flbits;
            },
            else => {},
        }
        return meta;
    }
};

/// popAnyValue pops the value on top of the stack and returns it boxed as an
/// AnyValue tagged `out_at`. The descriptor's runtime metadata (pool code, bit
/// width, store key, and, for a List, the element width and Run key) is
/// resolved here because a top-level lazy eval has no Func type table to read
/// it from. An AnyValue output is already the boxed result and is returned
/// directly; every other kind is copied into its canonical bytes and posted.
pub fn popAnyValue(vm: *VM, io: std.Io, out_at: myc.AnyType) !myc.AnyValue {
    var read_chain = [2]stores.RO{ vm.store.ro(), vm.domain.translator.memRO() };
    const chain: []const stores.RO = &read_chain;
    const reads = stores.unionRO(&chain);
    var meta = try TypeMeta.compute(io, vm.alloc, reads, vm.store.wo(), out_at);
    defer meta.deinit(vm.alloc);

    const raw = try vm.pop();
    defer dropRaw(vm, meta.code, raw);
    switch (meta.code) {
        .ANYVALUE => return vm.values.anyvalues.get(raw),
        .LIST => {
            const entry = vm.values.lists.get(raw);
            const want_bits: u24 = std.math.cast(u24, meta.list_elem_bits) orelse return error.BadInstruction;
            if (entry.elem_bits != want_bits) return error.BadInstruction;
            if (entry.elem_bits < 8) return error.NotImplemented;
            const item_cid = try vm.store.post(io, meta.list_run_key, entry.items.items);
            var cell: [myc.LIST_BITS / 8]u8 = undefined;
            @memcpy(cell[0 .. myc.REF_BITS / 8], std.mem.asBytes(&item_cid));
            std.mem.writeInt(u32, cell[myc.REF_BITS / 8 ..][0..4], entry.count(), .little);
            const cid = try vm.store.post(io, meta.store_key, &cell);
            return .{ .ref = .{ .cid = cid }, ._type = out_at };
        },
        else => {
            const nbytes = IX.nbytesOf(meta.bits);
            const buf = try vm.alloc.alloc(u8, @max(nbytes, 1));
            defer vm.alloc.free(buf);
            @memset(buf, 0);
            _ = try IX.copyValueBytes(vm, meta.code, raw, buf[0..nbytes]);
            const cid = try vm.store.post(io, meta.store_key, buf[0..nbytes]);
            return .{ .ref = .{ .cid = cid }, ._type = out_at };
        },
    }
}

/// Catch is one live BRACE_APPLY fault boundary: where to resume and how to
/// build the Sum result when the callee faults or completes.
pub const Catch = struct {
    /// frames_len is vm.frames.items.len when the brace was entered.
    frames_len: u32,
    /// maps_len is vm.maps.items.len when the brace was entered; map loops
    /// abandoned by an unwind are dropped down to it.
    maps_len: u32,
    /// stack_len is the data-stack depth a completed call leaves: the result
    /// slot is stack_len - 1 (the callee's input slot).
    stack_len: u32,
    /// field_bits is the Sum's payload width: max(out_bits, ANY_VALUE_BITS).
    field_bits: u32,
    /// out_code/out_bits describe the callee's declared output (case 0).
    out_code: Pool.Code,
    out_bits: u32,
    /// out_typeidx indexes func's type table and names the output type (used
    /// to flush a List result).
    out_typeidx: u32,
    /// func is the function containing the BRACE_APPLY instruction.
    func: *const Func,
};

// Func is a slice of IX, and a callback to run them all.
// Func is an implementation of STF
pub const Func = struct {
    /// data holds the program's data-section value bytes. The `data`
    /// instruction pushes them in the representation `data_code` names
    /// (NO_POOL when they fit in a word). Empty for a data-less program.
    data: []const u8 = &.{},
    data_code: Pool.Code = .NO_POOL,
    /// data_elem_bits is the element width when data_code is LIST: the data
    /// bytes are then a canonical {ref, len} cell and pushed as a list.
    data_elem_bits: u24 = 0,
    /// has_input is true for a proc program: run moves the frame's input from
    /// the data stack into vm.inputs at entry, and drops its reference at
    /// exit. Lazies have no input.
    has_input: bool = false,
    /// input_code is the declared input type's canonical representation.
    input_code: Pool.Code = .NO_POOL,
    /// types is the table type indices in the instruction stream refer to.
    /// The entries are AnyTypes whose descriptor closures live in the store
    /// the Func was compiled against (the translator's store).
    types: []const myc.AnyType = &.{},
    /// metas is the precomputed runtime metadata for `types`, parallel to it.
    metas: []const TypeMeta = &.{},
    /// local_codes names the representation of each frame local slot, for
    /// releasing its pooled value when the frame finishes.
    local_codes: []const Pool.Code = &.{},
    /// ixs are compiled instructions from the nodes of the myc.AnyProg
    /// they do not correspond 1:1, and as much information is discarded
    /// as possible.
    ixs: []const IX,

    pub fn run(vm: *VM, userdata: *const anyopaque) anyerror!void {
        const self: *const Func = @ptrCast(@alignCast(userdata));
        // next names the start pc and frame base (a proc's input index on the
        // data stack; INPUT copies it via this base). A lazy has no input.
        // Reading them from next lets a frame suspended on IO resume instead
        // of restarting.
        try self.runFrom(vm, vm.next.pc, vm.next.base);
    }

    fn runFrom(self: *const Func, vm: *VM, start_pc: usize, base: usize) anyerror!void {
        var pc: usize = start_pc;
        while (pc < self.ixs.len) {
            // A nested callee can leave the VM waiting on IO; its caller's
            // remaining instructions wait with it.
            if (vm.status != .RUNNING) return;
            const ix = self.ixs[pc];
            const delta = try ix.do(vm, self, pc, base);
            const next = @as(isize, @intCast(pc)) + delta;
            if (next < 0) return error.BadJump;
            pc = @intCast(next);
        }
        // A suspension on the last instruction exits the loop without hitting
        // the status check above; only a RUNNING function has completed.
        if (vm.status != .RUNNING) return;
        self.finish(vm, base);
    }

    /// finish retires the frame: the input at `base` (for a proc) and any
    /// frame locals are released, and the result is moved down over the
    /// input. Every completion (inline through apply, or resumed by run)
    /// therefore leaves the caller one result in place of the input it
    /// supplied.
    fn finish(self: *const Func, vm: *VM, base: usize) void {
        if (self.has_input) {
            // A malformed program can end an empty frame; leave the stack
            // alone rather than corrupting it.
            if (vm.stack.items.len <= base) return;
            const input = vm.stack.items[base];
            dropRaw(vm, self.input_code, input);
        }
        if (vm.stack.items.len == 0) return;
        const result = vm.stack.items[vm.stack.items.len - 1];
        const local_start = base + @as(usize, if (self.has_input) 1 else 0);
        for (self.local_codes, 0..) |code, s| {
            const idx = local_start + s * 2;
            if (idx + 1 >= vm.stack.items.len) break;
            if (vm.stack.items[idx] != 0) dropRaw(vm, code, vm.stack.items[idx + 1]);
        }
        if (base < vm.stack.items.len) vm.stack.items[base] = result;
        vm.stack.items.len = base + 1;
    }
};
