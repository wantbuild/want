const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");

// Prog is the format of a mycelium program.
// It is what the reference in myc.AnyProg points to.
pub const Prog = struct {
    data: myc.AnyValue,
    nodes: []const myc.I,

    pub fn len(self: Prog) u32 {
        return @intCast(self.nodes.len);
    }

    pub fn sizeBytes(self: Prog) u32 {
        const sizeAv = (32 + 32 + 4);
        const sizeNodes = 4 * self.len();
        return sizeAv + sizeNodes;
    }
};

pub const Value = struct {
    _type: myc.AnyType,
    data: []const u8,
};

pub const VM = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    mem: stores.Mem,
    ro: stores.RO,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, s: stores.RO) VM {
        return .{
            .allocator = gpa,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .mem = stores.Mem.init(gpa),
            .ro = s,
        };
    }

    pub fn deinit(self: *VM) void {
        self.mem.deinit();
        self.arena.deinit();
    }

    pub fn eval(self: *VM, ro: stores.RO, lazy: myc.Lazy(anyopaque)) anyerror!myc.AnyValue {
        self.reset();
        self.ro = ro;
        return self._eval(lazy);
    }

    fn _eval(self: *VM, lazy: myc.Lazy(anyopaque)) anyerror!myc.AnyValue {
        const prog = try self.loadProg(lazy.prog);
        return self.runProg(prog, null);
    }

    pub fn apply(self: *VM, ro: stores.RO, proc: myc.Proc(anyopaque, anyopaque), args: myc.AnyValue) anyerror!myc.AnyValue {
        self.reset();
        self.ro = ro;
        return self._apply(proc, args);
    }

    fn _apply(self: *VM, proc: myc.Proc(anyopaque, anyopaque), args: myc.AnyValue) anyerror!myc.AnyValue {
        const prog = try self.loadProg(proc.prog);
        return self.runProg(prog, args);
    }

    fn reset(self: *VM) void {
        self.arena.deinit();
        self.arena = std.heap.ArenaAllocator.init(self.allocator);
        self.mem.deinit();
        self.mem = stores.Mem.init(self.allocator);
    }

    fn loadData(self: *VM, cid: stores.CID, buf: []u8) ?[]const u8 {
        if (self.mem.rw().get(self.io, cid, buf)) |n| {
            return buf[0..n];
        } else |_| {}
        if (self.ro.get(self.io, cid, buf)) |n| {
            _ = self.mem.rw().post(self.io, buf[0..n]) catch {};
            return buf[0..n];
        } else |_| {}
        return null;
    }

    fn postData(self: *VM, data: []const u8) !stores.CID {
        return self.mem.rw().post(self.io, data);
    }

    fn loadProg(self: *VM, any_prog: myc.AnyProg) anyerror!Prog {
        const alloc = self.arena.allocator();
        const sizeAv = @sizeOf(myc.AnyValue);
        const nodes_bytes_len = any_prog.len * @sizeOf(myc.I);
        const total_bytes = sizeAv + nodes_bytes_len;

        const buf = try alloc.alloc(u8, total_bytes);

        const data = self.loadData(any_prog.ref.cid, buf) orelse return error.UnknownRef;
        if (data.len != total_bytes) return error.InvalidNodesLength;

        var any_val: myc.AnyValue = undefined;
        @memcpy(std.mem.asBytes(&any_val), data[0..sizeAv]);

        const nodes_bytes: []align(@alignOf(myc.I)) const u8 = @alignCast(data[sizeAv..]);
        const nodes = std.mem.bytesAsSlice(myc.I, nodes_bytes);

        return Prog{
            .data = any_val,
            .nodes = nodes,
        };
    }

    fn runProg(self: *VM, prog: Prog, args: ?myc.AnyValue) anyerror!myc.AnyValue {
        if (prog.nodes.len == 0) {
            return prog.data;
        }

        const results = try self.arena.allocator().alloc(Value, prog.nodes.len);

        for (prog.nodes, 0..) |node, i| {
            results[i] = try self.evalNode(prog, args, results, i, node);
        }

        const final_val = results[prog.nodes.len - 1];
        const cid = try self.postData(final_val.data);
        return myc.AnyValue{ ._type = final_val._type, .ref = .{ .cid = cid } };
    }

    fn evalNode(self: *VM, prog: Prog, args: ?myc.AnyValue, results: []Value, i: usize, node: myc.I) anyerror!Value {
        return switch (node) {
            .i0 => |inst| switch (inst.op) {
                .ROOT => error.NotImplemented, // TODO: return ROOT type
                .SELF => error.NotImplemented, // TODO: return SELF
                .INPUT => {
                    const arg_val = args orelse return error.InvalidInputForLazy;
                    return self.loadAnyValue(arg_val);
                },
                .DATA => {
                    return self.loadAnyValue(prog.data);
                },
            },
            .i1 => |inst| switch (inst.op) {
                .IDENTITY => try self.resolveNode(results, i, inst.arg0),
                .UNCRAFT => error.NotImplemented,
                .UNITE => error.NotImplemented,
            },
            .i2 => |inst| switch (inst.op) {
                .CRAFT => error.NotImplemented,
                .CONCAT => error.NotImplemented,
                .SLOT => error.NotImplemented,
                .FIELD => error.NotImplemented,
                .APPLY => {
                    const proc_val = try self.resolveNode(results, i, inst.arg0);
                    const input_val = try self.resolveNode(results, i, inst.arg1);
                    if (proc_val._type.type2.code != .PROC) return error.TypeMismatch;
                    if (proc_val.data.len != @sizeOf(myc.Proc(anyopaque, anyopaque))) return error.InvalidDataLength;
                    var proc: myc.Proc(anyopaque, anyopaque) = undefined;
                    @memcpy(std.mem.asBytes(&proc), proc_val.data);

                    const input_cid = try self.postData(input_val.data);
                    const input_any_val = myc.AnyValue{ ._type = input_val._type, .ref = .{ .cid = input_cid } };

                    const res_any = try self._apply(proc, input_any_val);
                    return try self.loadAnyValue(res_any);
                },
                .EVAL => {
                    const lazy_val = try self.resolveNode(results, i, inst.arg0);
                    if (lazy_val._type.type2.code != .LAZY) return error.TypeMismatch;
                    if (lazy_val.data.len != @sizeOf(myc.Lazy(anyopaque))) return error.InvalidDataLength;
                    var lazy: myc.Lazy(anyopaque) = undefined;
                    @memcpy(std.mem.asBytes(&lazy), lazy_val.data);

                    const res_any = try self._eval(lazy);
                    return try self.loadAnyValue(res_any);
                },
                .ASK => error.NotImplemented,
                .DO => error.NotImplemented,
                .COND => error.NotImplemented,
                .COND_NOT => error.NotImplemented,
                .LIST_SLOT => error.NotImplemented,
                .LIST_APPEND => error.NotImplemented,
                .LIST_CONCAT => error.NotImplemented,
            },
            .i3 => |inst| switch (inst.op) {
                .PROC => error.NotImplemented,
                .SECTION => error.NotImplemented,
                .LIST_SECTION => error.NotImplemented,
                .SET_SLOT => error.NotImplemented,
                .SET_FIELD => error.NotImplemented,
            },
        };
    }

    fn loadAnyValue(self: *VM, any_val: myc.AnyValue) !Value {
        const buf = try self.arena.allocator().alloc(u8, 4096);
        const data = self.loadData(any_val.ref.cid, buf) orelse return error.UnknownRef;
        return Value{ ._type = any_val._type, .data = data };
    }

    fn resolveNode(self: *VM, results: []Value, i: usize, arg: usize) !Value {
        _ = self;
        if (arg >= i) return error.InvalidNodeReference;
        const target = i - 1 - arg;
        return results[target];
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
