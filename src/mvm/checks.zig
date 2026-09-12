const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const Prog = @import("vm.zig").Prog;

pub const Context = struct {
    self: ?Type = null,
    input: ?Type = null,
    data: ?Type = null,
    /// io/ro are threaded through to resolve store-backed constants (an
    /// AnyType descriptor read out of the program-data product by
    /// ANYVALUE_UNWRAP). Null in pure/test contexts, where those instructions
    /// fall back to an Opaque result type.
    io: ?std.Io = null,
    ro: ?stores.RO = null,
};

/// bit_type backs static B32 element pointers in result types (see WHICH).
const bit_type: Type = .Bit;

pub fn analyze(allocator: std.mem.Allocator, prog: Prog, ctx: Context) ![]NodeInfo {
    const infos = try allocator.alloc(NodeInfo, prog.nodes.len);
    errdefer allocator.free(infos);

    for (prog.nodes, 0..) |node, i| {
        const node_type: Type = switch (node) {
            .i0 => |inst| switch (inst.class) {
                .SPECIAL => switch (inst.payload.special) {
                    // ROOT evaluates to Type2 and SIZE_TYPE to the ArrayType
                    // of a Size; both are type-descriptor values, typed by
                    // their Type2 code.
                    .ROOT => Type{ .Type2 = myc.Type2._Type2 },
                    .SIZE_TYPE => Type{ .Type2 = myc.Type2.Array },
                    .SELF => ctx.self orelse return error.MissingSelfContext,
                    .INPUT => ctx.input orelse return error.MissingInputContext,
                    .DATA => ctx.data orelse return error.MissingDataContext,
                    .ZERO, .ONE => Type.Bit,
                    _ => return error.InvalidI0Special,
                },
                .BITARRAY_LITERAL => Type{ .Array = .{ .elem = &bit_elem, .n = myc.bitArrayLen(inst.payload.bitarray) } },
                .SIZE_LITERAL => Type{ .Array = .{ .elem = &bit_elem, .n = 32 } },
                _ => return error.InvalidI0Class,
            },
            .i1 => |inst| switch (inst.op) {
                .IDENTITY => try resolveType(infos, i, inst.arg0),
                .UNCRAFT => blk: {
                    const t = try resolveType(infos, i, inst.arg0);
                    if (t == .Distinct) break :blk t.Distinct.base.*;
                    // List[T] UNCRAFTs to Product[Ref[Array[T, n]], B32].
                    if (t == .List) {
                        const arr_elem = try allocator.create(Type);
                        arr_elem.* = t.List.elem.*;
                        const subtree = try allocator.create(Type);
                        subtree.* = Type{ .Array = .{ .elem = arr_elem, .n = std.math.maxInt(u32) } };
                        const ref = try allocator.create(Type);
                        ref.* = Type{ .Ref = .{ .elem = subtree } };
                        const len_elem = try allocator.create(Type);
                        len_elem.* = bit_type;
                        const len_arr = try allocator.create(Type);
                        len_arr.* = Type{ .Array = .{ .elem = len_elem, .n = 32 } };
                        const fields = try allocator.alloc(Type, 2);
                        fields[0] = ref.*;
                        fields[1] = len_arr.*;
                        break :blk Type{ .Product = fields };
                    }
                    break :blk t;
                },
                .POST => blk: {
                    const t = try resolveType(infos, i, inst.arg0);
                    const p = try allocator.create(Type);
                    p.* = t;
                    break :blk Type{ .Ref = .{ .elem = p } };
                },
                .LOAD => blk: {
                    const t = try resolveType(infos, i, inst.arg0);
                    if (t == .Ref) break :blk t.Ref.elem.*;
                    break :blk Type.Opaque;
                },
                .EVAL => blk: {
                    const lazy_type = try resolveType(infos, i, inst.arg0);
                    if (lazy_type == .Lazy) {
                        break :blk lazy_type.Lazy.out.*;
                    }
                    return error.TypeMismatch;
                },
                .LIST_CONCAT => blk: {
                    const t = try resolveType(infos, i, inst.arg0);
                    if (t == .Array and t.Array.elem.* == .List) break :blk t.Array.elem.*;
                    break :blk Type.Opaque;
                },
                .PANIC => Type.Opaque,
            },
            .i2 => |inst| switch (inst.op) {
                .CRAFT => try resolveType(infos, i, inst.arg0), // result type is arg0's static type
                .CONCAT => blk: {
                    // The result is a Product of the two operand types. Both
                    // operands must have statically-known types: concatenating
                    // an opaque/unknown/AnyValue cell yields only a runtime
                    // layout, which nothing downstream can reason about.
                    const a = try resolveType(infos, i, inst.arg0);
                    const b = try resolveType(infos, i, inst.arg1);
                    if (!isStaticallyKnown(a) or !isStaticallyKnown(b)) {
                        return error.StaticType;
                    }
                    const fields = try allocator.alloc(Type, 2);
                    fields[0] = a;
                    fields[1] = b;
                    break :blk Type{ .Product = fields };
                },
                .SLOT => blk: {
                    // SLOT requires an array or list operand; indexing any
                    // other cell is a static error.
                    const t = try resolveType(infos, i, inst.arg0);
                    switch (t) {
                        .Array => break :blk t.Array.elem.*,
                        .List => break :blk t.List.elem.*,
                        else => return error.StaticType,
                    }
                },
                .FIELD => blk: {
                    // FIELD requires a statically-known Product or Sum. It is
                    // a STATIC ERROR to FIELD an AnyValue even though its
                    // erasure is a product at runtime: the field layout is
                    // unknowable in advance.
                    const t = try resolveType(infos, i, inst.arg0);
                    if (t != .Product and t != .Sum) return error.StaticTypeError;
                    // A static (literal-built) index resolves the field/case
                    // type; a dynamic index (any other node) leaves the
                    // result Opaque.
                    if (staticIndexValue(prog, i - 1 - inst.arg1)) |idx| {
                        const fields: []const Type = switch (t) {
                            .Product => |fs| fs,
                            .Sum => |cs| cs,
                            else => unreachable,
                        };
                        if (idx < fields.len) break :blk fields[@intCast(idx)];
                    }
                    break :blk Type.Opaque;
                },
                .APPLY => blk: {
                    const proc_type = try resolveType(infos, i, inst.arg0);
                    const input_type = try resolveType(infos, i, inst.arg1);
                    if (proc_type != .Proc) {
                        // A statically-known non-proc callee is an error; an
                        // unknown (dynamic) callee leaves the result
                        // unconstrained rather than rejecting it.
                        if (isStaticallyKnown(proc_type)) return error.TypeMismatch;
                        break :blk Type.Opaque;
                    }
                    // Static input check: when both the argument and the
                    // callee's declared input have known widths, an apply that
                    // packs an input disagreeing with the proc's `in` descriptor
                    // is a compile-time error. The spore codegen crafts the
                    // input product from that descriptor, so a mismatch is a
                    // genuine apply-input error. An unknown width on either side
                    // keeps the inference-only fallback to avoid false positives
                    // on dynamic callees.
                    const isz = sizeOf(input_type);
                    const psz = sizeOf(proc_type.Proc.in.*);
                    if (isz != null and psz != null and isz.? != psz.?) {
                        return error.ApplyInputMismatch;
                    }
                    break :blk proc_type.Proc.out.*;
                },
                .WHICH => Type{ .Array = .{ .elem = &bit_type, .n = 32 } }, // which -> B32
                .ASK => Type.Opaque, // TODO: port effects
                .DO => try resolveType(infos, i, inst.arg1), // do(effect, b) evaluates to b
                .INTERACT => Type.Opaque, // result is the host's response, not statically known
                .ANYVALUE_UNWRAP => blk: {
                    // arg1 names the expected type: spore emits it as a
                    // field(DATA, i) constant holding an AnyType descriptor.
                    // Recover that descriptor and return its static type; a
                    // dynamic arg1 leaves the result Opaque.
                    if (descriptorConstant(prog, ctx, i - 1 - inst.arg1)) |at| {
                        if (at.ref.cid != 0) {
                            if (ctx.io != null and ctx.ro != null) {
                                break :blk try typeFromAnyType(allocator, ctx.io.?, ctx.ro.?, at);
                            }
                        }
                    }
                    break :blk Type.Opaque;
                },
                .LIST_SLOT => blk: {
                    const t = try resolveType(infos, i, inst.arg0);
                    if (t == .List) break :blk t.List.elem.*;
                    break :blk Type.Opaque;
                },
                .LIST_APPEND => try resolveType(infos, i, inst.arg0), // List[T] -> List[T]
                .COND => try resolveType(infos, i, inst.arg1), // cond(gate, x) -> x
                .COND_NOT => try resolveType(infos, i, inst.arg1), // condNot(gate, x) -> x
                .UNITE => blk: {
                    const a = try resolveType(infos, i, inst.arg0);
                    const b = try resolveType(infos, i, inst.arg1);
                    // UNITE's result is the selected operand, so its type is
                    // known when both operands share a kind.
                    break :blk if (std.meta.activeTag(a) == std.meta.activeTag(b)) a else Type.Opaque;
                },
                .EQ => Type.Bit, // eq(a, b) -> Bit
                .MUX => blk: {
                    const t = try resolveType(infos, i, inst.arg0);
                    if (t == .Array) break :blk t.Array.elem.*;
                    break :blk Type.Opaque;
                },
                .ANYTYPE_UNWRAP => unreachable,
            },
            .i3 => |inst| switch (inst.op) {
                .PROC => blk: {
                    // in/out are dynamic (values of arg0/arg1), so only the
                    // Proc kind itself is statically known.
                    _ = try resolveType(infos, i, inst.arg0);
                    _ = try resolveType(infos, i, inst.arg1);
                    _ = try resolveType(infos, i, inst.arg2);
                    break :blk Type.Opaque;
                },
                .SECTION => blk: {
                    const t = try resolveType(infos, i, inst.arg0);
                    if (t != .Array) return error.StaticType;

                    const beg = staticIndexValue(prog, i - 1 - inst.arg1) orelse return error.StaticType;
                    const end = staticIndexValue(prog, i - 1 - inst.arg2) orelse return error.StaticType;

                    if (beg > end or end > t.Array.n) return error.OutOfRange;
                    break :blk Type{ .Array = .{ .elem = t.Array.elem, .n = end - beg } };
                },
                .LIST_SECTION => blk: {
                    const t = try resolveType(infos, i, inst.arg0);
                    if (t != .List) return error.StaticType;

                    const beg = staticIndexValue(prog, i - 1 - inst.arg1) orelse return error.StaticType;
                    const end = staticIndexValue(prog, i - 1 - inst.arg2) orelse return error.StaticType;

                    if (beg > end) return error.OutOfRange;
                    break :blk Type{ .Array = .{ .elem = t.List.elem, .n = end - beg } };
                },
                .ARRAY_SLICE => blk: {
                    const t = try resolveType(infos, i, inst.arg0);
                    if (t != .Array) return error.StaticType;

                    break :blk Type{ .List = .{ .elem = t.Array.elem } };
                },
                .LIST_SLICE => blk: {
                    const t = try resolveType(infos, i, inst.arg0);
                    if (t != .List) return error.StaticType;
                    break :blk t;
                },
                .SET_SLOT => try resolveType(infos, i, inst.arg0), // Array -> Array
                .SET_FIELD => try resolveType(infos, i, inst.arg0), // Product -> Product
                .MAKE_SUM => blk: {
                    // make_sum(ty, idx, payload) evaluates to a value of the
                    // statically-known Sum type ty with idx as the active case.
                    const ty = try resolveType(infos, i, inst.arg0);
                    if (ty != .Sum) return error.TypeMismatch;
                    if (staticIndexValue(prog, i - 1 - inst.arg1)) |idx| {
                        const cases: []const Type = ty.Sum;
                        if (idx < cases.len) {
                            // The payload must be the case's size, exactly as
                            // CRAFT requires a payload to match its type.
                            const payload_ty = try resolveType(infos, i, inst.arg2);
                            const psize = sizeOf(payload_ty);
                            const csize = sizeOf(cases[@intCast(idx)]);
                            if (psize != null and csize != null and psize.? != csize.?) {
                                return error.CraftSizeMismatch;
                            }
                        }
                    }
                    break :blk ty;
                },
            },
        };

        infos[i] = NodeInfo{
            ._comptime = false,
            ._type = node_type,
            .input_types = @splat(null),
            .gates = &[_]u32{},
            .gatesNot = &[_]u32{},
        };
    }

    return infos;
}

fn resolveType(infos: []NodeInfo, current_i: usize, arg: usize) !Type {
    if (arg >= current_i) return error.InvalidNodeReference;
    const target = current_i - 1 - arg;
    return infos[target]._type;
}

/// StaticIndex is a statically-known constant index: its numeric value and
/// the number of bits it occupies.
const StaticIndex = struct {
    value: u32,
    bits: u8,
};

/// staticIndexValue returns the integer value of a node that is a static
/// constant index, or null when the node is not a static constant. A static
/// index is a single I0 literal (a 4-bit BITARRAY_LITERAL, a 32-bit
/// SIZE_LITERAL, or ZERO/ONE), or the least-significant-first CONCAT chain of
/// 4-bit literals that Builder.indexConst emits for wider constants.
/// IDENTITY aliases are followed too, so a chain survives the builder's rel8
/// ensureNear bridging.
fn staticIndexValue(prog: Prog, abs: usize) ?u32 {
    const idx = staticIndexBits(prog, abs) orelse return null;
    return idx.value;
}

fn staticIndexBits(prog: Prog, abs: usize) ?StaticIndex {
    const node = prog.nodes[abs];
    return switch (node) {
        .i0 => |inst| switch (inst.class) {
            .SPECIAL => switch (inst.payload.special) {
                .ZERO => .{ .value = 0, .bits = 1 },
                .ONE => .{ .value = 1, .bits = 1 },
                .ROOT, .DATA, .INPUT, .SELF, .SIZE_TYPE => null,
                _ => null,
            },
            .BITARRAY_LITERAL => .{
                .value = myc.bitArrayData(inst.payload.bitarray),
                .bits = myc.bitArrayLen(inst.payload.bitarray),
            },
            .SIZE_LITERAL => .{ .value = inst.payload.size_literal, .bits = 32 },
            _ => null,
        },
        .i1 => |inst| switch (inst.op) {
            .IDENTITY => staticIndexBits(prog, abs - 1 - inst.arg0),
            else => null,
        },
        .i2 => |inst| switch (inst.op) {
            .CONCAT => blk: {
                const lo = staticIndexBits(prog, abs - 1 - inst.arg0);
                const hi = staticIndexBits(prog, abs - 1 - inst.arg1);
                if (lo == null or hi == null) break :blk null;
                if (lo.?.bits + hi.?.bits > 32) break :blk null;
                break :blk .{
                    .value = lo.?.value | (hi.?.value << @intCast(lo.?.bits)),
                    .bits = lo.?.bits + hi.?.bits,
                };
            },
            else => null,
        },
        else => null,
    };
}

/// descriptorConstant recovers the AnyType descriptor stored in a constant
/// cell: a `field(DATA, i)` node reading the i-th field of the program-data
/// product, where that field's type is AnyType and its value bytes hold a
/// packed descriptor. Returns null when the node is not such a constant, the
/// field has no static size, or the data is unavailable.
fn descriptorConstant(prog: Prog, ctx: Context, abs: usize) ?myc.AnyType {
    const node = prog.nodes[abs];
    const inst = switch (node) {
        .i2 => |x| x,
        else => return null,
    };
    if (inst.op != .FIELD) return null;
    const data_i = abs - 1 - inst.arg0;
    const data_node = prog.nodes[data_i];
    if (data_node != .i0) return null;
    if (data_node.i0.class != .SPECIAL or data_node.i0.payload.special != .DATA) return null;
    const idx = staticIndexValue(prog, abs - 1 - inst.arg1) orelse return null;
    const data_ty = ctx.data orelse return null;
    const fields = switch (data_ty) {
        .Product => |fs| fs,
        else => return null,
    };
    if (idx >= fields.len) return null;
    const field_ty = fields[@intCast(idx)];
    if (field_ty != .AnyType) return null;

    // The constants product bit-packs each constant's value bits back-to-back
    // (spore Gen.buildConstProduct, matching the VM's bit-sliced FIELD
    // reads), so field i starts at the bit sum of the previous fields' sizes.
    var bit_off: usize = 0;
    for (0..idx) |k| {
        const s = sizeOf(fields[@intCast(k)]) orelse return null;
        bit_off += s;
    }
    const fsize = sizeOf(field_ty) orelse return null;
    const io = ctx.io orelse return null;
    const ro = ctx.ro orelse return null;
    var stack: [stores.MAX_BLOB_SIZE]u8 = undefined;
    const n = ro.get(io, prog.data.ref.cid, &stack) catch return null;
    const need = (bit_off + fsize + 7) / 8;
    if (need > n) return null;
    const tight = comptime (@bitSizeOf(myc.AnyType) + 7) / 8;
    var at: myc.AnyType = undefined;
    @memset(std.mem.asBytes(&at), 0);
    // A preceding non-byte-aligned constant can leave the descriptor's start
    // at a sub-byte bit offset; copy `tight` bytes bit-wise to be safe.
    readBitsInto(std.mem.asBytes(&at)[0..tight], stack[0..n], bit_off, tight * 8);
    return at;
}

/// readBitsInto copies `count` bits from `src` (starting at bit `bit_off`)
/// into `out`, little-endian, mirroring the VM's sliceBits.
fn readBitsInto(out: []u8, src: []const u8, bit_off: usize, count: usize) void {
    @memset(out, 0);
    for (0..count) |i| {
        const s = bit_off + i;
        const b = (src[s / 8] >> @intCast(s % 8)) & 1;
        if (b == 1) out[i / 8] |= @as(u8, 1) << @intCast(i % 8);
    }
}

/// isStaticallyKnown reports whether a type has a statically-known layout:
/// every codec this analyzer models, other than the erased/unknown shapes.
fn isStaticallyKnown(ty: Type) bool {
    return switch (ty) {
        .Opaque, .Unknown, .AnyValue, .Fractal => false,
        else => true,
    };
}

/// tagBits returns the number of tag bits a Sum over `n` cases needs: 0 for
/// a single case, else ceil(log2(n)). Mirrors dyn.zig sizeOf.
fn tagBits(n: usize) myc.Size {
    if (n <= 1) return 0;
    var bits: myc.Size = 1;
    while ((@as(usize, 1) << @intCast(bits)) < n) bits += 1;
    return bits;
}

/// sizeOf returns the static bit width of a type, mirroring
/// myc.dyn.HeapType.sizeOf exactly (see src/mycelium/dyn.zig). It returns
/// null when the width cannot be known statically: an Opaque/Unknown/Fractal
/// cell, or a composite containing one.
pub fn sizeOf(ty: Type) ?myc.Size {
    return switch (ty) {
        .Opaque, .Unknown, .Fractal => null,
        .Bit => 1,
        // A Type2-typed node's value is the type descriptor its code names:
        // Type2._Type2 (ROOT) is a 32-bit Type2, Type2.Array (SIZE_TYPE) is a
        // full ArrayType descriptor. Mirrors myc.dyn's sizeOf.
        .Type2 => |t2| t2.sizeOf(),
        .Array => |a| blk: {
            const elem_size = sizeOf(a.elem.*) orelse return null;
            break :blk elem_size * a.n;
        },
        .Product => |fields| blk: {
            var total: myc.Size = 0;
            for (fields) |f| {
                const s = sizeOf(f) orelse return null;
                total += s;
            }
            break :blk total;
        },
        .Sum => |cases| blk: {
            var max_bits: myc.Size = 0;
            for (cases) |c| {
                const s = sizeOf(c) orelse return null;
                max_bits = @max(max_bits, s);
            }
            break :blk max_bits + tagBits(cases.len);
        },
        .Ref, .Port => 256,
        .List, .Lazy, .Proc, .AnyProg, .AnyType => 288,
        .AnyValue => 544,
        .Distinct => |d| sizeOf(d.base.*),
    };
}

pub fn checkProg(allocator: std.mem.Allocator, prog: Prog, ctx: Context) !void {
    var fail: CheckFail = undefined;
    return checkProgReport(allocator, prog, ctx, &fail);
}

/// CheckFail describes a static-analysis failure: the mvm instruction that
/// failed, its node index, and the analyzer's error.
pub const CheckFail = struct {
    /// op is the tag name of the failing instruction, e.g. "FIELD".
    op: []const u8,
    /// at is the node index of the failing instruction.
    at: u32,
    err: anyerror,
};

/// checkProgReport is checkProg plus op/node attribution (filled into
/// `fail`), so a caller (spore codegen) can render "internal compiler error:
/// <op>: <reason>".
pub fn checkProgReport(allocator: std.mem.Allocator, prog: Prog, ctx: Context, fail: *CheckFail) anyerror!void {
    const infos = analyze(allocator, prog, ctx) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const at = failingNode(allocator, prog, ctx, e) orelse {
            fail.* = .{ .op = "?", .at = 0, .err = e };
            return e;
        };
        fail.* = .{ .op = opName(prog.nodes[at]), .at = @intCast(at), .err = e };
        return e;
    };
    defer allocator.free(infos);

    // Validate CRAFT sites: the payload's static size must equal the target
    // type's static size. A mismatch is a compile-time BitLengthMismatch.
    for (prog.nodes, 0..) |node, i| {
        const inst = switch (node) {
            .i2 => |x| x,
            else => continue,
        };
        if (inst.op != .CRAFT) continue;
        const ty_size = sizeOf(try resolveType(infos, i, inst.arg0));
        const val_size = sizeOf(try resolveType(infos, i, inst.arg1));
        // Only a statically-checkable mismatch is rejectable; when either
        // side's width is unknown the runtime check still applies.
        if (ty_size != null and val_size != null and ty_size.? != val_size.?) {
            fail.* = .{ .op = "CRAFT", .at = @intCast(i), .err = error.CraftSizeMismatch };
            return error.CraftSizeMismatch;
        }
    }
}

/// failingNode finds the first node whose analysis fails with `e`, by
/// re-running the in-order analysis on program prefixes. Analysis of node `j`
/// depends only on nodes before it, so the first failing prefix identifies
/// the failing instruction.
fn failingNode(allocator: std.mem.Allocator, prog: Prog, ctx: Context, e: anyerror) ?usize {
    var j: usize = 0;
    while (j < prog.nodes.len) : (j += 1) {
        const prefix = Prog{ .data = prog.data, .nodes = prog.nodes[0 .. j + 1] };
        const infos = analyze(allocator, prefix, ctx) catch |pe| {
            if (pe == error.OutOfMemory) return null;
            if (pe == e) return j;
            return null;
        };
        allocator.free(infos);
    }
    return null;
}

fn opName(node: myc.I) []const u8 {
    return switch (node) {
        .i0 => |x| switch (x.class) {
            .SPECIAL => switch (x.payload.special) {
                .ZERO, .ONE, .ROOT, .DATA, .INPUT, .SELF, .SIZE_TYPE => @tagName(x.payload.special),
                _ => "I0?",
            },
            .BITARRAY_LITERAL => "BITARRAY_LITERAL",
            .SIZE_LITERAL => "SIZE_LITERAL",
            _ => "I0?",
        },
        .i1 => |x| @tagName(x.op),
        .i2 => |x| @tagName(x.op),
        .i3 => |x| @tagName(x.op),
    };
}

/// typeFromAnyType converts a mycelium AnyType descriptor into a static
/// checks.Type, reading composite descriptors out of `ro`. It is the
/// store-aware counterpart to spore's typeFromAnyType/loadDynType. A
/// self/absent descriptor (`ref.cid == 0`) has no stored structure: only its
/// type code is trusted (leaf erasures), and any descriptor-bearing code maps
/// to Unknown rather than guessing a false-positive shape.
pub fn typeFromAnyType(allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, at: myc.AnyType) !Type {
    if (at.ref.cid == 0) {
        return typeFromCode(allocator, at.type2);
    }
    var ht = myc.dyn.ManType.init(io, allocator, ro, at) catch return typeFromCode(allocator, at.type2);
    defer ht.deinit();
    return typeFromDyn(allocator, io, ro, ht.x) catch typeFromCode(allocator, at.type2);
}

/// typeFromCode maps a type code to a static shape from the code alone. It is
/// the fallback when a descriptor's structure cannot be loaded (self refs, or
/// leaf erasures like Port whose ref names a value, not a type blob). Only the
/// bare erasure kind is represented; descriptor-bearing composites resolve to
/// Opaque rather than guess a false-positive shape.
fn typeFromCode(allocator: std.mem.Allocator, t2: myc.Type2) Type {
    return switch (t2.code) {
        .BIT => .Bit,
        .TYPE2 => Type{ .Type2 = t2 },
        .ANY_PROG => .AnyProg,
        .ANY_TYPE => .AnyType,
        .ANY_VALUE => .AnyValue,
        .PORT => blk: {
            const req = allocator.create(Type) catch return .Opaque;
            req.* = .Opaque;
            const resp = allocator.create(Type) catch return .Opaque;
            resp.* = .Opaque;
            break :blk Type{ .Port = .{ .req = req, .resp = resp } };
        },
        .OPAQUE => .Opaque,
        .SUM, .PRODUCT, .ARRAY, .LIST, .REF, .LAZY, .PROC, .TREE, .DISTINCT => .Opaque,
    };
}

/// typeFromDyn converts an already-decoded dynamic type into a static
/// checks.Type, recursing into descriptor-bearing children via the store.
pub fn typeFromDyn(allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, x: myc.dyn.Type) anyerror!Type {
    return switch (x) {
        .type2 => |t2| Type{ .Type2 = t2 },
        .bit => .Bit,
        .tree, .opaque_ => .Opaque,
        .array => |a| blk: {
            const elem = try allocator.create(Type);
            elem.* = try typeFromAnyType(allocator, io, ro, a.elem);
            break :blk Type{ .Array = .{ .elem = elem, .n = a.len } };
        },
        .ref => |r| blk: {
            const elem = try allocator.create(Type);
            elem.* = try typeFromAnyType(allocator, io, ro, r.elem);
            break :blk Type{ .Ref = .{ .elem = elem } };
        },
        .sum => |cases| blk: {
            const fs = try allocator.alloc(Type, cases.len);
            for (cases, 0..) |c, k| fs[k] = try typeFromAnyType(allocator, io, ro, c);
            break :blk Type{ .Sum = fs };
        },
        .product => |fields| blk: {
            const fs = try allocator.alloc(Type, fields.len);
            for (fields, 0..) |f, k| fs[k] = try typeFromAnyType(allocator, io, ro, f);
            break :blk Type{ .Product = fs };
        },
        .list => |l| blk: {
            const elem = try allocator.create(Type);
            elem.* = try typeFromAnyType(allocator, io, ro, l.elem);
            break :blk Type{ .List = .{ .elem = elem } };
        },
        .lazy => |lz| blk: {
            const out = try allocator.create(Type);
            out.* = try typeFromAnyType(allocator, io, ro, lz.out);
            break :blk Type{ .Lazy = .{ .out = out } };
        },
        .proc => |p| blk: {
            const in_ = try allocator.create(Type);
            in_.* = try typeFromAnyType(allocator, io, ro, p.in);
            const out = try allocator.create(Type);
            out.* = try typeFromAnyType(allocator, io, ro, p.out);
            break :blk Type{ .Proc = .{ .in = in_, .out = out } };
        },
        .port => blk: {
            const req = try allocator.create(Type);
            req.* = .Opaque;
            const resp = try allocator.create(Type);
            resp.* = .Opaque;
            break :blk Type{ .Port = .{ .req = req, .resp = resp } };
        },
        .distinct => |d| blk: {
            const base = try allocator.create(Type);
            base.* = try typeFromAnyType(allocator, io, ro, d.base);
            break :blk Type{ .Distinct = .{ .base = base, .mark = d.mark } };
        },
        .any_prog => .AnyProg,
        .any_type => .AnyType,
        .any_value => .AnyValue,
    };
}

pub const bit_elem: Type = .Bit;

pub const Type = union(enum) {
    Opaque,
    Bit,
    Array: struct { elem: *const Type, n: u32 },
    List: struct { elem: *const Type },
    Ref: struct { elem: *const Type },
    Sum: []const Type,
    Product: []const Type,
    Lazy: struct { out: *const Type },
    Proc: struct { in: *const Type, out: *const Type },
    Port: struct { req: *const Type, resp: *const Type },
    Distinct: struct { base: *const Type, mark: myc.AnyValue },
    Fractal: struct {
        // TODO
    },
    AnyProg,
    AnyType,
    AnyValue,
    Type2: myc.Type2,
    Unknown, // Used when type cannot be inferred
};

// NodeInfo is information about a node in the program graph.
pub const NodeInfo = struct {
    /// true if the NodeInfo is known at compile time.
    _comptime: bool,
    /// _type is the type that this node will evaluate to.
    _type: Type,
    /// input_types are constraints on the inputs types.
    input_types: [3]?Type,
    /// gates are other nodes in the same program, which must be true aka Bit(1)
    /// for this Node to exist at runtime.
    gates: []const u32,
    /// gatesNot is like gates except they must evaluate to Bit(0)
    /// for this Node to exist at runtime.
    gatesNot: []const u32,
};
