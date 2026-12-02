const std = @import("std");
const myc = @import("mycelium.zig");
const isa = @import("isa.zig");

const I = isa.I;
const I0 = isa.I0;
const I1 = isa.I1;
const I2 = isa.I2;
const I3 = isa.I3;

const Self = @This();

arena: std.heap.ArenaAllocator,
/// list holds the emitted instruction slots; it grows geometrically.
list: std.ArrayList(u32) = .empty,
_data: ?myc.AnyValue = null,

pub fn init(alloc: std.mem.Allocator) Self {
    return .{ .arena = std.heap.ArenaAllocator.init(alloc) };
}

pub fn deinit(self: *Self) void {
    self.list.deinit(self.arena.allocator());
    self.arena.deinit();
}

pub fn setData(self: *Self, d: myc.AnyValue) void {
    self._data = d;
}

pub fn unsetData(self: *Self) void {
    self._data = null;
}

/// flush serializes the program into a byte blob (the optional `AnyValue` data
/// bytes followed by the 4-byte instruction slots) and posts it, returning the
/// content-addressed AnyProg. A builder with no data posts a data-less program:
/// the blob is just the instruction slots, keyed with 0, and `has_data` is
/// false (matching AnyProg.sync). The blob is allocated from the builder's
/// arena, so it lives until `deinit`.
pub fn flush(self: *@This(), io: std.Io, s: myc.WO) !myc.AnyProg {
    const prog_data = self._data;
    const av_size: usize = if (prog_data != null) myc.ANY_VALUE_BYTES else 0;
    const n: usize = self.list.items.len;
    const total = av_size + n * @sizeOf(u32);
    const buf = try self.arena.allocator().alloc(u8, total);
    if (prog_data) |d| {
        var dv = d;
        @memcpy(buf[0..av_size], std.mem.asBytes(&dv)[0..av_size]);
    }
    @memcpy(buf[av_size..total], std.mem.sliceAsBytes(self.list.items));
    const values = @import("values.zig");
    const sk: myc.CID = if (prog_data != null)
        try values.AnyProg.progStoreKey(@intCast(n), io, s)
    else
        0;
    const ref_cid = try s.post(io, sk, buf);
    return myc.AnyProg{
        .ref = .{ .cid = ref_cid },
        .len = @intCast(n),
        .has_data = prog_data != null,
    };
}

pub fn flushProc(self: *@This(), comptime In: type, comptime Out: type, io: std.Io, s: myc.WO) !myc.Proc(In, Out) {
    const any_prog = try self.flush(io, s);
    return myc.Proc(In, Out){ .prog = any_prog };
}

pub fn flushLazy(self: *@This(), comptime Out: type, io: std.Io, s: myc.WO) !myc.Lazy(Out) {
    const any_prog = try self.flush(io, s);
    return myc.Lazy(Out){ .prog = any_prog };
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
    try self.list.append(self.arena.allocator(), encode(ins));
}

/// len returns the number of instruction slots emitted so far.
pub fn len(self: *const @This()) u32 {
    return @intCast(self.list.items.len);
}

pub fn at(self: *@This(), idx: Node) !I {
    if (idx >= self.len()) {
        return error.NodeDoesNotExist;
    }
    return decode(self.list.items[idx]);
}

fn rel8(self: *@This(), abs: Node) !u8 {
    _ = try self.at(abs);
    const curr = self.len();
    const diff = curr - 1 - abs;
    return std.math.cast(u8, diff) orelse error.OffsetTooLarge;
}

fn rel24(self: *@This(), abs: Node) !u24 {
    _ = try self.at(abs);
    const curr = self.len();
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
    if (self.len() - 1 - abs <= 255) return abs;
    return self.identity(abs);
}

/// array builds a new array containing all of vals, which must
/// have the same type.
pub fn array(self: *@This(), vals: []const Node) !Node {
    return self.bundle(.ARRAY, vals);
}

/// product builds a new product containing all of vals, which may have any type.
pub fn product(self: *@This(), vals: []const Node) !Node {
    return self.bundle(.PRODUCT, vals);
}

/// bundle creates a bundle node for `vals`: a begin node, an IDENTITY
/// content node per value (each referencing its source node), and a
/// matching end node. The end node is returned, since it carries the
/// type of the bundle as a whole.
fn bundle(self: *@This(), mode: I0.Bundle.Mode, vals: []const Node) !Node {
    const n: u26 = @intCast(vals.len);
    // begin
    try self.emitBundle(.{ .is_end = false, .mode = mode, .len = n });
    // contents
    for (vals) |node| {
        const arg = try self.rel24(node);
        try self.emit(.{
            .i1 = .{ .op = .IDENTITY, .arg0 = arg },
        });
    }
    // end
    try self.emitBundle(.{ .is_end = true, .mode = mode, .len = n });
    return self.len() - 1;
}

fn emitBundle(self: *@This(), b: I0.Bundle) !void {
    try self.emit(.{
        .i0 = .{ .class = .BUNDLE, .payload = .{ .bundle = b } },
    });
}

/// cast retypes `val` as the type named by the statically-resolved type
/// descriptor `ty`, without changing its bits. See I2.op.CAST.
pub fn cast(self: *@This(), ty: u32, val: u32) !Node {
    const e_ty = try self.ensureNear(ty);
    const e_val = try self.ensureNear(val);
    const r_ty = try self.rel8(e_ty);
    const r_val = try self.rel8(e_val);
    try self.emit(I{ .i2 = I2{ .op = .CAST, .arg0 = r_ty, .arg1 = r_val } });
    return self.len() - 1;
}

/// castDyn reinterprets `val` as the type named by the statically-resolved
/// type descriptor `ty` and inserts a runtime check of the result. See
/// I2.op.CAST_DYN.
pub fn castDyn(self: *@This(), ty: u32, val: u32) !Node {
    const e_ty = try self.ensureNear(ty);
    const e_val = try self.ensureNear(val);
    const r_ty = try self.rel8(e_ty);
    const r_val = try self.rel8(e_val);
    try self.emit(I{ .i2 = I2{ .op = .CAST_DYN, .arg0 = r_ty, .arg1 = r_val } });
    return self.len() - 1;
}

fn emitSpecial(self: *@This(), s: I0.Special) !void {
    try self.emit(I{ .i0 = I0{ .class = .SPECIAL, .payload = .{ .special = s } } });
}

pub fn input(self: *@This()) !Node {
    try self.emitSpecial(.INPUT);
    return self.len() - 1;
}

pub fn data(self: *@This()) !Node {
    try self.emitSpecial(.DATA);
    return self.len() - 1;
}

pub fn zero(self: *@This()) !Node {
    try self.emitSpecial(.ZERO);
    return self.len() - 1;
}

pub fn one(self: *@This()) !Node {
    try self.emitSpecial(.ONE);
    return self.len() - 1;
}

pub fn identity(self: *@This(), x: Node) !Node {
    const r_x = try self.rel24(x);
    try self.emit(I{ .i1 = I1{ .op = .IDENTITY, .arg0 = r_x } });
    return self.len() - 1;
}

pub fn apply(self: *@This(), proc: Node, input_arg: Node) !u32 {
    const e_proc = try self.ensureNear(proc);
    const e_input = try self.ensureNear(input_arg);
    const r_proc = try self.rel8(e_proc);
    const r_input = try self.rel8(e_input);
    try self.emit(I{ .i2 = I2{ .op = .APPLY, .arg0 = r_proc, .arg1 = r_input } });
    return self.len() - 1;
}

/// braceApply(proc, input) is apply with a panic boundary: a PANIC raised
/// while the callee runs (at any depth) evaluates to case 1 of the result
/// Sum[Out, AnyValue], carrying the panic payload; a normal return is case 0
/// with the callee's result.
pub fn braceApply(self: *@This(), proc: Node, input_arg: Node) !Node {
    const e_proc = try self.ensureNear(proc);
    const e_input = try self.ensureNear(input_arg);
    const r_proc = try self.rel8(e_proc);
    const r_input = try self.rel8(e_input);
    try self.emit(I{ .i2 = I2{ .op = .BRACE_APPLY, .arg0 = r_proc, .arg1 = r_input } });
    return self.len() - 1;
}

/// mapEnter(arr) begins a map scope over the Array `arr`: it evaluates to the
/// current element of the array, and the nodes that consume it form the
/// scope's body. A matching mapExit closes the scope. MAP is not defined for
/// Lists.
pub fn mapEnter(self: *@This(), arr: Node) !Node {
    const r_arr = try self.rel24(arr);
    try self.emit(I{ .i1 = I1{ .op = .MAP_ENTER, .arg0 = r_arr } });
    return self.len() - 1;
}

/// mapExit(x) closes the innermost map scope of `x` and evaluates to the
/// Array of the body's results, one per element the matching mapEnter
/// produced. MAP_EXIT itself is outside the scope.
pub fn mapExit(self: *@This(), x: Node) !Node {
    const r_x = try self.rel24(x);
    try self.emit(I{ .i1 = I1{ .op = .MAP_EXIT, .arg0 = r_x } });
    return self.len() - 1;
}

pub fn eval(self: *@This(), lazy: Node) !Node {
    const r_lazy = try self.rel24(lazy);
    try self.emit(I{ .i1 = I1{ .op = .EVAL, .arg0 = r_lazy } });
    return self.len() - 1;
}

pub fn eq(self: *@This(), a: Node, b: Node) !Node {
    const e_a = try self.ensureNear(a);
    const e_b = try self.ensureNear(b);
    const r_a = try self.rel8(e_a);
    const r_b = try self.rel8(e_b);
    try self.emit(I{ .i2 = I2{ .op = .EQ, .arg0 = r_a, .arg1 = r_b } });
    return self.len() - 1;
}

pub fn mux(self: *@This(), table: Node, sel: Node) !Node {
    const e_table = try self.ensureNear(table);
    const e_sel = try self.ensureNear(sel);
    const r_table = try self.rel8(e_table);
    const r_sel = try self.rel8(e_sel);
    try self.emit(I{ .i2 = I2{ .op = .MUX, .arg0 = r_table, .arg1 = r_sel } });
    return self.len() - 1;
}

pub fn postRef(self: *@This(), x: Node) !Node {
    const r_x = try self.rel24(x);
    try self.emit(I{ .i1 = I1{ .op = .POST, .arg0 = r_x } });
    return self.len() - 1;
}

/// postRun(x) posts the packed element bits of an Array[T, n] and returns
/// a Ref[Run[T]], keyed independent of n (the list storeKey).
pub fn postRun(self: *@This(), x: Node) !Node {
    const r_x = try self.rel24(x);
    try self.emit(I{ .i1 = I1{ .op = .POST_RUN, .arg0 = r_x } });
    return self.len() - 1;
}

pub fn loadRef(self: *@This(), ref: Node) !Node {
    const r_ref = try self.rel24(ref);
    try self.emit(I{ .i1 = I1{ .op = .LOAD, .arg0 = r_ref } });
    return self.len() - 1;
}

/// unwrap(ty, x) checks an Any-family cell (AnyValue or AnyType) and evaluates
/// to the content it holds, loaded from the store. `ty` is the type operand
/// denoting the output type (exactly as in CAST); `x`'s kind only selects the
/// runtime check:
///
///   x : AnyValue -> ty denotes the value type; returns the value
///   x : AnyType  -> ty denotes the descriptor type; returns the descriptor
///
/// See I2.op.UNWRAP.
pub fn unwrap(self: *@This(), ty: Node, x: Node) !Node {
    const e_ty = try self.ensureNear(ty);
    const e_x = try self.ensureNear(x);
    const r_ty = try self.rel8(e_ty);
    const r_x = try self.rel8(e_x);
    try self.emit(I{ .i2 = I2{ .op = .UNWRAP, .arg0 = r_ty, .arg1 = r_x } });
    return self.len() - 1;
}

/// makeAnyType(refT, t2) assembles an AnyType from a Ref to the type
/// descriptor and its Type2 code. It performs no store access.
pub fn makeAnyType(self: *@This(), ref_t: Node, t2: Node) !Node {
    const e_ref = try self.ensureNear(ref_t);
    const e_t2 = try self.ensureNear(t2);
    const r_ref = try self.rel8(e_ref);
    const r_t2 = try self.rel8(e_t2);
    try self.emit(I{ .i2 = I2{ .op = .MAKE_ANYTYPE, .arg0 = r_ref, .arg1 = r_t2 } });
    return self.len() - 1;
}

/// makeAnyValue(refV, box) assembles an AnyValue from a Ref to the value and
/// the AnyType box describing its type. The box supplies both the descriptor
/// ref and the Type2, so no store access is needed beyond posting the value.
pub fn makeAnyValue(self: *@This(), ref_v: Node, box: Node) !Node {
    const e_ref_v = try self.ensureNear(ref_v);
    const e_box = try self.ensureNear(box);
    const r_ref_v = try self.rel8(e_ref_v);
    const r_box = try self.rel8(e_box);
    try self.emit(I{ .i3 = I3{ .op = .MAKE_ANYVALUE, .arg0 = r_ref_v, .arg1 = r_box, .arg2 = 0 } });
    return self.len() - 1;
}

pub fn root(self: *@This()) !Node {
    try self.emitSpecial(.ROOT);
    return self.len() - 1;
}

pub fn selfNode(self: *@This()) !Node {
    try self.emitSpecial(.SELF);
    return self.len() - 1;
}

/// sizeType emits a SIZE_TYPE node evaluating to the type of a Size:
/// the ArrayType Array[Bit, 32] descriptor.
pub fn sizeType(self: *@This()) !Node {
    try self.emitSpecial(.SIZE_TYPE);
    return self.len() - 1;
}

pub fn panicOp(self: *@This(), x: Node) !Node {
    const r_x = try self.rel24(x);
    try self.emit(I{ .i1 = I1{ .op = .PANIC, .arg0 = r_x } });
    return self.len() - 1;
}

pub fn unite(self: *@This(), a: Node, b: Node) !Node {
    const e_a = try self.ensureNear(a);
    const e_b = try self.ensureNear(b);
    const r_a = try self.rel8(e_a);
    const r_b = try self.rel8(e_b);
    try self.emit(I{ .i2 = I2{ .op = .UNITE, .arg0 = r_a, .arg1 = r_b } });
    return self.len() - 1;
}

pub fn concat(self: *@This(), a: Node, b: Node) !Node {
    const e_a = try self.ensureNear(a);
    const e_b = try self.ensureNear(b);
    const r_a = try self.rel8(e_a);
    const r_b = try self.rel8(e_b);
    try self.emit(I{ .i2 = I2{ .op = .CONCAT, .arg0 = r_a, .arg1 = r_b } });
    return self.len() - 1;
}

pub fn slot(self: *@This(), arr: Node, idx: Node) !Node {
    const e_arr = try self.ensureNear(arr);
    const e_idx = try self.ensureNear(idx);
    const r_arr = try self.rel8(e_arr);
    const r_idx = try self.rel8(e_idx);
    try self.emit(I{ .i2 = I2{ .op = .SLOT, .arg0 = r_arr, .arg1 = r_idx } });
    return self.len() - 1;
}

pub fn field(self: *@This(), prod: Node, idx: Node) !Node {
    const e_prod = try self.ensureNear(prod);
    const e_idx = try self.ensureNear(idx);
    const r_prod = try self.rel8(e_prod);
    const r_idx = try self.rel8(e_idx);
    try self.emit(I{ .i2 = I2{ .op = .FIELD, .arg0 = r_prod, .arg1 = r_idx } });
    return self.len() - 1;
}

pub fn cond(self: *@This(), gate: Node, x: Node) !Node {
    const e_gate = try self.ensureNear(gate);
    const e_x = try self.ensureNear(x);
    const r_gate = try self.rel8(e_gate);
    const r_x = try self.rel8(e_x);
    try self.emit(I{ .i2 = I2{ .op = .COND, .arg0 = r_gate, .arg1 = r_x } });
    return self.len() - 1;
}

pub fn condNot(self: *@This(), gate: Node, x: Node) !Node {
    const e_gate = try self.ensureNear(gate);
    const e_x = try self.ensureNear(x);
    const r_gate = try self.rel8(e_gate);
    const r_x = try self.rel8(e_x);
    try self.emit(I{ .i2 = I2{ .op = .COND_NOT, .arg0 = r_gate, .arg1 = r_x } });
    return self.len() - 1;
}

pub fn listSlot(self: *@This(), l: Node, idx: Node) !Node {
    const e_l = try self.ensureNear(l);
    const e_idx = try self.ensureNear(idx);
    const r_l = try self.rel8(e_l);
    const r_idx = try self.rel8(e_idx);
    try self.emit(I{ .i2 = I2{ .op = .LIST_SLOT, .arg0 = r_l, .arg1 = r_idx } });
    return self.len() - 1;
}

pub fn listAppend(self: *@This(), l: Node, x: Node) !Node {
    const e_l = try self.ensureNear(l);
    const e_x = try self.ensureNear(x);
    const r_l = try self.rel8(e_l);
    const r_x = try self.rel8(e_x);
    try self.emit(I{ .i2 = I2{ .op = .LIST_APPEND, .arg0 = r_l, .arg1 = r_x } });
    return self.len() - 1;
}

pub fn listConcat(self: *@This(), ls: Node) !Node {
    const e_ls = try self.ensureNear(ls);
    const r_ls = try self.rel8(e_ls);
    try self.emit(I{ .i1 = I1{ .op = .LIST_CONCAT, .arg0 = r_ls } });
    return self.len() - 1;
}

/// ask(port, value) sends `value` to the host on `port` and
/// evaluates to the response.
pub fn ask(self: *@This(), port: Node, value: Node) !Node {
    const e_port = try self.ensureNear(port);
    const e_value = try self.ensureNear(value);
    const r_port = try self.rel8(e_port);
    const r_value = try self.rel8(e_value);
    try self.emit(I{ .i2 = I2{ .op = .ASK, .arg0 = r_port, .arg1 = r_value } });
    return self.len() - 1;
}

pub fn procSep(self: *@This(), in_ty: Node, out_ty: Node, anyprog: Node) !Node {
    const e_in = try self.ensureNear(in_ty);
    const e_out = try self.ensureNear(out_ty);
    const e_prog = try self.ensureNear(anyprog);
    const r_in = try self.rel8(e_in);
    const r_out = try self.rel8(e_out);
    const r_prog = try self.rel8(e_prog);
    try self.emit(I{ .i3 = I3{ .op = .PROC, .arg0 = r_in, .arg1 = r_out, .arg2 = r_prog } });
    return self.len() - 1;
}

pub fn section(self: *@This(), arr: Node, start: Node, end: Node) !Node {
    const e_arr = try self.ensureNear(arr);
    const e_start = try self.ensureNear(start);
    const e_end = try self.ensureNear(end);
    const r_arr = try self.rel8(e_arr);
    const r_start = try self.rel8(e_start);
    const r_end = try self.rel8(e_end);
    try self.emit(I{ .i3 = I3{ .op = .SECTION, .arg0 = r_arr, .arg1 = r_start, .arg2 = r_end } });
    return self.len() - 1;
}

pub fn listSection(self: *@This(), l: Node, start: Node, end: Node) !Node {
    const e_l = try self.ensureNear(l);
    const e_start = try self.ensureNear(start);
    const e_end = try self.ensureNear(end);
    const r_l = try self.rel8(e_l);
    const r_start = try self.rel8(e_start);
    const r_end = try self.rel8(e_end);
    try self.emit(I{ .i3 = I3{ .op = .LIST_SECTION, .arg0 = r_l, .arg1 = r_start, .arg2 = r_end } });
    return self.len() - 1;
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
    return self.len() - 1;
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
    return self.len() - 1;
}

pub fn setSlot(self: *@This(), arr: Node, idx: Node, x: Node) !Node {
    const e_arr = try self.ensureNear(arr);
    const e_idx = try self.ensureNear(idx);
    const e_x = try self.ensureNear(x);
    const r_arr = try self.rel8(e_arr);
    const r_idx = try self.rel8(e_idx);
    const r_x = try self.rel8(e_x);
    try self.emit(I{ .i3 = I3{ .op = .SET_SLOT, .arg0 = r_arr, .arg1 = r_idx, .arg2 = r_x } });
    return self.len() - 1;
}

pub fn setField(self: *@This(), prod: Node, idx: Node, x: Node) !Node {
    const e_prod = try self.ensureNear(prod);
    const e_idx = try self.ensureNear(idx);
    const e_x = try self.ensureNear(x);
    const r_prod = try self.rel8(e_prod);
    const r_idx = try self.rel8(e_idx);
    const r_x = try self.rel8(e_x);
    try self.emit(I{ .i3 = I3{ .op = .SET_FIELD, .arg0 = r_prod, .arg1 = r_idx, .arg2 = r_x } });
    return self.len() - 1;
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
        return self.len() - 1;
    }
    if (bits >> n != 0) return error.ValueTooWide;
    const payload: u28 = (@as(u28, 1) << n) | bits;
    try self.emit(I{ .i0 = I0{ .class = .BITARRAY_LITERAL, .payload = .{ .bitarray = payload } } });
    return self.len() - 1;
}

/// sizeConst emits a SIZE_LITERAL node evaluating to `v` as a Size
/// (Array[Bit, 32]): the payload zero-extends to 32 bits, low bits
/// first.
pub fn sizeConst(self: *@This(), v: u28) !Node {
    try self.emit(I{ .i0 = I0{ .class = .SIZE_LITERAL, .payload = .{ .size_literal = v } } });
    return self.len() - 1;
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
    return self.len() - 1;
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
    return self.len() - 1;
}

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
    var b = Self.init(fba.allocator());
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
    var b = Self.init(fba.allocator());
    defer b.deinit();
    const n = try b.sizeConst(0xABCDEF);
    const ins = try b.at(n);
    try std.testing.expect(ins == .i0);
    try std.testing.expectEqual(I0.Class.SIZE_LITERAL, ins.i0.class);
    try std.testing.expectEqual(@as(u28, 0xABCDEF), ins.i0.payload.size_literal);
}

test "bundle brackets IDENTITY contents with matching begin and end" {
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = Self.init(fba.allocator());
    defer b.deinit();
    const one_node = try b.one();
    const zero_node = try b.zero();
    var vals = [_]Node{ one_node, zero_node };
    const end = try b.bundle(.ARRAY, &vals);
    // begin is vals.len + 1 slots before the end; both record the same mode
    // and length.
    const begin = try b.at(end - 3);
    try std.testing.expect(begin == .i0);
    try std.testing.expectEqual(I0.Class.BUNDLE, begin.i0.class);
    try std.testing.expectEqual(I0.Bundle.Mode.ARRAY, begin.i0.payload.bundle.mode);
    try std.testing.expect(!begin.i0.payload.bundle.is_end);
    try std.testing.expectEqual(@as(u26, 2), begin.i0.payload.bundle.len);
    const last = try b.at(end);
    try std.testing.expect(last == .i0);
    try std.testing.expectEqual(I0.Class.BUNDLE, last.i0.class);
    try std.testing.expect(last.i0.payload.bundle.is_end);
    try std.testing.expectEqual(@as(u26, 2), last.i0.payload.bundle.len);
    // each content node is an IDENTITY referring to its source node.
    const c0 = try b.at(end - 2);
    try std.testing.expect(c0 == .i1);
    try std.testing.expect(c0.i1.op == .IDENTITY);
    try std.testing.expectEqual(one_node, end - 2 - 1 - c0.i1.arg0);
    const c1 = try b.at(end - 1);
    try std.testing.expect(c1.i1.op == .IDENTITY);
    try std.testing.expectEqual(zero_node, end - 1 - 1 - c1.i1.arg0);
}

test "indexConst emits a single size literal below 2^28" {
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = Self.init(fba.allocator());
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
    var b = Self.init(fba.allocator());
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

pub const bitArrayLen = myc.bitArrayLen;
pub const bitArrayData = myc.bitArrayData;
