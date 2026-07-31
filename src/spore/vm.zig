const std = @import("std");
const AST = @import("root.zig").AST;

pub const Value = union(enum) {
    Ref: Ref,
    Tree: Tree,
    Task: Task,
    Product: Product,
    Sum: Sum,
    Proc: Proc,
};

pub const Product = []Value;
pub const SporeType = union(enum) {
    Ref,
    Tree,
    Task,
    Product,
    Sum,
    Proc,

    pub fn contains(self: SporeType, value: Value) bool {
        return switch (self) {
            .Ref => switch (value) {
                .Ref => true,
                else => false,
            },
            .Tree => switch (value) {
                .Tree => true,
                else => false,
            },
            .Task => switch (value) {
                .Task => true,
                else => false,
            },
            .Product => switch (value) {
                .Product => true,
                else => false,
            },
            .Sum => switch (value) {
                .Sum => true,
                else => false,
            },
            .Proc => switch (value) {
                .Proc => true,
                else => false,
            },
        };
    }
};

pub const Proc = struct {
    cid: CID,
    type: SporeType,
};

pub const Symbol = []const u8;
pub const Scope = std.HashMapUnmanaged(
    Symbol,
    Value,
    std.hash_map.StringContext,
    std.hash_map.default_max_load_percentage,
);

pub const CID = [32]u8;

pub const Ref = struct {
    cid: CID,
};

pub const ToB = union(enum) {
    Tree: Tree,
    Ref: Ref,
};

pub const Entry = struct {
    mode: u32,
    key: []const u8,
    value: ToB,
};

pub const Tree = struct {
    nodes: []const Entry,
};

pub const Task = struct {
    op: Op,
    input: *Value,

    pub const Op = enum {
        nop,
    };
};

pub const Sum = struct {
    data: *Value,
    tag: u32,
};

pub const VM = struct {
    const State = struct {
        eval_steps: u64 = 0,
        scopes: std.ArrayListUnmanaged(Scope) = .{},
        env: Scope = .{},
    };

    backing_allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    state: State,

    pub fn init(allocator: std.mem.Allocator) VM {
        return .{
            .backing_allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .state = .{},
        };
    }

    pub fn deinit(self: *VM) void {
        self.arena.deinit();
    }

    pub fn eval(self: *VM, env: Scope, source: []const u8, ast: AST) !Value {
        self.reset();
        self.state.env = env;
        return self._eval(source, ast);
    }

    fn reset(self: *VM) void {
        self.arena.deinit();
        self.arena = std.heap.ArenaAllocator.init(self.backing_allocator);
        self.state = .{};
    }

    fn _eval(self: *VM, source: []const u8, ast: AST) !Value {
        self.state.eval_steps += 1;

        return switch (ast.tag) {
            .SExpr => |nodes| self.evalSExpr(source, nodes),
            .Symbol => |symbol| self.evalSymbol(symbol),
            .Prim => |prim| self.evalPrim(prim),
            else => error.NotImplemented,
        };
    }

    fn evalSExpr(self: *VM, source: []const u8, nodes: []AST) !Value {
        if (nodes.len == 0) return error.EmptySExpr;

        const proc = try self.evalFunction(source, nodes[0]);

        const arg_count = nodes.len - 1;
        const allocator = self.arena.allocator();
        const values = try allocator.alloc(Value, arg_count);

        var i: usize = 0;
        while (i < arg_count) : (i += 1) {
            values[i] = try self._eval(source, nodes[i + 1]);
        }

        return self.apply(proc, values);
    }

    pub fn apply(self: *VM, proc: Proc, product: Product) Value {
        _ = self;
        _ = proc;
        return .{ .Product = product };
    }

    fn evalFunction(self: *VM, source: []const u8, node: AST) !Proc {
        _ = self;
        _ = source;

        return switch (node.tag) {
            .Prim => |prim| switch (prim) {
                .eval => .{
                    .cid = cidForPrim(.eval),
                    .type = .Proc,
                },
                .apply => .{
                    .cid = cidForPrim(.apply),
                    .type = .Proc,
                },
                .let => .{
                    .cid = cidForPrim(.let),
                    .type = .Proc,
                },
            },
            else => error.ExpectedFunction,
        };
    }

    fn evalPrim(self: *VM, prim: AST.Prim) !Value {
        _ = self;

        return .{
            .Proc = switch (prim) {
                .eval => .{
                    .cid = cidForPrim(.eval),
                    .type = .Proc,
                },
                .apply => .{
                    .cid = cidForPrim(.apply),
                    .type = .Proc,
                },
                .let => .{
                    .cid = cidForPrim(.let),
                    .type = .Proc,
                },
            },
        };
    }

    pub fn let(self: *VM, source: []const u8, map_ast: AST.Map, body_ast: AST) !Value {
        const entries = map_ast;

        const allocator = self.arena.allocator();
        var scope: Scope = .{};
        errdefer scope.deinit(allocator);

        for (entries) |entry| {
            const symbol = switch (entry.left.tag) {
                .Symbol => |name| name,
                else => return error.ExpectedSymbolKey,
            };

            const value = try self._eval(source, entry.right);
            try scope.put(allocator, symbol, value);
        }

        try self.state.scopes.append(allocator, scope);
        defer {
            const popped_scope = self.state.scopes.pop();
            popped_scope.deinit(allocator);
        }

        return self._eval(source, body_ast);
    }

    fn evalSymbol(self: *VM, symbol: Symbol) !Value {
        var i = self.state.scopes.items.len;
        while (i > 0) {
            i -= 1;
            const scope = &self.state.scopes.items[i];
            if (scope.get(symbol)) |value| {
                return value;
            }
        }

        if (self.state.env.get(symbol)) |value| {
            return value;
        }

        return error.UnknownSymbol;
    }
};

fn cidForPrim(prim: AST.Prim) CID {
    var cid: CID = [_]u8{0} ** 32;
    cid[0] = switch (prim) {
        .eval => 1,
        .apply => 2,
        .let => 3,
    };
    return cid;
}
