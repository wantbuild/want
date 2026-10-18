const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");
const zwasm = @import("zwasm");
pub const syscall = @import("syscall.zig");

pub const Task = struct {
    wasm_binary: []const u8,
    input: myc.AnyValue,

    pub fn toAnyValue(self: Task, io: std.Io, s: stores.WO) !myc.AnyValue {
        return exec_root.task_marshaller.makeAnyValue(Task, io, s, self);
    }

    pub fn fromAnyValue(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, val: myc.AnyValue) !Task {
        return exec_root.task_marshaller.unwrapAnyValue(Task, io, alloc, ro, val);
    }
};

pub const Executor = struct {
    state_dir: std.Io.Dir,

    pub fn init(state_dir: std.Io.Dir) Executor {
        return .{ .state_dir = state_dir };
    }

    pub const op_names = [_][]const u8{
        "wasm.run",
    };

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myccanon.SmallString)) !void {
        _ = io;
        _ = s;
        for (op_names) |name| {
            try out.append(try myccanon.SmallString.init(name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.Ctx, task: sys.Task) !sys.Result {
        _ = self;

        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const t = try Task.fromAnyValue(alloc, jc.io, jc.input().store, task.input);

        var eng = try zwasm.Engine.init(alloc, .{});
        defer eng.deinit();

        var mod = try eng.compile(t.wasm_binary);
        defer mod.deinit();

        var lk = zwasm.Linker.init(&eng);
        defer lk.deinit();
        try lk.defineWasi(.{});
        try syscall.defineSyscalls(&lk, jc);

        var inst = try lk.instantiate(&mod, .{});
        defer inst.deinit();

        const start = inst.typedFunc(fn () void, "_start");
        try start.call(.{});

        if (jc.output()) |out| {
            return out;
        }
        return error.NotImplemented;
    }
};

test "basic wasm execution" {
    const alloc = std.testing.allocator;
    const wasm_bytes = @import("embedded").want_wasm_payload_test;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    var mem_store = stores.Mem.init(alloc);
    defer mem_store.deinit();

    const empty_task = sys.Task{ .op_name = std.mem.zeroes(myccanon.SmallString), .input = .{ .ref = .{ .cid = 0 }, ._type = .{ .ref = .{ .cid = 0 }, .type2 = myc.Type2.Opaque } } };
    try tmp.dir.createDirPath(std.testing.io, "job");
    const job_dir = try tmp.dir.openDir(std.testing.io, "job", .{ .iterate = true });
    var root_job = try sys.Job.init(&system, null, .initReady(system.io, job_dir), mem_store.ro(), empty_task, .{ .created_at = 0, .random = 0 }, try sys.systemLimit());
    defer root_job.deinit();

    var jc = root_job.ctx();
    jc.store = mem_store.rw();

    var eng = try zwasm.Engine.init(alloc, .{});
    defer eng.deinit();

    var mod = try eng.compile(wasm_bytes);
    defer mod.deinit();

    var lk = zwasm.Linker.init(&eng);
    defer lk.deinit();
    try lk.defineWasi(.{});
    try syscall.defineSyscalls(&lk, &jc);

    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();

    // For WASI, there's usually a start function like _start
    const start = inst.typedFunc(fn () void, "_start");
    try start.call(.{});
    try std.testing.expect(jc.output() != null);
}
