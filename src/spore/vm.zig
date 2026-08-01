const std = @import("std");
const AST = @import("root.zig").AST;
const mycelium = @import("mycelium.zig");

pub const Value = mycelium.Value;
pub const Product = mycelium.Product;
pub const List = mycelium.List;
pub const String = mycelium.String;
pub const Type = mycelium.Type;
pub const SporeType = mycelium.SporeType;
pub const Proc = mycelium.Proc;
pub const PortFunc = mycelium.PortFunc;
pub const Port = mycelium.Port;
pub const Sum = mycelium.Sum;

const VMPortFunc = *const fn (data: *anyopaque, vm: *VM, value: Value) anyerror!Value;

pub fn portFromFunc(data: *anyopaque, func: VMPortFunc) Port {
    return .{
        .data = data,
        .func = @ptrCast(func),
        .type = .{
            .req = &unknown_type,
            .resp = &unknown_type,
        },
    };
}

pub const Symbol = []const u8;
pub const Scope = std.HashMapUnmanaged(
    Symbol,
    Value,
    std.hash_map.StringContext,
    std.hash_map.default_max_load_percentage,
);

pub const TypeScope = std.HashMapUnmanaged(
    Symbol,
    Type,
    std.hash_map.StringContext,
    std.hash_map.default_max_load_percentage,
);

pub const Store = std.HashMapUnmanaged(
    Ref,
    Value,
    RefContext,
    std.hash_map.default_max_load_percentage,
);

pub const CID = mycelium.CID;
pub const Ref = mycelium.Ref;

const VMProcFunc = *const fn (data: *anyopaque, vm: *VM, product: Product) anyerror!Value;

const ProcClosure = struct {
    signature: TypeScope,
};

const RefContext = struct {
    pub fn hash(_: RefContext, key: Ref) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&key.cid));
    }

    pub fn eql(_: RefContext, a: Ref, b: Ref) bool {
        return std.mem.eql(u8, a.cid[0..], b.cid[0..]);
    }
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
            .Table => error.@"don't know what to do with map",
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

        if (nodes[0].tag == .Prim) {
            switch (nodes[0].tag.Prim) {
                .proc_bang => return self.evalProcBang(source, nodes[1..]),
                .def => return self.evalDef(source, nodes[1..]),
                else => {},
            }
        }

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
        return try callProc(proc.@"fn", proc.data, self, product);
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
            .Prim => |prim| procForPrim(prim),
            else => error.ExpectedFunction,
        };
    }

    fn evalPrim(self: *VM, prim: AST.Prim) !Value {
        _ = self;

        return .{
            .Proc = procForPrim(prim),
        };
    }

    fn evalProcBang(self: *VM, source: []const u8, args: []const AST) !Value {
        _ = source;
        if (args.len < 2) return error.InvalidArity;

        const map_ast = switch (args[0].tag) {
            .Table => |table| table,
            else => return error.ExpectedMap,
        };

        const allocator = self.arena.allocator();
        var signature: TypeScope = .{};
        errdefer signature.deinit(allocator);
        const input_members = try allocator.alloc(Type, map_ast.len);
        var i: usize = 0;

        for (map_ast) |pair| {
            const key = switch (pair.left.tag) {
                .Symbol => |name| name,
                else => return error.ExpectedSymbolKey,
            };
            const value_type = try self.parseTypeAst(pair.right);
            try signature.put(allocator, key, value_type);
            input_members[i] = value_type;
            i += 1;
        }

        const input_type = try allocator.create(Type);
        input_type.* = .{ .Product = input_members };

        const output_value_type = try self.parseTypeAst(args[1]);
        const output_type = try allocator.create(Type);
        output_type.* = output_value_type;

        const proc_type: mycelium.ProcType = .{
            .input = input_type,
            .output = output_type,
        };

        const closure = try allocator.create(ProcClosure);
        closure.* = .{ .signature = signature };

        return .{
            .Proc = .{
                .cid = cidForPrim(.proc_bang),
                .data = @ptrCast(closure),
                .@"fn" = procClosureApply,
                ._type = proc_type,
            },
        };
    }

    fn evalDef(self: *VM, source: []const u8, args: []const AST) !Value {
        if (args.len != 2) return error.InvalidArity;

        const symbol = switch (args[0].tag) {
            .Symbol => |name| name,
            else => return error.ExpectedSymbolKey,
        };

        const value = try self._eval(source, args[1]);
        try self.define(symbol, value);
        return value;
    }

    fn parseTypeAst(self: *VM, node: AST) !Type {
        _ = self;
        return switch (node.tag) {
            .Symbol => |name| {
                if (std.mem.eql(u8, name, "String")) return .String;
                if (std.mem.eql(u8, name, "Ref")) return .{ .Ref = .{ .element = &unknown_type } };
                if (std.mem.eql(u8, name, "List")) return .{ .List = .{ .element = &unknown_type } };
                if (std.mem.eql(u8, name, "Product")) return .{ .Product = unknown_product_members[0..] };
                if (std.mem.eql(u8, name, "Sum")) return .{ .Sum = unknown_sum_members[0..] };
                if (std.mem.eql(u8, name, "Proc")) return .{ .Proc = procTypeForPrim(.proc_bang) };
                if (std.mem.eql(u8, name, "Port")) return .{ .Port = .{ .req = &unknown_type, .resp = &unknown_type } };
                return error.UnknownType;
            },
            else => error.ExpectedType,
        };
    }

    pub fn let(self: *VM, source: []const u8, table_ast: AST.Table, body_ast: AST) !Value {
        const entries = table_ast;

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

    fn define(self: *VM, symbol: Symbol, value: Value) !void {
        const allocator = self.arena.allocator();
        if (self.state.scopes.items.len == 0) {
            const scope: Scope = .{};
            try self.state.scopes.append(allocator, scope);
        }

        const scope = &self.state.scopes.items[self.state.scopes.items.len - 1];
        try scope.put(allocator, symbol, value);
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
        .proc_bang => 7,
        .def => 8,
    };
    return cid;
}

const unknown_sum_members: [0]Type = .{};
const unknown_product_members: [0]Type = .{};
const unknown_type: Type = .{ .Sum = unknown_sum_members[0..] };

fn procTypeForPrim(prim: AST.Prim) mycelium.ProcType {
    _ = prim;
    return .{
        .input = &unknown_type,
        .output = &unknown_type,
    };
}

fn procForPrim(prim: AST.Prim) Proc {
    return .{
        .cid = cidForPrim(prim),
        .data = @ptrCast(&builtin_proc_data),
        .@"fn" = switch (prim) {
            .interact => interactApply,
            else => passthroughApply,
        },
        ._type = procTypeForPrim(prim),
    };
}

fn callProc(func: mycelium.ProcFunc, data: *anyopaque, vm: *VM, product: Product) anyerror!Value {
    return try func(data, @ptrCast(vm), product);
}

fn passthroughApply(data: *anyopaque, vm_raw: *anyopaque, product: Product) anyerror!Value {
    _ = data;
    _ = vm_raw;
    return .{ .Product = product };
}

fn interactApply(data: *anyopaque, vm_raw: *anyopaque, product: Product) anyerror!Value {
    _ = data;
    if (product.len != 2) return error.InvalidArity;

    const port = switch (product[0]) {
        .Port => |p| p,
        else => return error.ExpectedPort,
    };

    return try port.func(port.data, vm_raw, product[1]);
}

fn procClosureApply(data: *anyopaque, vm_raw: *anyopaque, product: Product) anyerror!Value {
    _ = vm_raw;
    const closure: *ProcClosure = @ptrCast(@alignCast(data));
    _ = closure;
    return .{ .Product = product };
}

var builtin_proc_data: u8 = 0;
