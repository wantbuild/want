const std = @import("std");
const myc = @import("mycelium");
const Prog = @import("vm.zig").Prog;

pub const Context = struct {
    self: ?Type = null,
    input: ?Type = null,
    data: ?Type = null,
};

pub fn analyze(allocator: std.mem.Allocator, prog: Prog, ctx: Context) ![]NodeInfo {
    const infos = try allocator.alloc(NodeInfo, prog.nodes.len);
    errdefer allocator.free(infos);

    for (prog.nodes, 0..) |node, i| {
        const node_type: Type = switch (node) {
            .i0 => |inst| switch (inst.op) {
                .ROOT => Type{ .Type2 = myc.Type2._Type2() }, // ROOT evaluates to Type2
                .SELF => ctx.self orelse return error.MissingSelfContext,
                .INPUT => ctx.input orelse return error.MissingInputContext,
                .DATA => ctx.data orelse return error.MissingDataContext,
            },
            .i1 => |inst| switch (inst.op) {
                .IDENTITY => try resolveType(infos, i, inst.args[0]),
                .UNCRAFT => Type.Opaque, // TODO
                .UNITE => Type.Opaque, // TODO
            },
            .i2 => |inst| switch (inst.op) {
                .CRAFT => Type.Opaque, // TODO
                .CONCAT => Type.Opaque, // TODO
                .SLOT => Type.Opaque, // TODO
                .FIELD => Type.Opaque, // TODO
                .APPLY => blk: {
                    const proc_type = try resolveType(infos, i, inst.args[0]);
                    const input_type = try resolveType(infos, i, inst.args[1]);
                    _ = input_type; // we might want to check it against proc_type.in
                    if (proc_type == .Proc) {
                        break :blk proc_type.Proc.out.*;
                    }
                    return error.TypeMismatch;
                },
                .EVAL => blk: {
                    const lazy_type = try resolveType(infos, i, inst.args[0]);
                    if (lazy_type == .Lazy) {
                        break :blk lazy_type.Lazy.out.*;
                    }
                    return error.TypeMismatch;
                },
                .ASK => Type.Opaque, // TODO
                .DO => Type.Opaque, // TODO
                .LIST_SLOT => Type.Opaque, // TODO
                .LIST_APPEND => Type.Opaque, // TODO
                .LIST_CONCAT => Type.Opaque, // TODO
                .cond => Type.Opaque, // TODO
                .condNot => Type.Opaque, // TODO
            },
            .i3 => Type.Opaque, // TODO
        };

        infos[i] = NodeInfo{
            ._comptime = false,
            ._type = node_type,
            .input_types = [_]?Type{null} ** 3,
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
    // TODO: Add overall checks based on the analyzed NodeInfos
}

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
