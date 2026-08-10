const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");

// Prog is the format of a mycelium program.
// It is what the reference in myc.AnyProg points to.
pub const Prog = struct {
    data: myc.AnyValue,
    nodes: []const myc.I,

    pub fn len(self: Prog) u32 {
        return self.nodes.len;
    }

    pub fn sizeBytes(self: Prog) u32 {
        const sizeAv = (32 + 32 + 4);
        const sizeNodes = 4 * self.len();
        return sizeAv + sizeNodes;
    }
};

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
        cid: stores.CID,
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

pub const VM = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    mem: stores.Mem,
    ro: stores.RO,

    pub fn init(gpa: std.mem.Allocator) VM {
        return .{
            .allocator = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .mem = stores.Mem.init(gpa),
            .ro = undefined,
        };
    }

    pub fn deinit(self: *VM) void {
        self.mem.deinit();
        self.arena.deinit();
    }

    pub fn eval(self: *VM, ro: stores.RO, expr: Expr) anyerror!myc.AnyValue {
        self.reset();
        self.ro = ro;
        const copied = try self.deepCopyExpr(expr);
        return self._eval(copied.*);
    }

    fn reset(self: *VM) void {
        self.arena.deinit();
        self.arena = std.heap.ArenaAllocator.init(self.allocator);
        self.mem.deinit();
        self.mem = stores.Mem.init(self.allocator);
    }

    fn loadData(self: *VM, cid: stores.CID, buf: []u8) ?[]const u8 {
        if (self.mem.rw().get(cid, buf)) |n| {
            return buf[0..n];
        } else |_| {}
        if (self.ro.get(cid, buf)) |n| {
            _ = self.mem.rw().post(buf[0..n]) catch {};
            return buf[0..n];
        } else |_| {}
        return null;
    }

    fn postData(self: *VM, data: []const u8) !stores.CID {
        return self.mem.rw().post(data);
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
        const proc_data = self.loadData(a.proc.ref.cid, buf[0..]) orelse return error.UnknownRef;
        const output_type = bytesAsAnyType(proc_data);
        return .{ ._type = output_type, .ref = in_value.ref };
    }

    fn evalCraft(self: *VM, c: Expr.Craft) anyerror!myc.AnyValue {
        const ty_value = try self._eval(c.ty.*);
        const data_value = try self._eval(c.data.*);
        var ty_buf: [@sizeOf(myc.AnyType)]u8 = undefined;
        const ty_data = self.loadData(ty_value.ref.cid, ty_buf[0..]) orelse return error.UnknownRef;
        const any_type = bytesAsAnyType(ty_data);
        var data_buf: [4096]u8 = undefined;
        const data_bytes = self.loadData(data_value.ref.cid, data_buf[0..]) orelse return error.UnknownRef;
        return self.postValue(.{ ._type = any_type, .data = data_bytes });
    }

    fn evalLoad(self: *VM, l: Expr.Load) anyerror!myc.AnyValue {
        var buf: [1]u8 = undefined;
        if (self.loadData(l.cid, buf[0..]) == null) return error.UnknownRef;
        return .{ ._type = l._type, .ref = .{ .cid = l.cid } };
    }

    fn evalPost(self: *VM, p: *Expr) !myc.AnyValue {
        const inner = try self._eval(p.*);
        var buf: [4096]u8 = undefined;
        const data = self.loadData(inner.ref.cid, buf[0..]) orelse return error.UnknownRef;
        const cid = try self.postData(data);
        const ref: myc.Ref = .{ .cid = cid };
        return .{
            ._type = .{
                .type2 = .{ .code = .Ref, .data = 0 },
                .ref = ref,
            },
            .ref = ref,
        };
    }

    fn evalInteract(self: *VM, i: Expr.Interact) !myc.AnyValue {
        _ = try self._eval(i.port.*);
        return self._eval(i.req.*);
    }

    fn postValue(self: *VM, value: Value) !myc.AnyValue {
        const cid = try self.postData(value.data);
        return .{ ._type = value._type, .ref = .{ .cid = cid } };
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
