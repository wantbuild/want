const std = @import("std");
const myc = @import("mycelium");
const Prog = @import("vm.zig").Prog;

pub const Context = struct {
    self: ?Type = null,
    input: ?Type = null,
    data: ?Type = null,
};

/// bit_type backs static B32 element pointers in result types (see WHICH).
const bit_type: Type = .Bit;

pub fn analyze(allocator: std.mem.Allocator, prog: Prog, ctx: Context) ![]NodeInfo {
    const infos = try allocator.alloc(NodeInfo, prog.nodes.len);
    errdefer allocator.free(infos);

    for (prog.nodes, 0..) |node, i| {
        const node_type: Type = switch (node) {
            .i0 => |inst| switch (inst.op) {
                .ROOT => Type{ .Type2 = myc.Type2._Type2 }, // ROOT evaluates to Type2
                .SELF => ctx.self orelse return error.MissingSelfContext,
                .INPUT => ctx.input orelse return error.MissingInputContext,
                .DATA => ctx.data orelse return error.MissingDataContext,
                .ZERO => Type.Bit,
                .ONE => Type.Bit,
                .SIZE => unreachable,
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
            },
            .i2 => |inst| switch (inst.op) {
                .CRAFT => try resolveType(infos, i, inst.arg0), // result type is arg0's static type
                .CONCAT => Type.Opaque, // product of [arg0, arg1]; fields are dynamic
                .SLOT => blk: {
                    const t = try resolveType(infos, i, inst.arg0);
                    if (t == .Array) break :blk t.Array.elem.*;
                    break :blk Type.Opaque;
                },
                .FIELD => blk: {
                    // The field index is dynamic so the element type is not
                    // statically known; still require a Product or Sum operand.
                    const t = try resolveType(infos, i, inst.arg0);
                    if (t == .Product or t == .Sum) break :blk Type.Opaque;
                    return error.TypeMismatch;
                },
                .APPLY => blk: {
                    const proc_type = try resolveType(infos, i, inst.arg0);
                    const input_type = try resolveType(infos, i, inst.arg1);
                    _ = input_type; // we might want to check it against proc_type.in
                    if (proc_type == .Proc) {
                        break :blk proc_type.Proc.out.*;
                    }
                    return error.TypeMismatch;
                },
                .WHICH => Type{ .Array = .{ .elem = &bit_type, .n = 32 } }, // which -> B32
                .ASK => Type.Opaque, // TODO: port effects
                .DO => try resolveType(infos, i, inst.arg1), // do(effect, b) evaluates to b
                .INTERACT => Type.Opaque, // result is the host's response, not statically known
                .ANYVALUE_UNWRAP => Type.Opaque, // result is the runtime type named by arg1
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
                    // Length is dynamic; preserve kind, unknowable length.
                    break :blk if (t == .Array) t.Array.elem.* else Type.Opaque;
                },
                .LIST_SECTION => try resolveType(infos, i, inst.arg0), // List[T] -> List[T]
                .SET_SLOT => try resolveType(infos, i, inst.arg0), // Array -> Array
                .SET_FIELD => try resolveType(infos, i, inst.arg0), // Product -> Product
                .IMM => blk: {
                    const w: u32 = inst.arg0;
                    break :blk (Type{ .Array = .{ .elem = &bit_elem, .n = w } });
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

pub fn checkProg(allocator: std.mem.Allocator, prog: Prog, ctx: Context) !void {
    const infos = try analyze(allocator, prog, ctx);
    defer allocator.free(infos);
    // The per-node input_types/gates invariants are not yet enforced;
    // `analyze` already performs dependency and operand-kind validation.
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
