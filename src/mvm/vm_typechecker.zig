const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const accelerators = @import("accelerators.zig");
const io_mod = @import("io.zig");

const SELF_LAZY: myc.Type2 = .{ .code = myc.TypeCode.LAZY };
const SELF_PROC: myc.Type2 = .{ .code = myc.TypeCode.PROC };

/// AT_BYTES is the packed byte length of a mycelium AnyType (288 bits).
/// @sizeOf(myc.AnyType) includes alignment padding, so it cannot be used.
const AT_BYTES = @bitSizeOf(myc.AnyType) / 8;

/// AV_BYTES is the packed byte length of a mycelium AnyValue (544 bits), as
/// serialized at the head of a program blob (see myc.Builder.flush).
const AV_BYTES = myc.ANY_VALUE_BYTES;

/// LIST_BYTES is the packed byte length of a mycelium List value (288 bits).
const LIST_BYTES = @bitSizeOf(myc.List(myc.Opaque)) / 8;

/// PROC_BYTES is the packed byte length of a mycelium Proc value, equal to
/// its AnyProg payload (288 bits).
const PROC_BYTES = @bitSizeOf(myc.Proc(anyopaque, anyopaque)) / 8;

// Prog is the format of a mycelium program.
// It is what the reference in myc.AnyProg points to.
pub const Prog = struct {
    data: myc.AnyValue,
    nodes: []const myc.I,

    pub fn len(self: Prog) u32 {
        return @intCast(self.nodes.len);
    }
};

/// Frame is the state threaded through one program's graph evaluation: the
/// running program, its input, the lazily-filled node results, and the
/// per-node "done" bitmap marking which nodes have been evaluated with full
/// effects. Nodes are evaluated on demand from the final node; a node whose
/// value is only needed to size a type (a dead COND arm) is evaluated with
/// effects disabled so applies/interacts inside it do not run.
pub const Frame = struct {
    prog: Prog,
    args: ?myc.AnyValue,
    results: []Value,
    done: []bool,
};

pub const Value = struct {
    _type: myc.DynType,
    data: []const u8,
    /// defined is a per-element bitmap of which cells of the value are
    /// defined. A "cell" is a top-level element: a leaf value has one cell,
    /// an Array has `len` cells, and a Product one per field. An empty slice
    /// means every cell is defined (unconditioned). Conditions are attached
    /// by COND/COND_NOT and consumed by UNITE; they are not serialized.
    ///
    /// bit `k` of `defined` (k >= 0) is set iff cell k is defined.
    defined: []const u8 = &.{},
};

pub const VM = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    mem: stores.Mem,
    ro: stores.RO,
    /// cur_self is the value `SELF` evaluates to: the currently-running
    /// Proc (in an apply context) or Lazy (in an eval context).
    cur_self: ?Value,
    /// io_handler is the optional host callback consulted by the `interact`
    /// instruction. Null in pure/test contexts.
    io_handler: ?io_mod.IOHandler = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, s: stores.RO) VM {
        return .{
            .allocator = gpa,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .mem = stores.Mem.init(gpa),
            .ro = s,
            .cur_self = null,
        };
    }

    pub fn deinit(self: *VM) void {
        self.mem.deinit();
        self.arena.deinit();
    }

    pub fn eval(self: *VM, ro: stores.RO, lazy: myc.Lazy(anyopaque)) anyerror!myc.AnyValue {
        self.reset();
        self.ro = ro;
        const prog = try self.loadProg(lazy.prog);
        const ty: myc.LazyType = .{ .out = prog.data._type };
        return self._eval(ty, lazy);
    }

    fn _eval(self: *VM, ty: myc.LazyType, lazy: myc.Lazy(anyopaque)) anyerror!myc.AnyValue {
        const prog = try self.loadProg(lazy.prog);
        const lazy_bytes = try self.arena.allocator().dupe(u8, std.mem.asBytes(&lazy));
        return self.runProg(prog, null, lazy_bytes, .{ .lazy = ty });
    }

    pub fn apply(self: *VM, ro: stores.RO, proc: myc.Proc(anyopaque, anyopaque), args: myc.AnyValue) anyerror!myc.AnyValue {
        self.reset();
        self.ro = ro;
        return self._apply(proc, args);
    }

    /// store exposes the VM's internal writable store as read-only, so results
    /// (posted into it) can be synced into an external store.
    pub fn store(self: *VM) stores.RO {
        return self.mem.ro();
    }

    fn _apply(self: *VM, proc: myc.Proc(anyopaque, anyopaque), args: myc.AnyValue) anyerror!myc.AnyValue {
        if (try accelerators.Accels.lookup(proc.prog)) |acc| {
            const arg_val = try self.loadAnyValue(args);
            const res = try acc.f(self, arg_val);
            const cid = try self.postValue(res.data, res._type);
            return myc.AnyValue{ ._type = try self.anyType(res._type), .ref = .{ .cid = cid } };
        }
        const prog = try self.loadProg(proc.prog);
        const proc_bytes = try self.arena.allocator().dupe(u8, std.mem.asBytes(&proc));
        return self.runProg(prog, args, proc_bytes, .{ .type2 = SELF_PROC });
    }

    pub fn reset(self: *VM) void {
        self.arena.deinit();
        self.arena = std.heap.ArenaAllocator.init(self.allocator);
        self.mem.deinit();
        self.mem = stores.Mem.init(self.allocator);
        self.cur_self = null;
    }

    pub fn loadData(self: *VM, cid: stores.CID, buf: []u8) anyerror!?[]const u8 {
        if (self.mem.ro().get(self.io, cid, buf)) |n| {
            return buf[0..n];
        } else |err| switch (err) {
            error.BlobNotFound, error.EndOfStream => {},
            else => return err,
        }
        if (self.ro.get(self.io, cid, buf)) |n| {
            return buf[0..n];
        } else |err| switch (err) {
            error.BlobNotFound, error.EndOfStream => {},
            else => return err,
        }
        return null;
    }

    fn postData(self: *VM, data: []const u8, key: stores.CID) !stores.CID {
        return self.mem.rw().post(self.io, key, data);
    }

    /// postValue posts `data` as the blob of a value of type `ty`, keying the
    /// hash by the type's cid when the value can carry refs (see
    /// values.storeKey).
    fn postValue(self: *VM, data: []const u8, ty: myc.DynType) !stores.CID {
        const at = try self.anyType(ty);
        const sk: stores.CID = if (try ty.containsRefs(self.io, self.aa(), self.reader())) at.ref.cid else 0;
        return self.postData(data, sk);
    }

    /// postListData posts a list's packed element data: keyed 0 for ref-less
    /// element types, else by the cid of the element's Run type (so every list
    /// of a given element type shares one storeKey).
    fn postListData(self: *VM, data: []const u8, elem_at: myc.AnyType, len: u32) !stores.CID {
        _ = len;
        var mt = try self.heapType(elem_at);
        defer mt.deinit();
        const sk: stores.CID = if (try mt.x.containsRefs(self.io, self.aa(), self.reader())) blk: {
            const at = try self.runType(elem_at);
            break :blk at.ref.cid;
        } else 0;
        return self.postData(data, sk);
    }

    pub fn loadProg(self: *VM, any_prog: myc.AnyProg) anyerror!Prog {
        const arena = self.arena.allocator();
        const sizeAv = AV_BYTES;
        const nodes_bytes_len = @as(usize, any_prog.len) * @sizeOf(u32);
        const total_bytes = sizeAv + nodes_bytes_len;

        const buf = try arena.alloc(u8, total_bytes);

        const data = try self.loadData(any_prog.ref.cid, buf) orelse return error.UnknownRef;
        if (data.len != total_bytes) return error.InvalidNodesLength;

        var any_val: myc.AnyValue = undefined;
        @memcpy(std.mem.asBytes(&any_val)[0..AV_BYTES], data[0..sizeAv]);

        // Instructions are serialized as compact 4-byte slots; decode each
        // into a full I in the arena.
        const slots = std.mem.bytesAsSlice(u32, data[sizeAv..]);
        const nodes = try arena.alloc(myc.I, any_prog.len);
        for (0..any_prog.len) |k| {
            nodes[k] = myc.Builder.decode(slots[k]);
        }

        return Prog{
            .data = any_val,
            .nodes = nodes,
        };
    }

    /// runProg evaluates a program. The final node is evaluated on demand
    /// (graphs are evaluated lazily from the output), so nodes that no defined
    /// cell needs — e.g. the dead arm of a COND — are never executed with
    /// effects. See evalNode.
    fn runProg(self: *VM, prog: Prog, args: ?myc.AnyValue, self_bytes: []const u8, selfType: myc.DynType) anyerror!myc.AnyValue {
        const saved = self.cur_self;
        self.cur_self = Value{
            ._type = selfType,
            .data = self_bytes,
        };
        defer self.cur_self = saved;

        if (prog.nodes.len == 0) {
            return prog.data;
        }

        const results = try self.arena.allocator().alloc(Value, prog.nodes.len);
        const done = try self.arena.allocator().alloc(bool, prog.nodes.len);
        @memset(done, false);

        var rf: Frame = .{ .prog = prog, .args = args, .results = results, .done = done };
        const final_val = try self.evalNode(&rf, prog.nodes.len - 1, true);

        const cid = try self.postValue(final_val.data, final_val._type);
        return myc.AnyValue{ ._type = try self.anyType(final_val._type), .ref = .{ .cid = cid } };
    }

    /// evalNode evaluates node `i` of the running program, on demand from the
    /// final node. A node whose value is only needed to size a type (the dead
    /// arm of a COND) is evaluated with effects disabled, so `apply`/`eval`/
    /// `interact` inside it return a type placeholder rather than running.
    /// This is what makes recursion terminate: a match's unselected arms are
    /// not recursed into. Caching: a node computed with full effects is stored
    /// in `rf` and reused; a node computed without effects is never cached, so
    /// it is re-evaluated normally if a later demand needs its real value.
    pub fn evalNode(self: *VM, rf: *Frame, i: usize, effects: bool) anyerror!Value {
        if (rf.done[i]) return rf.results[i];
        const node = rf.prog.nodes[i];

        const v: anyerror!Value = switch (node) {
            .i0 => |inst| switch (inst.class) {
                .SPECIAL => switch (inst.payload.special) {
                    .ROOT => try self.immRoot(),
                    .SIZE_TYPE => try self.sizeTypeValue(),
                    .SELF => if (self.cur_self) |s| s else if (!effects) Value{ ._type = .{ .type2 = SELF_PROC }, .data = &.{} } else error.NoSelfContext,
                    .INPUT => blk: {
                        const arg_val = rf.args orelse {
                            if (!effects) break :blk Value{ ._type = .{ .type2 = myc.Type2._Type2 }, .data = &.{} };
                            return error.InvalidInputForLazy;
                        };
                        break :blk try self.loadAnyValue(arg_val);
                    },
                    .DATA => try self.loadAnyValue(rf.prog.data),
                    .ZERO => try self.bitConst(0),
                    .ONE => try self.bitConst(1),
                    _ => error.InvalidI0Special,
                },
                .BITARRAY_LITERAL => try self.opBitArrayLiteral(inst.payload.bitarray),
                .SIZE_LITERAL => try self.opSizeLiteral(inst.payload.size_literal),
                _ => error.InvalidI0Class,
            },
            .i1 => |inst| switch (inst.op) {
                .IDENTITY => try self.resolve(rf, i, inst.arg0, effects),
                .UNCRAFT => try self.opUncraft(rf, i, inst, effects),
                .POST => try self.opPost(rf, i, inst, effects),
                .POST_RUN => try self.opPostRun(rf, i, inst, effects),
                .LOAD => try self.opLoad(rf, i, inst, effects),
                .LIST_CONCAT => try self.opListConcat(rf, i, inst, effects),
                .EVAL => try self.opEvalLazy(rf, i, inst, effects),
                .PANIC => try self.opPanic(rf, i, inst, effects),
                .WHICH => try self.opWhich(rf, i, inst, effects),
            },
            .i2 => |inst| switch (inst.op) {
                .CRAFT => try self.opCraft(rf, i, inst, effects),
                .CONCAT => try self.opConcat(rf, i, inst, effects),
                .SLOT => try self.opSlot(rf, i, inst, effects),
                .FIELD => try self.opField(rf, i, inst, effects),
                .APPLY => try self.opApply(rf, i, inst, effects),
                // ASK(port, value) sends `value` to the host on `port`
                // and evaluates to the response.
                .ASK => try self.opAsk(rf, i, inst, effects),
                .DO => error.NotImplemented, // TODO: port effects
                .ANYVALUE_UNWRAP => try self.opAnyValueUnwrap(rf, i, inst, effects),
                .COND => try self.opCond(rf, i, inst, false, effects),
                .COND_NOT => try self.opCond(rf, i, inst, true, effects),
                .UNITE => try self.opUnite(rf, i, inst, effects),
                .LIST_SLOT => try self.opListSlot(rf, i, inst, effects),
                .LIST_APPEND => try self.opListAppend(rf, i, inst, effects),
                .EQ => try self.opEq(rf, i, inst, effects),
                .MUX => try self.opMux(rf, i, inst, effects),
                .ANYTYPE_UNWRAP => try self.opAnyTypeUnwrap(rf, i, inst, effects),
                .MAKE_ANYTYPE => try self.opMakeAnyType(rf, i, inst, effects),
            },
            .i3 => |inst| switch (inst.op) {
                .PROC => try self.opProc(rf, i, inst, effects),
                .SECTION => try self.opSection(rf, i, inst, effects),
                .LIST_SECTION => try self.opListSection(rf, i, inst, effects),
                .ARRAY_SLICE => try self.opArraySlice(rf, i, inst, effects),
                .LIST_SLICE => try self.opListSlice(rf, i, inst, effects),
                .SET_SLOT => try self.opSetSlot(rf, i, inst, effects),
                .SET_FIELD => try self.opSetField(rf, i, inst, effects),
                .MAKE_SUM => try self.opMakeSum(rf, i, inst, effects),
                .MAKE_ANYVALUE => try self.opMakeAnyValue(rf, i, inst, effects),
            },
        };

        const val = try v;
        rf.results[i] = val;
        rf.done[i] = true;
        return val;
    }

    /// resolve evaluates the node in [0, i) that node i refers to via the
    /// relative argument `rel` (the (rel+1)-th node before i), inheriting the
    /// caller's effects mode.
    fn resolve(self: *VM, rf: *Frame, i: usize, rel_arg: anytype, effects: bool) anyerror!Value {
        const rel: usize = rel_arg;
        if (rel >= i) return error.InvalidNodeReference;
        const target = i - 1 - rel;
        return self.evalNode(rf, target, effects);
    }

    /// zeroValue builds a type-correct zero-filled placeholder for a value of
    /// type `ty`. An effects-disabled (dead) arm only contributes its shape
    /// (bit size) to the enclosing concat/craft/unite; the placeholder is never
    /// selected by UNITE.
    fn zeroValue(self: *VM, ty: myc.DynType) !Value {
        const size = try ty.sizeOf(self.io, self.arena.allocator(), self.reader());
        const buf = try self.aa().alloc(u8, (size + 7) / 8);
        @memset(buf, 0);
        return Value{ ._type = ty, .data = buf };
    }

    /// zeroValueAt builds a zero-filled placeholder for a value of the
    /// descriptor type `ty`.
    fn zeroValueAt(self: *VM, ty: myc.AnyType) !Value {
        return self.zeroValue(try self.dyn(ty));
    }

    // ------------------------------------------------------------------
    // I0 helpers

    fn immRoot(self: *VM) !Value {
        const t2 = myc.Type2._Type2;
        const data = try self.arena.allocator().dupe(u8, std.mem.asBytes(&t2));
        return Value{ ._type = .{ .type2 = myc.Type2._Type2 }, .data = data };
    }

    // ------------------------------------------------------------------
    // I1 helpers

    /// UNCRAFT deconstructs a crafted value into its canonical form. For a
    /// Distinct type it returns the underlying base value (mark stripped).
    /// For a List[T] it returns Product[Ref[Run[T]], B32] — a reference
    /// to the list's backing run and its current length.
    fn opUncraft(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const v = try self.resolve(rf, i, inst.arg0, effects);
        switch (v._type) {
            .distinct => |d| {
                return Value{ ._type = try self.dyn(d.base), .data = v.data };
            },
            .list => |l| {
                const elem = l.elem;
                const list = decodeList(v.data);
                // A list's backing ref is a Ref[Run[T]] (not Ref[Array[T, n]]),
                // so every list of a given element type shares one storeKey.
                const run_ty = try self.runType(elem);
                const ref_ty = try self.refType(run_ty);
                const ref_bytes = try self.aa().alloc(u8, 32);
                @memcpy(ref_bytes[0..32], std.mem.asBytes(&list.ref));
                const ref_val = Value{ ._type = try self.dyn(ref_ty), .data = ref_bytes };

                const len_ty = try self.arrayType(try self.bitType(), 32);
                const len_bytes = try self.aa().alloc(u8, 4);
                @memset(len_bytes, 0);
                @memcpy(len_bytes[0..4], std.mem.asBytes(&list.len));
                const len_val = Value{ ._type = try self.dyn(len_ty), .data = len_bytes };

                const prod_ty = try self.productType(&.{ ref_ty, len_ty });
                const data = try self.packFields(&.{ ref_val, len_val });
                return Value{ ._type = try self.dyn(prod_ty), .data = data };
            },
            else => return v,
        }
    }

    /// opMakeSum builds a Sum value with `idx` as its active case. arg0
    /// carries the statically-known Sum type, arg1 the B32 case index, arg2
    /// the payload (a value of the case's type). The payload is laid out at
    /// bit offset 0 and the tag in the tail bits, matching a Sum's value
    /// layout (see myc.types.syncSumValue): a max_case_width payload followed
    /// by ceil(log2(n)) tag bits.
    fn opMakeSum(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) anyerror!Value {
        const t = try self.resolve(rf, i, inst.arg0, effects);
        const idxv = try self.resolve(rf, i, inst.arg1, effects);
        const idx = readU32(idxv.data);
        const cases = switch (t._type) {
            .sum => |s| s,
            else => return error.FieldOutOfRange,
        };
        if (idx >= cases.len) return error.FieldOutOfRange;

        const payload = try self.resolve(rf, i, inst.arg2, effects);
        var max_bits: myc.Size = 0;
        const sizes = try self.aa().alloc(myc.Size, cases.len);
        for (cases, 0..) |c, k| {
            sizes[k] = try self.bitSizeType(c);
            max_bits = @max(max_bits, sizes[k]);
        }
        const tag_b = tagBits(cases.len);
        const total = max_bits + tag_b;
        const buf = try self.aa().alloc(u8, (total + 7) / 8);
        @memset(buf, 0);
        // The payload occupies the case slot (its own width, zero-extended to
        // the sum's max case width).
        const payload_bits = try self.bitSize(payload);
        const count = @min(payload_bits, sizes[idx]);
        if (count > 0) writeBits(buf, 0, count, payload.data, 0);
        if (tag_b > 0) {
            var tag_bytes: [4]u8 = undefined;
            @memset(&tag_bytes, 0);
            tag_bytes[0] = @truncate(idx);
            tag_bytes[1] = @truncate(idx >> 8);
            writeBits(buf, max_bits, tag_b, &tag_bytes, 0);
        }
        return Value{ ._type = t._type, .data = buf };
    }

    /// opUnite evaluates to the one of a or b that is *defined*,
    /// with conditions removed. An operand is defined iff every one of its
    /// cells is defined. Reports a Panic (halting the machine, not the
    /// process) unless exactly one of the two is defined.
    fn opUnite(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const a = try self.resolve(rf, i, inst.arg0, effects);
        const b = try self.resolve(rf, i, inst.arg1, effects);
        if (!effects) return a;
        const a_def = try self.isAllDefined(a);
        const b_def = try self.isAllDefined(b);
        if (a_def == b_def) return error.Panic;
        return if (a_def) a else b;
    }

    /// isAllDefined reports whether every cell of `v` is defined.
    fn isAllDefined(self: *VM, v: Value) !bool {
        const n = try self.cellCount(v);
        for (0..n) |k| {
            if (!try self.cellDefined(v, k)) return false;
        }
        return true;
    }

    /// EVAL(lazy: Lazy[T]) evaluates to T. In a dead arm (effects off) the
    /// lazy is not run; a placeholder of its output type is returned instead,
    /// so enclosing concat/craft/unite still see a correctly sized cell.
    fn opEvalLazy(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const lazy_val = try self.resolve(rf, i, inst.arg0, effects);
        if (dynCode(lazy_val._type) != .LAZY) return error.TypeMismatch;
        if (!effects) return self.zeroValueAt(lazy_val._type.lazy.out);
        const lazy = decodeLazy(lazy_val);

        const res_any = try self._eval(lazy_val._type.lazy, lazy);
        return self.loadAnyValue(res_any);
    }

    // ------------------------------------------------------------------
    // I2 helpers

    fn opCraft(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        // arg0 is a node of the target type T itself (statically known);
        // its value carries the type descriptor.
        const t = try self.resolve(rf, i, inst.arg0, effects);
        const at = self.craftType(t) catch null;
        const target_ty = if (at) |a| self.dyn(a) catch t._type else t._type;
        if (!effects) {
            // In a dead arm the payload is never selected; shape the cell by
            // the target type alone. This lets a recursion's unselected arm
            // (whose apply produces a shaped placeholder) normalize to the
            // declared return shape without running.
            return self.zeroValue(target_ty);
        }
        const v = try self.resolve(rf, i, inst.arg1, effects);
        // A List[T] may only be crafted from its canonical shape
        // Product[Ref[Run[T]], B32]; never a Ref[Array[T,n]] or Ref[Opaque].
        // A value already typed List[T] is the same cell and may be re-typed.
        if (target_ty == .list) {
            const vt = v._type;
            if (vt == .list) {
                if (vt.list.elem != target_ty.list.elem) return error.CraftListRef;
            } else if (vt == .product and vt.product.len == 2) {
                const ref_t = try self.dyn(vt.product[0]);
                if (ref_t != .ref) return error.CraftListShape;
                const elem_t = try self.dyn(ref_t.ref.elem);
                if (elem_t != .run) return error.CraftListRef;
                if (elem_t.run.elem != target_ty.list.elem) return error.CraftListRef;
            } else {
                return error.CraftListShape;
            }
        }
        const want = try target_ty.sizeOf(self.io, self.arena.allocator(), self.reader());
        const have = try self.bitSize(v);
        if (want != have) return error.BitLengthMismatch;
        return Value{ ._type = target_ty, .data = v.data, .defined = v.defined };
    }

    fn opConcat(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const a = try self.resolve(rf, i, inst.arg0, effects);
        const b = try self.resolve(rf, i, inst.arg1, effects);
        const ty = try self.productType(&[_]myc.AnyType{ try self.anyType(a._type), try self.anyType(b._type) });
        const data = try self.packFields(&[_]Value{ a, b });
        const defined = try self.mergeDefined(&[_]Value{ a, b });
        return Value{ ._type = try self.dyn(ty), .data = data, .defined = defined };
    }

    fn opSlot(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const arr = try self.resolve(rf, i, inst.arg0, effects);
        const idxv = try self.resolve(rf, i, inst.arg1, effects);
        const idx = readU32(idxv.data);
        const a = switch (arr._type) {
            .array => |a| a,
            else => return error.TypeMismatch,
        };
        if (idx >= a.len) return error.IndexOutOfRange;
        const e = try self.bitSizeType(a.elem);
        const data = try self.sliceBits(arr.data, idx * e, e);
        const defined = try self.cellDefinedSingle(arr, idx);
        return Value{ ._type = try self.dyn(a.elem), .data = data, .defined = defined };
    }

    fn opField(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const prod = try self.resolve(rf, i, inst.arg0, effects);
        const idxv = try self.resolve(rf, i, inst.arg1, effects);
        const idx = readU32(idxv.data);

        // A distinct operand is FIELDed through its base type.
        const at: myc.DynType = switch (prod._type) {
            .distinct => |d| try self.dyn(d.base),
            else => prod._type,
        };

        switch (at) {
            .product => |fields| {
                if (idx >= fields.len) return error.FieldOutOfRange;
                const sizes = try self.aa().alloc(usize, fields.len);
                for (fields, 0..) |f, k| sizes[k] = try self.bitSizeType(f);
                const off: usize = blk: {
                    var o: usize = 0;
                    for (0..idx) |k| o += sizes[k];
                    break :blk o;
                };
                const data = try self.sliceBits(prod.data, off, sizes[idx]);
                const defined = try self.cellDefinedSingle(prod, idx);
                return Value{ ._type = try self.dyn(fields[idx]), .data = data, .defined = defined };
            },
            .sum => |cases| {
                if (idx >= cases.len) return error.FieldOutOfRange;
                // A sum stores its active case as a tag in the value's tail
                // bits. The requested field is the case's payload: the full
                // sum data is never returned. Reading an inactive case yields
                // a zero-filled value of that case's type (defined: it is the
                // case's content, all zeros), so WHICH + match dispatch can
                // FIELD the selected arm for either case.
                const tag_bits = tagBits(cases.len);
                var active = true;
                if (tag_bits > 0) {
                    const total = try self.bitSize(prod);
                    const tag_data = try self.sliceBits(prod.data, total - tag_bits, tag_bits);
                    active = readU32(tag_data) == idx;
                }
                if (!active) return self.zeroValueAt(cases[idx]);
                const case_bits = try self.bitSizeType(cases[idx]);
                const data = try self.sliceBits(prod.data, 0, case_bits);
                const defined = try self.cellDefinedSingle(prod, 0);
                return Value{ ._type = try self.dyn(cases[idx]), .data = data, .defined = defined };
            },
            // A dynamic operand (e.g. the zero-shaped AnyValue placeholder a
            // dead-arm apply produces) has no statically-known product/sum
            // shape. Return a zero-filled, undefined placeholder so the
            // enclosing concat/unite still sizes the cell; it is never
            // selected.
            else => {
                const empty = try self.zeroValue(at);
                const undef = try self.aa().alloc(u8, 1);
                undef[0] = 0;
                return Value{ ._type = at, .data = empty.data, .defined = undef };
            },
        }
    }

    /// opWhich returns the index of a Sum's active case as a B32
    /// (Array[Bit, 32]) value: the tag bits zero-extended to 32 bits. A
    /// single-case sum has no tag and evaluates to 0.
    fn opWhich(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const v = try self.resolve(rf, i, inst.arg0, effects);
        const at: myc.DynType = switch (v._type) {
            .distinct => |d| try self.dyn(d.base),
            else => v._type,
        };
        const cases = switch (at) {
            .sum => |s| s,
            else => return error.TypeMismatch,
        };
        const tag_bits = tagBits(cases.len);
        const buf = try self.aa().alloc(u8, 4);
        @memset(buf, 0);
        if (tag_bits > 0) {
            const total = try self.bitSize(v);
            const tag_data = try self.sliceBits(v.data, total - tag_bits, tag_bits);
            @memcpy(buf[0..tag_data.len], tag_data);
        }
        return Value{ ._type = try self.dyn(try self.arrayType(try self.bitType(), 32)), .data = buf };
    }

    /// COND(gate, x) evaluates to x, but only *defined* when gate is true.
    /// COND_NOT(gate, x) is defined only when gate is false. When the gate
    /// makes the arm undefined, x is evaluated with effects disabled (so a
    /// recursion or other effect in the dead arm does not run) and only its
    /// cell shape is used.
    fn opCond(self: *VM, rf: *Frame, i: usize, inst: anytype, not: bool, effects: bool) !Value {
        if (!effects) {
            return self.resolve(rf, i, inst.arg1, false);
        }
        const gate = try self.resolve(rf, i, inst.arg0, effects);
        const g = readU32(gate.data) & 1;
        const on = if (not) g == 0 else g == 1;
        const arm_effects = if (on) effects else false;
        const x = try self.resolve(rf, i, inst.arg1, arm_effects);
        const defined = try self.allDefined(x, on);
        return Value{ ._type = x._type, .data = x.data, .defined = defined };
    }

    /// APPLY applies a Proc to its input, exactly as the top-level apply does.
    /// In a dead arm (effects off) the apply is not executed: a type
    /// placeholder of the proc's output type is returned instead. A
    /// self-application carries only a marker descriptor (the current
    /// proc's SELF), so a recursion in a dead arm is shaped by its input type,
    /// which recursion contracts preserve.
    fn opApply(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const proc_val = try self.resolve(rf, i, inst.arg0, effects);
        if (dynCode(proc_val._type) != .PROC) return error.TypeMismatch;
        if (!effects) {
            // In a dead arm the apply is not executed. `SELF` (the `.type2`
            // marker descriptor) carries no declared shape, so the dead
            // recursion is shaped by its input's type, which recursion
            // contracts preserve. A real Proc is shaped by its output type.
            return switch (proc_val._type) {
                .type2 => blk: {
                    const input_val = try self.resolve(rf, i, inst.arg1, false);
                    break :blk self.zeroValue(input_val._type);
                },
                .proc => |p| self.zeroValueAt(p.out),
                else => error.TypeMismatch,
            };
        }
        const proc = decodeProc(proc_val);
        const input_val = try self.resolve(rf, i, inst.arg1, effects);

        const input_cid = try self.postValue(input_val.data, input_val._type);
        const input_any_val = myc.AnyValue{ ._type = try self.anyType(input_val._type), .ref = .{ .cid = input_cid } };

        const res_any = try self._apply(proc, input_any_val);
        return self.loadAnyValue(res_any);
    }

    fn opListSlot(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const l = try self.resolve(rf, i, inst.arg0, effects);
        const slotv = try self.resolve(rf, i, inst.arg1, effects);
        const slot = readU32(slotv.data);
        const list = decodeList(l.data);
        const elem_ty = switch (l._type) {
            .list => |x| x.elem,
            else => return error.TypeMismatch,
        };
        if (slot >= list.len) {
            // In a dead arm the result is never selected, so an out-of-range
            // index (e.g. a recursion's unselected base case) must not fault;
            // a zero-filled placeholder of the element type keeps the cell
            // shaped.
            if (!effects) return self.zeroValueAt(elem_ty);
            return error.IndexOutOfRange;
        }
        const e = try self.bitSizeType(elem_ty);
        const blob = try self.readBlob(list.ref);
        const data = try self.sliceBits(blob, slot * e, e);
        return Value{ ._type = try self.dyn(elem_ty), .data = data };
    }

    fn opListAppend(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const l = try self.resolve(rf, i, inst.arg0, effects);
        const x = try self.resolve(rf, i, inst.arg1, effects);
        const list = decodeList(l.data);
        const elem_ty = switch (l._type) {
            .list => |lt| lt.elem,
            else => return error.TypeMismatch,
        };
        const e = try self.bitSizeType(elem_ty);
        if (try self.bitSize(x) != e) return error.TypeMismatch;

        const old = try self.readBlob(list.ref);
        const total_bits = (list.len + 1) * e;
        const buf = try self.aa().alloc(u8, (total_bits + 7) / 8);
        @memset(buf, 0);
        writeBits(buf, 0, list.len * e, old, 0);
        writeBits(buf, list.len * e, e, x.data, 0);
        const new_ref = try self.postListData(buf, elem_ty, list.len + 1);
        const data = try self.makeListData(new_ref, list.len + 1);
        return Value{ ._type = l._type, .data = data };
    }

    fn opListConcat(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const ls = try self.resolve(rf, i, inst.arg0, effects);
        const arr = switch (ls._type) {
            .array => |a| a,
            else => return error.TypeMismatch,
        };
        var lty = try self.heapType(arr.elem);
        defer lty.deinit();
        if (!effects) {
            return self.zeroValue(try self.dyn(arr.elem));
        }
        const n = arr.len;
        const elem_ty = lty.x.list.elem;
        const e = try self.bitSizeType(elem_ty);

        const list_bytes = LIST_BYTES;
        var buf: std.ArrayList(u8) = .empty;
        var total_len: u32 = 0;
        for (0..n) |k| {
            const lv = ls.data[k * list_bytes ..][0..list_bytes];
            const l = decodeList(lv);
            const blob = try self.readBlob(l.ref);
            const blob_bytes = (l.len * e + 7) / 8;
            try buf.appendSlice(self.aa(), blob[0..blob_bytes]);
            total_len += l.len;
        }
        const new_ref = try self.postListData(buf.items, elem_ty, total_len);
        const data = try self.makeListData(new_ref, total_len);
        return Value{ ._type = try self.dyn(arr.elem), .data = data };
    }

    /// EQ(a: T, b: T) evaluates to a Bit that is 1 if a and b are equal
    /// (content equality), else 0.
    fn opEq(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const a = try self.resolve(rf, i, inst.arg0, effects);
        const b = try self.resolve(rf, i, inst.arg1, effects);
        const equal = a.data.len == b.data.len and std.mem.eql(u8, a.data, b.data);
        const buf = try self.aa().alloc(u8, 1);
        buf[0] = if (equal) 1 else 0;
        return .{ ._type = .{ .bit = .{} }, .data = buf };
    }

    /// MUX(table: Array[T, 2^n], sel: Array[Bit, n]) evaluates to table[sel].
    /// The table has already been evaluated; this is a plain lookup and does
    /// not perform any conditional execution.
    fn opMux(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const table = try self.resolve(rf, i, inst.arg0, effects);
        const sel = try self.resolve(rf, i, inst.arg1, effects);
        const idx = readU32(sel.data);
        const a = switch (table._type) {
            .array => |a| a,
            else => return error.TypeMismatch,
        };
        if (idx >= a.len) return error.IndexOutOfRange;
        const e = try self.bitSizeType(a.elem);
        const data = try self.sliceBits(table.data, idx * e, e);
        return .{ ._type = try self.dyn(a.elem), .data = data };
    }

    /// ASK(port, value) sends `value` to the host on `port` and
    /// evaluates to the response. The port must evaluate to a Port value
    /// (its 256-bit token is dispatched through the registered IOHandler);
    /// the value is posted to the store and passed as an AnyValue. In a dead
    /// arm (effects off) the host is not contacted.
    fn opAsk(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        if (!effects) {
            // A dead arm: skip the host; a zero AnyValue placeholder keeps the
            // cell structurally sized and UNITE will not select it.
            return self.zeroValue(.{ .any_value = .{} });
        }
        const handler = self.io_handler orelse return error.NoIOHandler;
        const port_val = try self.resolve(rf, i, inst.arg0, effects);
        if (dynCode(port_val._type) != .PORT) return error.TypeMismatch;
        if (port_val.data.len < 32) return error.InvalidDataLength;
        const value_val = try self.resolve(rf, i, inst.arg1, effects);

        var port: myc.Port(void, void) = undefined;
        @memcpy(std.mem.asBytes(&port), port_val.data[0..32]);

        const value_cid = try self.postValue(value_val.data, value_val._type);
        const any_value = myc.AnyValue{ ._type = try self.anyType(value_val._type), .ref = .{ .cid = value_cid } };

        const result = try handler.interact(handler.ctx, port, any_value, self.mem.rw());
        return self.loadAnyValue(result);
    }

    /// POST(x: T) posts x's bytes to the store and evaluates to a Ref[T].
    fn opPost(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const x = try self.resolve(rf, i, inst.arg0, effects);
        const ty = try self.refType(try self.anyType(x._type));
        if (!effects) return self.zeroValue(try self.dyn(ty));
        // The blob's salt is derived from the posted value's own type
        // (values.storeKey), not from the result Ref's descriptor.
        const x_at = try self.anyType(x._type);
        const sk: stores.CID = if (try x._type.containsRefs(self.io, self.aa(), self.reader())) x_at.ref.cid else 0;
        const cid = try self.mem.rw().post(self.io, sk, x.data);
        const data = try self.aa().alloc(u8, 32);
        @memcpy(data[0..32], std.mem.asBytes(&cid));
        return .{ ._type = try self.dyn(ty), .data = data };
    }

    /// POST_RUN(x: Array[T, n]) => Ref[Run[T]]. Posts the packed element bits,
    /// keyed by the Run type (independent of n), and returns a Ref to a Run of
    /// them.
    fn opPostRun(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const x = try self.resolve(rf, i, inst.arg0, effects);
        const arr = switch (x._type) {
            .array => |a| a,
            else => return error.TypeMismatch,
        };
        const run_at = try self.runType(arr.elem);
        const ty = try self.refType(run_at);
        if (!effects) return self.zeroValue(try self.dyn(ty));
        const sk: stores.CID = if (try x._type.containsRefs(self.io, self.aa(), self.reader())) run_at.ref.cid else 0;
        const cid = try self.mem.rw().post(self.io, sk, x.data);
        const data = try self.aa().alloc(u8, 32);
        @memcpy(data[0..32], std.mem.asBytes(&cid));
        return .{ ._type = try self.dyn(ty), .data = data };
    }

    /// LOAD(ref: Ref[T]) evaluates to the value referenced by ref.
    fn opLoad(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const ref = try self.resolve(rf, i, inst.arg0, effects);
        const r = switch (ref._type) {
            .ref => |r| r,
            else => return error.TypeMismatch,
        };
        if (!effects) return self.zeroValueAt(r.elem);
        const cid = readCID(ref.data[0..32]);
        const blob = try self.readBlob(cid);
        return .{ ._type = try self.dyn(r.elem), .data = blob };
    }

    /// ANYVALUE_UNWRAP(ty: Type, av: AnyValue) evaluates to the Ref[T] the
    /// AnyValue cell holds, where T is the compile-time type node `ty`. Like
    /// CRAFT's exemplar, `ty` is self-describing: its static type names the
    /// expected type and its value bits are never read. The AnyValue's carried
    /// descriptor must match it. On mismatch it reports a Panic —halting the
    /// machine, never aborting the Zig process. No value is loaded; this is
    /// how a spore program recovers the Ref a context value holds (e.g. the
    /// build context's stdin/stdout/stderr ports, which the host marshals as
    /// AnyValue-wrapped Port tokens) so it can be forwarded to ASK or packed
    /// into an Input/Output sum case. Like LOAD, it reads regardless of effects
    /// mode: the operand is expected to be a real cell.
    fn opAnyValueUnwrap(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const ty_val = try self.resolve(rf, i, inst.arg0, effects);
        const expected = try self.anyType(ty_val._type);
        const av_val = try self.resolve(rf, i, inst.arg1, effects);
        if (dynCode(av_val._type) != .ANY_VALUE) return error.TypeMismatch;
        const ref_ty = myc.DynType{ .ref = .{ .elem = expected } };
        // Typecheck mode has no real cell contents: the dynamic descriptor an
        // AnyValue carries is only known when effects run, so contribute the
        // expected type's shape and defer the descriptor check to runtime.
        if (!effects) return self.zeroValue(ref_ty);
        const av_bytes = @bitSizeOf(myc.AnyValue) / 8;
        if (av_val.data.len < av_bytes) return error.InvalidDataLength;
        var av: myc.AnyValue = undefined;
        @memcpy(std.mem.asBytes(&av)[0..av_bytes], av_val.data[0..av_bytes]);
        if (!anyTypeEqual(av._type, expected)) return error.Panic;
        const buf = try self.aa().alloc(u8, 32);
        @memcpy(buf, std.mem.asBytes(&av.ref.cid));
        return .{ ._type = ref_ty, .data = buf };
    }

    /// ANYTYPE_UNWRAP(ty: Type, at: AnyType) evaluates to the Ref the AnyType
    /// box holds, where `ty` names the described type. The box's Type2 must
    /// match the expected type's Type2; on mismatch it reports a Panic. No
    /// descriptor is loaded.
    fn opAnyTypeUnwrap(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const ty_val = try self.resolve(rf, i, inst.arg0, effects);
        const expected = try self.anyType(ty_val._type);
        const at_val = try self.resolve(rf, i, inst.arg1, effects);
        if (dynCode(at_val._type) != .ANY_TYPE) return error.TypeMismatch;
        const ref_ty = myc.DynType{ .ref = .{ .elem = expected } };
        if (!effects) return self.zeroValue(ref_ty);
        const at_bytes = @bitSizeOf(myc.AnyType) / 8;
        if (at_val.data.len < at_bytes) return error.InvalidDataLength;
        var at: myc.AnyType = undefined;
        @memcpy(std.mem.asBytes(&at)[0..at_bytes], at_val.data[0..at_bytes]);
        if (at.type2.code != expected.type2.code or at.type2.data != expected.type2.data) return error.Panic;
        const buf = try self.aa().alloc(u8, 32);
        @memcpy(buf, std.mem.asBytes(&at.ref.cid));
        return .{ ._type = ref_ty, .data = buf };
    }

    /// MAKE_ANYTYPE(refT: Ref[T], t2: Type2) assembles the AnyType format
    /// (Ref to the descriptor plus its Type2 code). It performs no store
    /// access.
    fn opMakeAnyType(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const ref = try self.resolve(rf, i, inst.arg0, effects);
        if (ref._type != .ref) return error.TypeMismatch;
        const t2 = try self.resolve(rf, i, inst.arg1, effects);
        if (t2._type != .type2) return error.TypeMismatch;
        const at_bytes = @bitSizeOf(myc.AnyType) / 8;
        const buf = try self.aa().alloc(u8, at_bytes);
        @memset(buf, 0);
        const rn = @min(ref.data.len, 32);
        @memcpy(buf[0..rn], ref.data[0..rn]);
        const tn = @min(t2.data.len, 4);
        @memcpy(buf[32..][0..tn], t2.data[0..tn]);
        return .{ ._type = .{ .any_type = .{} }, .data = buf };
    }

    /// MAKE_ANYVALUE(refV: Ref[V], refT: Ref[T], t2: Type2) assembles the
    /// AnyValue format (value Ref ++ type Ref ++ Type2). It performs no store
    /// access.
    fn opMakeAnyValue(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const ref_v = try self.resolve(rf, i, inst.arg0, effects);
        if (ref_v._type != .ref) return error.TypeMismatch;
        const ref_t = try self.resolve(rf, i, inst.arg1, effects);
        if (ref_t._type != .ref) return error.TypeMismatch;
        const t2 = try self.resolve(rf, i, inst.arg2, effects);
        if (t2._type != .type2) return error.TypeMismatch;
        const av_bytes = @bitSizeOf(myc.AnyValue) / 8;
        const buf = try self.aa().alloc(u8, av_bytes);
        @memset(buf, 0);
        const vn = @min(ref_v.data.len, 32);
        @memcpy(buf[0..vn], ref_v.data[0..vn]);
        const rn = @min(ref_t.data.len, 32);
        @memcpy(buf[32..][0..rn], ref_t.data[0..rn]);
        const tn = @min(t2.data.len, 4);
        @memcpy(buf[64..][0..tn], t2.data[0..tn]);
        return .{ ._type = .{ .any_value = .{} }, .data = buf };
    }

    // ------------------------------------------------------------------
    // I3 helpers

    fn opProc(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const inv = try self.resolve(rf, i, inst.arg0, effects);
        const outv = try self.resolve(rf, i, inst.arg1, effects);
        const pv = try self.resolve(rf, i, inst.arg2, effects);
        // The in/out operands are self-describing type nodes (like CRAFT's
        // exemplar): their static types name the proc's input/output, and
        // their value bits are never read.
        const in_ty = try self.anyType(inv._type);
        const out_ty = try self.anyType(outv._type);

        const ref = try myc.post(myc.ProcType, self.io, self.mem.wo(), myc.ProcType{ .in = in_ty, .out = out_ty });
        const proc_ty: myc.AnyType = .{ .ref = ref.castOpaque(), .type2 = SELF_PROC };
        return .{ ._type = try self.dyn(proc_ty), .data = pv.data };
    }

    fn opSection(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const arr = try self.resolve(rf, i, inst.arg0, effects);
        const start = readU32((try self.resolve(rf, i, inst.arg1, effects)).data);
        const end = readU32((try self.resolve(rf, i, inst.arg2, effects)).data);
        const a = switch (arr._type) {
            .array => |a| a,
            else => return error.TypeMismatch,
        };
        if (end < start or end > a.len) return error.OutOfRange;
        const n = end - start;
        const e = try self.bitSizeType(a.elem);
        const data = try self.sliceBits(arr.data, start * e, n * e);
        const ty = try self.arrayType(a.elem, n);
        return .{ ._type = try self.dyn(ty), .data = data };
    }

    fn opListSection(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const l = try self.resolve(rf, i, inst.arg0, effects);
        const start = readU32((try self.resolve(rf, i, inst.arg1, effects)).data);
        const end = readU32((try self.resolve(rf, i, inst.arg2, effects)).data);
        const list = decodeList(l.data);
        const elem_ty = switch (l._type) {
            .list => |lt| lt.elem,
            else => return error.TypeMismatch,
        };

        if (end < start or end > list.len) return error.OutOfRange;
        const n = end - start;
        const e = try self.bitSizeType(elem_ty);
        const blob = try self.readBlob(list.ref);
        const data = try self.sliceBits(blob, start * e, n * e);
        const ty = try self.arrayType(elem_ty, n);
        return .{ ._type = try self.dyn(ty), .data = data };
    }

    fn opArraySlice(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const arr = try self.resolve(rf, i, inst.arg0, effects);
        const start = readU32((try self.resolve(rf, i, inst.arg1, effects)).data);
        const end = readU32((try self.resolve(rf, i, inst.arg2, effects)).data);
        const a = switch (arr._type) {
            .array => |a| a,
            else => return error.TypeMismatch,
        };

        if (end < start or end > a.len) return error.OutOfRange;
        const n = end - start;
        const e = try self.bitSizeType(a.elem);
        const bits = try self.sliceBits(arr.data, start * e, n * e);
        const new_ref = try self.postListData(bits, a.elem, n);
        const data = try self.makeListData(new_ref, n);
        const ty = try self.listType(a.elem);
        return .{ ._type = try self.dyn(ty), .data = data };
    }

    fn opListSlice(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const l = try self.resolve(rf, i, inst.arg0, effects);
        const start = readU32((try self.resolve(rf, i, inst.arg1, effects)).data);
        const end = readU32((try self.resolve(rf, i, inst.arg2, effects)).data);
        const list = decodeList(l.data);
        const elem_ty = switch (l._type) {
            .list => |lt| lt.elem,
            else => return error.TypeMismatch,
        };

        if (end < start or end > list.len) return error.OutOfRange;
        const n = end - start;
        const e = try self.bitSizeType(elem_ty);
        const blob = try self.readBlob(list.ref);
        const bits = try self.sliceBits(blob, start * e, n * e);
        const new_ref = try self.postListData(bits, elem_ty, n);
        const data = try self.makeListData(new_ref, n);
        return .{ ._type = l._type, .data = data };
    }
    fn opSetSlot(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const arr = try self.resolve(rf, i, inst.arg0, effects);
        const idx = readU32((try self.resolve(rf, i, inst.arg1, effects)).data);
        const x = try self.resolve(rf, i, inst.arg2, effects);
        const a = switch (arr._type) {
            .array => |a| a,
            else => return error.TypeMismatch,
        };
        if (idx >= a.len) return error.IndexOutOfRange;
        const e = try self.bitSizeType(a.elem);
        if (try self.bitSize(x) != e) return error.TypeMismatch;
        const total = try self.bitSize(arr);
        const buf = try self.aa().alloc(u8, (total + 7) / 8);
        @memset(buf, 0);
        writeBits(buf, 0, total, arr.data, 0);
        writeBits(buf, idx * e, e, x.data, 0);
        return .{ ._type = arr._type, .data = buf };
    }

    /// opBitArrayLiteral evaluates a BITARRAY_LITERAL: an Array[Bit, n] whose
    /// element i is payload bit i, n the position of the payload's first
    /// (most significant) 1 bit. The all-zero payload encodes Array[Bit, 28]
    /// holding 0.
    fn opBitArrayLiteral(self: *VM, payload: u28) !Value {
        const n: u32 = myc.bitArrayLen(payload);
        const ty = try self.arrayType(try self.bitType(), @intCast(n));
        const buf = try self.aa().alloc(u8, (n + 7) / 8);
        @memset(buf, 0);
        const data: u28 = myc.bitArrayData(payload);
        for (0..n) |i| {
            if ((data >> @intCast(i)) & 1 == 1) {
                buf[i / 8] |= @as(u8, 1) << @intCast(i % 8);
            }
        }
        return .{ ._type = try self.dyn(ty), .data = buf };
    }

    /// opSizeLiteral evaluates a SIZE_LITERAL: the payload zero-extended to a
    /// 32-bit Size (Array[Bit, 32]), low bits first.
    fn opSizeLiteral(self: *VM, payload: u28) !Value {
        const ty = try self.arrayType(try self.bitType(), 32);
        const buf = try self.aa().alloc(u8, 4);
        const v: u32 = payload;
        @memcpy(buf[0..4], std.mem.asBytes(&v));
        return .{ ._type = try self.dyn(ty), .data = buf };
    }

    /// sizeTypeValue evaluates the SIZE_TYPE literal: the type of a Size,
    /// which is Array[Bit, 32]. The value is the type descriptor itself — the
    /// packed types.Array blob ({ elem: AnyType, len: u32 }), the same layout
    /// arrayType() posts — and its own type is Type2.Array, the type of an
    /// ArrayType. Mirrors ROOT, which evaluates to Type2 typed by
    /// Type2._Type2.
    fn sizeTypeValue(self: *VM) !Value {
        const elem = try self.bitType();
        const buf = try self.aa().alloc(u8, AT_BYTES + 4);
        @memcpy(buf[0..AT_BYTES], anyTypeBytes(elem));
        const len: u32 = 32;
        @memcpy(buf[AT_BYTES..][0..4], std.mem.asBytes(&len));
        return Value{ ._type = .{ .type2 = myc.Type2.Array }, .data = buf };
    }

    fn opSetField(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        const prod = try self.resolve(rf, i, inst.arg0, effects);
        const idx = readU32((try self.resolve(rf, i, inst.arg1, effects)).data);
        const x = try self.resolve(rf, i, inst.arg2, effects);
        const fields = switch (prod._type) {
            .product => |p| p,
            else => return error.FieldOutOfRange,
        };
        if (idx >= fields.len) return error.FieldOutOfRange;
        const sizes = try self.aa().alloc(usize, fields.len);
        var total: usize = 0;
        for (fields, 0..) |f, k| {
            sizes[k] = try self.bitSizeType(f);
            total += sizes[k];
        }
        if (try self.bitSize(x) != sizes[idx]) return error.TypeMismatch;
        var off: usize = 0;
        for (0..idx) |k| off += sizes[k];
        const buf = try self.aa().alloc(u8, (total + 7) / 8);
        @memset(buf, 0);
        writeBits(buf, 0, total, prod.data, 0);
        writeBits(buf, off, sizes[idx], x.data, 0);
        return .{ ._type = prod._type, .data = buf };
    }

    // ------------------------------------------------------------------
    // Conditional-definition helpers
    //
    // A value's `defined` bitmap tracks which of its cells are defined. The
    // canonical map of a value is all-ones when `defined` is empty. Cells are:
    //   - leaf types        -> 1 cell
    //   - Array             -> len cells
    //   - Product           -> one cell per field

    /// cellCount returns the number of top-level cells in `v`. An Array is a
    /// container (one cell per element) unless it is a bare n-bit scalar,
    /// i.e. Array(Bit, n) — which is how all integers/bytes are encoded. A
    /// Product contributes the sum of its fields' cells, so the per-cell
    /// condition bitmaps threaded through nested concat chains stay aligned
    /// with the elements they describe.
    fn cellCount(self: *VM, v: Value) !usize {
        return switch (v._type) {
            .array => |a| if (isBitLeaf(a.elem)) 1 else a.len,
            .product => |p| blk: {
                var total: usize = 0;
                for (p) |f| total += try self.cellCountAt(f);
                break :blk total;
            },
            else => 1,
        };
    }

    /// cellCountAt returns the number of leaf cells in a value of type `at`.
    /// Products sum their fields' cell counts recursively, so a cell index
    /// uniquely identifies a leaf cell across any nesting depth. This
    /// recursive model is used by allDefined (COND marking), mergeDefined
    /// (CONCAT), defMap, and cellDefined. elementAt uses the same recursive
    /// indexing to return the leaf cell at a given index.
    fn cellCountAt(self: *VM, at: myc.AnyType) !usize {
        var ht = try self.heapType(at);
        defer ht.deinit();
        return switch (ht.x) {
            .array => |a| if (isBitLeaf(a.elem)) 1 else a.len,
            .product => |p| blk: {
                var total: usize = 0;
                for (p) |f| total += try self.cellCountAt(f);
                break :blk total;
            },
            else => 1,
        };
    }

    /// defMap returns the canonical per-cell defined bitmap for `v` (an
    /// all-ones bitmap of `cellCount` bits when `v.defined` is empty).
    /// Cell `k` is bit `k` of the bitmap (little-endian, tight-packed).
    fn defMap(self: *VM, v: Value) ![]const u8 {
        if (v.defined.len != 0) return v.defined;
        const n = try self.cellCount(v);
        const buf = try self.aa().alloc(u8, (n + 7) / 8);
        @memset(buf, 0);
        for (0..n) |k| buf[k / 8] |= @as(u8, 1) << @intCast(k % 8);
        return buf;
    }

    /// cellDefined reports whether cell `k` of `v` is defined.
    fn cellDefined(self: *VM, v: Value, k: usize) !bool {
        const m = try self.defMap(v);
        return (m[k / 8] >> @intCast(k % 8)) & 1 == 1;
    }

    /// cellDefinedSingle builds a single-cell defined bitmap from the status
    /// of cell `k` of `v`, for a value produced by selecting that cell.
    /// For a bare bit-scalar (Array[Bit, n]) the cell index is always 0.
    /// For a nested product, cell k is a flat field index; the recursive
    /// cell offset is the sum of cell counts of fields before k, so the
    /// defined check matches the first leaf cell of that field.
    fn cellDefinedSingle(self: *VM, v: Value, k: usize) ![]const u8 {
        const cell = switch (v._type) {
            .array => |a| if (isBitLeaf(a.elem)) 0 else k,
            .product => |p| blk: {
                var off: usize = 0;
                for (0..k) |j| off += try self.cellCountAt(p[j]);
                break :blk off;
            },
            else => k,
        };
        const on = try self.cellDefined(v, cell);
        const buf = try self.aa().alloc(u8, 1);
        buf[0] = if (on) 1 else 0;
        return buf;
    }

    /// allDefined conditions every cell of `v` on `on`, for COND/COND_NOT.
    fn allDefined(self: *VM, v: Value, on: bool) ![]const u8 {
        const n = try self.cellCount(v);
        const buf = try self.aa().alloc(u8, (n + 7) / 8);
        @memset(buf, if (on) 0xFF else 0x00);
        return buf;
    }

    /// mergeDefined repacks the per-cell defined bitmaps of `vs` into a single
    /// tight bit map (one bit per cell, in order), so a composite carries each
    /// operand's per-cell conditions.
    fn mergeDefined(self: *VM, vs: []const Value) ![]const u8 {
        var total_cells: usize = 0;
        for (vs) |v| total_cells += try self.cellCount(v);
        const out = try self.aa().alloc(u8, (total_cells + 7) / 8);
        @memset(out, 0);

        var bit_off: usize = 0;
        for (vs) |v| {
            const m = try self.defMap(v);
            const ncells = try self.cellCount(v);
            for (0..ncells) |c| {
                if ((m[c / 8] >> @intCast(c % 8)) & 1 == 1) {
                    const d = bit_off + c;
                    out[d / 8] |= @as(u8, 1) << @intCast(d % 8);
                }
            }
            bit_off += ncells;
        }
        return out;
    }

    /// elementAt returns cell `k` of an Array or Product value as a leaf with
    /// its conditions removed. Products may nest (a concat chain creates a
    /// nested product), so the cell index is resolved recursively over each
    /// field's own cell count, mirroring cellCountAt.
    fn elementAt(self: *VM, v: Value, k: usize) !Value {
        return switch (v._type) {
            .array => |a| blk: {
                const e = try self.bitSizeType(a.elem);
                const data = try self.sliceBits(v.data, k * e, e);
                break :blk Value{ ._type = try self.dyn(a.elem), .data = data };
            },
            .product => |p| blk: {
                var remaining = k;
                const sizes = try self.aa().alloc(usize, p.len);
                for (p, 0..) |f, j| sizes[j] = try self.bitSizeType(f);
                var off: usize = 0;
                for (p, 0..) |f, j| {
                    const ncells = try self.cellCountAt(f);
                    if (remaining < ncells) {
                        const seed = try self.sliceBits(v.data, off, sizes[j]);
                        if (ncells == 1) break :blk Value{ ._type = try self.dyn(f), .data = seed };
                        break :blk try self.elementAt(Value{ ._type = try self.dyn(f), .data = seed }, remaining);
                    }
                    remaining -= ncells;
                    off += sizes[j];
                }
                return error.FieldOutOfRange;
            },
            else => {
                if (k != 0) return error.FieldOutOfRange;
                return v;
            },
        };
    }

    // ------------------------------------------------------------------
    // Type/value construction helpers

    /// craftType interprets a node value that evaluates to a type (either an
    /// AnyType or a Type2) into a concrete AnyType descriptor.
    fn craftType(self: *VM, t: Value) !myc.AnyType {
        return switch (t._type) {
            .any_type => blk: {
                if (t.data.len < AT_BYTES) return error.InvalidDataLength;
                break :blk myc.AnyType{
                    .ref = .{ .cid = readCID(t.data[0..32]) },
                    .type2 = readType2(t.data[32..36]),
                };
            },
            .type2 => blk: {
                if (t.data.len < @sizeOf(myc.Type2)) return error.InvalidDataLength;
                var t2: myc.Type2 = undefined;
                @memcpy(std.mem.asBytes(&t2), t.data[0..@sizeOf(myc.Type2)]);
                break :blk try self.anyType(.{ .type2 = t2 });
            },
            else => error.NotAType,
        };
    }

    /// productType builds a Product-of-n descriptor from a list of field
    /// descriptors.
    fn productType(self: *VM, fields: []const myc.AnyType) !myc.AnyType {
        const blen = fields.len * AT_BYTES;
        const buf = try self.aa().alloc(u8, blen);
        for (fields, 0..) |f, k| {
            @memcpy(buf[k * AT_BYTES ..][0..AT_BYTES], anyTypeBytes(f));
        }
        const sk = stores.hash(0, std.mem.asBytes(&myc.Type2.Product(@intCast(fields.len))));
        const ref = try self.mem.rw().post(self.io, sk, buf);
        return myc.AnyType{ .ref = .{ .cid = ref }, .type2 = myc.Type2.Product(@intCast(fields.len)) };
    }

    /// arrayType builds an Array descriptor of n elements of type `elem`.
    pub fn arrayType(self: *VM, elem: myc.AnyType, n: u32) !myc.AnyType {
        const buf = try self.aa().alloc(u8, AT_BYTES + 4);
        @memcpy(buf[0..AT_BYTES], anyTypeBytes(elem));
        @memcpy(buf[AT_BYTES..], std.mem.asBytes(&n));
        const sk = stores.hash(0, std.mem.asBytes(&myc.Type2.Array));
        const ref = try self.mem.rw().post(self.io, sk, buf);
        return myc.AnyType{ .ref = .{ .cid = ref }, .type2 = myc.Type2.Array };
    }

    /// listType builds a List descriptor of elements of type `elem`.
    fn listType(self: *VM, elem: myc.AnyType) !myc.AnyType {
        const buf = try self.aa().alloc(u8, AT_BYTES);
        @memcpy(buf[0..AT_BYTES], anyTypeBytes(elem));
        const sk = stores.hash(0, std.mem.asBytes(&myc.Type2.List));
        const ref = try self.mem.rw().post(self.io, sk, buf);
        return myc.AnyType{ .ref = .{ .cid = ref }, .type2 = myc.Type2.List };
    }

    /// runType builds a Run descriptor of elements of type `elem`. Its payload
    /// is keyed like any types.Run value (see dyn.Type.post), so the returned
    /// descriptor's cid is the list storeKey shared by every list of `elem`.
    pub fn runType(self: *VM, elem: myc.AnyType) !myc.AnyType {
        const buf = try self.aa().alloc(u8, AT_BYTES);
        @memcpy(buf[0..AT_BYTES], anyTypeBytes(elem));
        const sk = stores.hash(0, std.mem.asBytes(&myc.Type2.Run));
        const ref = try self.mem.rw().post(self.io, sk, buf);
        return myc.AnyType{ .ref = .{ .cid = ref }, .type2 = myc.Type2.Run };
    }

    /// refType builds a Ref-of-elem descriptor.
    fn refType(self: *VM, elem: myc.AnyType) !myc.AnyType {
        const buf = try self.aa().alloc(u8, AT_BYTES);
        @memcpy(buf[0..AT_BYTES], anyTypeBytes(elem));
        const sk = stores.hash(0, std.mem.asBytes(&myc.Type2.Ref));
        const ref = try self.mem.rw().post(self.io, sk, buf);
        return myc.AnyType{ .ref = .{ .cid = ref }, .type2 = myc.Type2.Ref };
    }

    /// bitType builds the type of a Bit value.
    pub fn bitType(self: *VM) !myc.AnyType {
        const ref = try myc.post(myc.BitType, self.io, self.mem.wo(), .{});
        return myc.AnyType{ .ref = ref.castOpaque(), .type2 = myc.Type2.Bit };
    }

    /// bitConst builds a constant Bit value (0 or 1) for ZERO/ONE.
    fn bitConst(self: *VM, b: u1) !Value {
        const buf = try self.aa().alloc(u8, 1);
        buf[0] = b;
        return .{ ._type = .{ .bit = .{} }, .data = buf };
    }

    /// packFields packs the semantic bits of `fields` back-to-back, matching
    /// a Product's bit layout.
    fn packFields(self: *VM, fields: []const Value) ![]u8 {
        const sizes = try self.aa().alloc(usize, fields.len);
        var total: usize = 0;
        for (fields, 0..) |f, k| {
            sizes[k] = try self.bitSize(f);
            total += sizes[k];
        }
        const out = try self.aa().alloc(u8, (total + 7) / 8);
        @memset(out, 0);
        var off: usize = 0;
        for (fields, 0..) |f, k| {
            writeBits(out, off, sizes[k], f.data, 0);
            off += sizes[k];
        }
        return out;
    }

    // ------------------------------------------------------------------
    // Low-level store/value access

    /// reader returns an RO that reads the external store first and falls
    /// back to the VM's own writable store (where VM-built descriptors and
    /// values are posted). Content-addressing makes this safe. Use this (not
    /// store) as the source when syncing a VM-produced value into an external
    /// store: the value's own blob likely lives in the VM's writable store,
    /// but the type descriptors it references were posted at compile time
    /// into the external store.
    pub fn reader(self: *VM) stores.RO {
        return .{
            .ptr = self,
            .getFn = roGet,
            .hashFn = self.ro.hashFn,
            .existsFn = roExists,
        };
    }

    pub fn heapType(self: *VM, at: myc.AnyType) !myc.ManagedType {
        return myc.ManagedType.init(self.io, self.arena.allocator(), self.reader(), at);
    }

    pub fn bitSizeType(self: *VM, at: myc.AnyType) !myc.Size {
        var ht = try self.heapType(at);
        defer ht.deinit();
        return ht.x.sizeOf(self.io, self.arena.allocator(), self.reader());
    }

    /// arrayElem returns the element descriptor of an Array AnyType.
    pub fn arrayElem(self: *VM, at: myc.AnyType) !myc.AnyType {
        var ht = try self.heapType(at);
        defer ht.deinit();
        return switch (ht.x) {
            .array => |a| a.elem,
            else => error.NotAnArray,
        };
    }

    /// typeContainsRefs reports whether values of the type named by `at` can
    /// carry refs outside their inline representation.
    pub fn typeContainsRefs(self: *VM, at: myc.AnyType) !bool {
        var ht = try self.heapType(at);
        defer ht.deinit();
        return ht.x.containsRefs(self.io, self.arena.allocator(), self.reader());
    }

    fn bitSize(self: *VM, v: Value) !myc.Size {
        return v._type.sizeOf(self.io, self.arena.allocator(), self.reader());
    }

    /// dyn converts an AnyType descriptor into its runtime dyn.Type form,
    /// deep-copying any product/sum field slices into the arena so the value
    /// outlives the temporary ManType arena.
    fn dyn(self: *VM, at: myc.AnyType) !myc.DynType {
        var ht = try self.heapType(at);
        defer ht.deinit();
        return dupDyn(self.arena.allocator(), ht.x);
    }

    /// anyType converts a runtime dyn.Type back into an AnyType descriptor,
    /// posting its payload to the VM's writable store.
    pub fn anyType(self: *VM, ty: myc.DynType) !myc.AnyType {
        return myc.AnyType.initDyn(self.io, self.mem.rw().wo(), ty);
    }

    /// dupDyn deep-copies a dyn.Type into `allocator`, so the product/sum
    /// field slices that a ManType loaded into its own arena survive that
    /// arena's deinit.
    fn dupDyn(allocator: std.mem.Allocator, ty: myc.DynType) !myc.DynType {
        return switch (ty) {
            .sum => |s| blk: {
                const buf = try allocator.allocWithOptions(myc.AnyType, s.len, .@"1", null);
                for (s, 0..) |e, k| buf[k] = e;
                break :blk .{ .sum = buf };
            },
            .product => |p| blk: {
                const buf = try allocator.allocWithOptions(myc.AnyType, p.len, .@"1", null);
                for (p, 0..) |e, k| buf[k] = e;
                break :blk .{ .product = buf };
            },
            else => ty,
        };
    }

    /// dynCode returns the mycelium type code a runtime dyn.Type names. A bare
    /// `.type2` value *is* a mycelium type, so it reports the code of the
    /// Type2 it carries rather than the generic TYPE2 code.
    fn dynCode(ty: myc.DynType) myc.TypeCode {
        return switch (ty) {
            .type2 => |t2| t2.code,
            else => ty.mtype().code,
        };
    }

    fn aa(self: *VM) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// alloc exposes the VM's arena allocator, for accelerator implementations
    /// that build result values.
    pub fn alloc(self: *VM) std.mem.Allocator {
        return self.aa();
    }

    fn readBlob(self: *VM, cid: stores.CID) ![]u8 {
        const r = self.reader();
        var stack: [stores.MAX_BLOB_SIZE]u8 = undefined;
        const n = try r.get(self.io, cid, &stack);
        const buf = try self.aa().alloc(u8, n);
        @memcpy(buf, stack[0..n]);
        return buf;
    }

    fn sliceBits(self: *VM, src: []const u8, bit_off: usize, count: usize) ![]u8 {
        const out = try self.aa().alloc(u8, (count + 7) / 8);
        @memset(out, 0);
        writeBits(out, 0, count, src, bit_off);
        return out;
    }

    fn makeListData(self: *VM, ref: stores.CID, len: u32) ![]u8 {
        const buf = try self.aa().alloc(u8, LIST_BYTES);
        @memset(buf, 0);
        @memcpy(buf[0..32], std.mem.asBytes(&ref));
        @memcpy(buf[32..36], std.mem.asBytes(&len));
        return buf;
    }

    pub fn loadAnyValue(self: *VM, any_val: myc.AnyValue) !Value {
        const buf = try self.arena.allocator().alloc(u8, 4096);
        const data = try self.loadData(any_val.ref.cid, buf) orelse return error.UnknownRef;
        return Value{ ._type = try self.dyn(any_val._type), .data = data };
    }

    fn opPanic(self: *VM, rf: *Frame, i: usize, inst: anytype, effects: bool) !Value {
        _ = effects;
        _ = inst;
        _ = i;
        _ = rf;
        _ = self;
        return error.Panic;
    }
};

// ----------------------------------------------------------------------
// Erased-value decoding helpers

const DecodedList = struct { ref: stores.CID, len: u32 };

fn decodeList(data: []const u8) DecodedList {
    if (data.len < 36) return .{ .ref = 0, .len = 0 };
    return .{ .ref = readCID(data[0..32]), .len = readU32(data[32..36]) };
}

fn decodeProc(v: Value) myc.Proc(anyopaque, anyopaque) {
    var p: myc.Proc(anyopaque, anyopaque) = undefined;
    @memcpy(std.mem.asBytes(&p)[0..PROC_BYTES], v.data[0..PROC_BYTES]);
    return p;
}

fn decodeLazy(v: Value) myc.Lazy(anyopaque) {
    var l: myc.Lazy(anyopaque) = undefined;
    @memcpy(std.mem.asBytes(&l), v.data[0..@sizeOf(myc.Lazy(anyopaque))]);
    return l;
}

// ----------------------------------------------------------------------
// Bit helpers

/// isBitLeaf reports whether an element type is a bare Bit, i.e. whether an
/// Array(elem, n) is an n-bit scalar rather than a multi-cell container.
fn isBitLeaf(at: myc.AnyType) bool {
    return at.type2.code == .BIT;
}

fn anyTypeBytes(at: myc.AnyType) []const u8 {
    const s = std.mem.asBytes(&at);
    return s[0..AT_BYTES];
}

/// anyTypeEqual reports whether two AnyType descriptors name the same type:
/// the same type-code/payload and the same content-addressed descriptor ref.
pub fn anyTypeEqual(a: myc.AnyType, b: myc.AnyType) bool {
    return a.ref.cid == b.ref.cid and a.type2.code == b.type2.code and a.type2.data == b.type2.data;
}

fn readType2(data: []const u8) myc.Type2 {
    var t2: myc.Type2 = undefined;
    @memcpy(std.mem.asBytes(&t2), data[0..@sizeOf(myc.Type2)]);
    return t2;
}

fn readU32(data: []const u8) u32 {
    var v: u32 = 0;
    const n = @min(4, data.len);
    for (0..n) |k| v |= @as(u32, data[k]) << @intCast(8 * k);
    return v;
}

/// tagBits returns the number of tag bits a Sum over `n` cases needs: 0 for
/// a single case, else ceil(log2(n)).
fn tagBits(n: usize) usize {
    if (n <= 1) return 0;
    var bits: usize = 1;
    while ((@as(usize, 1) << @intCast(bits)) < n) bits += 1;
    return bits;
}

fn readCID(data: []const u8) stores.CID {
    var c: stores.CID = 0;
    const n = @min(32, data.len);
    for (0..n) |k| c |= @as(stores.CID, data[k]) << @intCast(8 * k);
    return c;
}

fn byteBit(data: []const u8, bit_idx: usize) u8 {
    if (bit_idx / 8 >= data.len) return 0;
    return (data[bit_idx / 8] >> @intCast(bit_idx % 8)) & 1;
}

/// writeBits copies `count` bits starting at bit `src_off` of `src` into
/// `out` starting at bit `bit_off`, clearing each destination bit first.
fn writeBits(out: []u8, bit_off: usize, count: usize, src: []const u8, src_off: usize) void {
    for (0..count) |i| {
        const d = bit_off + i;
        const mask: u8 = @as(u8, 1) << @intCast(d % 8);
        out[d / 8] &= ~mask;
        if (byteBit(src, src_off + i) == 1) {
            out[d / 8] |= mask;
        }
    }
}

// ----------------------------------------------------------------------
// Overlay RO callbacks

fn roGet(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
    const self: *VM = @ptrCast(@alignCast(ptr));
    if (self.ro.get(io, cid, buf)) |n| return n else |err| switch (err) {
        error.BlobNotFound => {},
        error.EndOfStream => return 0,
        else => return err,
    }
    return self.mem.ro().get(io, cid, buf) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => err,
    };
}

fn roHash(ptr: *anyopaque, salt: stores.CID, data: []const u8) stores.CID {
    const self: *VM = @ptrCast(@alignCast(ptr));
    return self.ro.hash(salt, data);
}

fn roExists(ptr: *anyopaque, io: std.Io, cids: []const stores.CID) anyerror!bool {
    const self: *VM = @ptrCast(@alignCast(ptr));
    if (try self.ro.exists(io, cids)) return true;
    return self.mem.ro().exists(io, cids);
}

test {
    _ = @import("vm_test.zig");
}
