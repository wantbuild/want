const std = @import("std");
const myc = @import("../../mycelium.zig");

pub const Expr = union(enum) {
    pub const Apply = struct {
        proc: myc.Proc,
        in: *const Expr,
    };
    pub const Craft = struct {
        ty: *const Expr,
        data: *const Expr,
    };
    pub const Load = struct {
        _type: myc.AnyType,
        ref: myc.Ref,
    };
    pub const Interact = struct {
        port: *Expr,
        req: *Expr,
    };

    literal: myc.AnyValue,
    eval: *const Expr,
    apply: Apply,
    craft: Craft,
    load: Load,
    post: *Expr,
    interact: Interact,
};

const Value = struct {
    _type: myc.AnyType,
    data: []const u8,
};

const RefContext = struct {
    pub fn hash(_: RefContext, key: myc.Ref) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&key.cid));
    }

    pub fn eql(_: RefContext, a: myc.Ref, b: myc.Ref) bool {
        return a.cid == b.cid;
    }
};

const Store = std.HashMapUnmanaged(myc.Ref, []const u8, RefContext, std.hash_map.default_max_load_percentage);

pub const VM = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    store: Store,
    next_ref_id: u64,
    ro_store: myc.RO,

    pub fn init(gpa: std.mem.Allocator) VM {
        return .{
            .allocator = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .store = .{},
            .next_ref_id = 1,
            .ro_store = undefined,
        };
    }

    pub fn deinit(self: *VM) void {
        self.arena.deinit();
    }

    pub fn eval(self: *VM, ro: myc.RO, expr: Expr) anyerror!myc.AnyValue {
        self.reset();
        self.ro_store = ro;
        const copied = try self.deepCopyExpr(expr);
        return self._eval(copied.*);
    }

    fn reset(self: *VM) void {
        self.arena.deinit();
        self.arena = std.heap.ArenaAllocator.init(self.allocator);
        self.store = .{};
        self.next_ref_id = 1;
    }

    fn loadData(self: *VM, ref: myc.Ref, buf: []u8) ?[]const u8 {
        if (self.store.get(ref)) |data| return data;
        if (!self.ro_store.loadRaw(ref, buf)) return null;
        const alloc = self.arena.allocator();
        const data_copy = alloc.dupe(u8, buf) catch return null;
        self.store.put(alloc, ref, data_copy) catch return null;
        return data_copy;
    }

    fn deepCopyExpr(self: *VM, expr: Expr) anyerror!*Expr {
        const alloc = self.arena.allocator();
        const copy = try alloc.create(Expr);
        copy.* = switch (expr) {
            .literal => |v| .{ .literal = v },
            .eval => |e| .{ .eval = try self.deepCopyExpr(e.*) },
            .apply => |a| .{ .apply = .{ .proc = a.proc, .in = try self.deepCopyExpr(a.in.*) } },
            .craft => |c| .{ .craft = .{ .ty = try self.deepCopyExpr(c.ty.*), .data = try self.deepCopyExpr(c.data.*) } },
            .load => |l| .{ .load = l },
            .post => |p| .{ .post = try self.deepCopyExpr(p.*) },
            .interact => |i| .{ .interact = .{ .port = try self.deepCopyExpr(i.port.*), .req = try self.deepCopyExpr(i.req.*) } },
        };
        return copy;
    }

    fn _eval(self: *VM, expr: Expr) anyerror!myc.AnyValue {
        return switch (expr) {
            .literal => |v| v,
            .eval => |e| self._eval(e.*),
            .apply => |a| self.evalApply(a),
            .craft => |c| self.evalCraft(c),
            .load => |l| self.evalLoad(l),
            .post => |p| self.evalPost(p),
            .interact => |i| self.evalInteract(i),
        };
    }

    fn evalApply(self: *VM, a: Expr.Apply) anyerror!myc.AnyValue {
        const in_value = try self._eval(a.in.*);
        var buf: [@sizeOf(myc.AnyType)]u8 = undefined;
        const proc_data = self.loadData(a.proc.ref, buf[0..]) orelse return error.UnknownRef;
        const output_type = bytesAsAnyType(proc_data);
        return .{ ._type = output_type, .ref = in_value.ref };
    }

    fn evalCraft(self: *VM, c: Expr.Craft) anyerror!myc.AnyValue {
        const ty_value = try self._eval(c.ty.*);
        const data_value = try self._eval(c.data.*);
        var ty_buf: [@sizeOf(myc.AnyType)]u8 = undefined;
        const ty_data = self.loadData(ty_value.ref, ty_buf[0..]) orelse return error.UnknownRef;
        const any_type = bytesAsAnyType(ty_data);
        var data_buf: [4096]u8 = undefined;
        const data_bytes = self.loadData(data_value.ref, data_buf[0..]) orelse return error.UnknownRef;
        return self.postValue(.{ ._type = any_type, .data = data_bytes });
    }

    fn evalLoad(self: *VM, l: Expr.Load) anyerror!myc.AnyValue {
        if (!self.store.contains(l.ref) and !self.ro_store.exists(l.ref)) return error.UnknownRef;
        return .{ ._type = l._type, .ref = l.ref };
    }

    fn evalPost(self: *VM, p: *Expr) !myc.AnyValue {
        const inner = try self._eval(p.*);
        var buf: [4096]u8 = undefined;
        const data = self.loadData(inner.ref, buf[0..]) orelse return error.UnknownRef;
        const alloc = self.arena.allocator();
        const data_copy = try alloc.dupe(u8, data);
        const new_ref = try self.postRaw(data_copy);
        return .{
            ._type = .{
                .type2 = .{ .code = .Ref, .data = 0 },
                .ref = new_ref,
            },
            .ref = new_ref,
        };
    }

    fn evalInteract(self: *VM, i: Expr.Interact) !myc.AnyValue {
        _ = try self._eval(i.port.*);
        return self._eval(i.req.*);
    }

    fn postValue(self: *VM, value: Value) !myc.AnyValue {
        const alloc = self.arena.allocator();
        const data_copy = try alloc.dupe(u8, value.data);
        const ref = try self.postRaw(data_copy);
        return .{ ._type = value._type, .ref = ref };
    }

    fn postRaw(self: *VM, data: []const u8) !myc.Ref {
        const ref: myc.Ref = .{ .cid = self.next_ref_id };
        self.next_ref_id += 1;
        try self.store.put(self.arena.allocator(), ref, data);
        return ref;
    }
};

fn bytesAsAnyType(bytes: []const u8) myc.AnyType {
    var result: myc.AnyType = undefined;
    @memcpy(std.mem.asBytes(&result), bytes[0..@sizeOf(myc.AnyType)]);
    return result;
}

test {
    _ = @import("vm_test.zig");
}