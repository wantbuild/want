const std = @import("std");
const AST = @import("root.zig").AST;

pub const Value = union(enum) {
    Ref: Ref,
    String: String,
    List: List,
    Port: Port,
    Product: Product,
    Sum: Sum,
    Proc: Proc,

    pub fn @"type"(self: Value) Type {
        return switch (self) {
            .Ref => .Ref,
            .String => .String,
            .List => .List,
            .Port => .Port,
            .Product => .Product,
            .Sum => .Sum,
            .Proc => .Proc,
        };
    }
};

pub const Product = []Value;
pub const List = []Value;
pub const String = []const u8;
pub const Type = SporeType;
pub const SporeType = union(enum) {
    Ref,
    String,
    List,
    Port,
    Product,
    Sum,
    Proc,

    pub fn contains(self: SporeType, value: Value) bool {
        return switch (self) {
            .Ref => switch (value) {
                .Ref => true,
                else => false,
            },
            .String => switch (value) {
                .String => true,
                else => false,
            },
            .List => switch (value) {
                .List => true,
                else => false,
            },
            .Port => switch (value) {
                .Port => true,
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

pub const Store = std.HashMapUnmanaged(
    Ref,
    Value,
    RefContext,
    std.hash_map.default_max_load_percentage,
);

pub const CID = [32]u8;

pub const Ref = struct {
    cid: CID,
};

pub const PortFunc = *const fn (vm: *VM, value: Value) anyerror!Value;

pub const Port = struct {
    func: PortFunc,
};

const RefContext = struct {
    pub fn hash(_: RefContext, key: Ref) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&key.cid));
    }

    pub fn eql(_: RefContext, a: Ref, b: Ref) bool {
        return std.mem.eql(u8, a.cid[0..], b.cid[0..]);
    }
};

pub const Sum = struct {
    data: *Value,
    tag: u32,
};

pub const VM = struct {
    const State = struct {
        eval_steps: u64 = 0,
        next_ref_id: u64 = 1,
        scopes: std.ArrayListUnmanaged(Scope) = .empty,
        env: Scope = .{},
        store: Store = .{},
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

    fn _eval(self: *VM, source: []const u8, ast: AST) anyerror!Value {
        self.state.eval_steps += 1;

        return switch (ast.tag) {
            .SExpr => |nodes| self.evalSExpr(source, nodes),
            .Symbol => |symbol| self.evalSymbol(symbol),
            .Prim => |prim| self.evalPrim(prim),
            .Ref => |ref| .{ .Ref = .{ .cid = ref.cid } },
            .String => |string| .{ .String = string },
            .Array => |nodes| self.evalArray(source, nodes),
            .Map => error.@"don't know what to do with map",
            else => error.NotImplemented,
        };
    }

    fn evalArray(self: *VM, source: []const u8, nodes: []AST) !Value {
        const allocator = self.arena.allocator();
        const values = try allocator.alloc(Value, nodes.len);

        for (nodes, 0..) |node, i| {
            values[i] = try self._eval(source, node);
        }

        return .{ .List = values };
    }

    fn evalSExpr(self: *VM, source: []const u8, nodes: []AST) anyerror!Value {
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

    pub fn apply(self: *VM, proc: Proc, product: Product) !Value {
        return switch (try primFromProc(proc)) {
            .interact => {
                if (product.len != 2) return error.InvalidArity;

                const port = switch (product[0]) {
                    .Port => |p| p,
                    else => return error.ExpectedPort,
                };

                return try port.func(self, product[1]);
            },
            else => {
                return .{ .Product = product };
            },
        };
    }

    pub fn post(self: *VM, value: Value) !Ref {
        var cid: CID = [_]u8{0} ** 32;
        const id = self.state.next_ref_id;
        self.state.next_ref_id += 1;
        std.mem.writeInt(u64, cid[0..8], id, .little);

        const ref_value: Ref = .{ .cid = cid };
        try self.state.store.put(self.arena.allocator(), ref_value, value);
        return ref_value;
    }

    pub fn load(self: *VM, ty: Type, ref_value: Ref) !Value {
        const value = self.state.store.get(ref_value) orelse return error.UnknownRef;
        if (!ty.contains(value)) return error.TypeMismatch;
        return value;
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
                .interact => .{
                    .cid = cidForPrim(.interact),
                    .type = .Proc,
                },
                .post => .{
                    .cid = cidForPrim(.post),
                    .type = .Proc,
                },
                .load => .{
                    .cid = cidForPrim(.load),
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
                .interact => .{
                    .cid = cidForPrim(.interact),
                    .type = .Proc,
                },
                .post => .{
                    .cid = cidForPrim(.post),
                    .type = .Proc,
                },
                .load => .{
                    .cid = cidForPrim(.load),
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
            if (self.state.scopes.pop()) |popped_scope_const| {
                var popped_scope = popped_scope_const;
                popped_scope.deinit(allocator);
            }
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
        .interact => 4,
        .post => 5,
        .load => 6,
    };
    return cid;
}

fn primFromProc(proc: Proc) !AST.Prim {
    return switch (proc.cid[0]) {
        1 => .eval,
        2 => .apply,
        3 => .let,
        4 => .interact,
        5 => .post,
        6 => .load,
        else => error.UnknownProc,
    };
}
