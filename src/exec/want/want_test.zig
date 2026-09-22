const std = @import("std");
const sys = @import("../../sys/root.zig");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");
const want_exec = @import("want.zig");

test "want executor advertises its ops" {
    try std.testing.expectEqualStrings(want_exec.OP_PICK, want_exec.Executor.op_names[0]);
    try std.testing.expectEqualStrings(want_exec.OP_PLACE, want_exec.Executor.op_names[1]);
    try std.testing.expectEqualStrings(want_exec.OP_PLAN, want_exec.Executor.op_names[2]);
    try std.testing.expectEqualStrings(want_exec.OP_LS, want_exec.Executor.op_names[3]);
    try std.testing.expectEqualStrings(want_exec.OP_EMPTY_DIR, want_exec.Executor.op_names[4]);

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var ops = std.array_list.Managed(myc.String).init(alloc);
    defer ops.deinit();
    try want_exec.Executor.ops(io, store.wo(), &ops);
    try std.testing.expectEqual(@as(usize, 5), ops.items.len);
}

test "pick task round-trips" {
    const alloc = std.testing.allocator;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();
    const io = std.testing.io;
    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "a", 0o100644, "hello");
    const root = try w.flush(io);

    const task = want_exec.PickTask{ .root = root, .path = "a" };
    const av = try exec_root.task_marshaller.makeAnyValue(want_exec.PickTask, std.testing.io, store.wo(), task);
    const got = try exec_root.task_marshaller.unwrapAnyValue(want_exec.PickTask, std.testing.io, aalloc, store.ro(), av);
    try std.testing.expectEqualStrings("a", got.path);
}

// buildTree writes a small tree into `wo`: usr/bin/bash, usr/bin/foo, and
// etc/passwd, returning its Segment.
fn buildTree(wo: stores.WO) !wantfs.Segment {
    const io = std.testing.io;
    var w = wantfs.Writer.init(std.heap.page_allocator, wo);
    defer w.deinit();
    try w.putFile(io, "etc/passwd", 0o100644, "root:x:0:0:\n");
    try w.putFile(io, "usr/bin/bash", 0o100755, "bash-content");
    try w.putFile(io, "usr/bin/foo", 0o100644, "foo-content");
    return try w.flush(io);
}

// collectTree reads every file in `seg` as an owned path/content pair, in
// path order.
const TestFile = struct {
    path: []u8,
    data: std.array_list.Managed(u8),
};

fn collectTree(allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, seg: wantfs.Segment) !std.array_list.Managed(TestFile) {
    var files = std.array_list.Managed(TestFile).init(allocator);
    errdefer {
        for (files.items) |f| {
            allocator.free(f.path);
            f.data.deinit();
        }
        files.deinit();
    }

    var it = try wantfs.Iter.init(io, allocator, ro, seg, .{});
    defer it.deinit();

    var cur: ?*TestFile = null;
    while (try it.next(io)) |entry| {
        switch (entry.value) {
            .info => {
                const f = try files.addOne();
                f.* = .{ .path = try allocator.dupe(u8, entry.key.path), .data = std.array_list.Managed(u8).init(allocator) };
                cur = f;
            },
            .extent => |ext| {
                const f = cur orelse return error.ExtentWithoutFile;
                const start = f.data.items.len;
                try f.data.resize(start + ext.len);
                const got = try ro.get(io, ext.ref.cid, f.data.items[start..]);
                if (got != ext.len) return error.ShortRead;
            },
        }
    }
    return files;
}

fn freeTree(files: *std.array_list.Managed(TestFile)) void {
    for (files.items) |f| {
        files.allocator.free(f.path);
        f.data.deinit();
    }
    files.deinit();
}

// runPick spawns a want.pick job through the System's combined executor and
// returns the resulting Segment.
fn runPick(system: *sys.System, ro: stores.RO, wo: stores.WO, seg: wantfs.Segment, path: []const u8) !wantfs.Segment {
    const task = want_exec.PickTask{ .root = seg, .path = path };
    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, want_exec.OP_PICK);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.PickTask, std.testing.io, wo, task);

    const stask = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const spawned = try system.spawn(ro, stask);
    const job = spawned[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };
    return try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, ro, got);
}

test "want.pick shifts a file to the root" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    // Build the input tree in the system store so the op can read it.
    const root = try buildTree(wo);

    const picked = try runPick(&system, rw.ro(), wo, root, "/usr/bin/bash");

    var files = try collectTree(std.testing.allocator, std.testing.io, rw.ro(), picked);
    defer freeTree(&files);

    try std.testing.expectEqual(@as(usize, 1), files.items.len);
    try std.testing.expectEqualStrings("", files.items[0].path);
    try std.testing.expectEqualStrings("bash-content", files.items[0].data.items);
}

test "want.pick shifts a directory subtree to the root" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    const root = try buildTree(wo);

    const picked = try runPick(&system, rw.ro(), wo, root, "/usr/bin");

    var files = try collectTree(std.testing.allocator, std.testing.io, rw.ro(), picked);
    defer freeTree(&files);

    // Two files, now rooted at the top level.
    try std.testing.expectEqual(@as(usize, 2), files.items.len);
    try std.testing.expectEqualStrings("bash", files.items[0].path);
    try std.testing.expectEqualStrings("foo", files.items[1].path);
}

test "want.pick reports FileNotFound for a missing path" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();

    const root = try buildTree(rw.wo());

    const task = want_exec.PickTask{ .root = root, .path = "does/not/exist" };
    const op_list = try zmyc.marshal([]const u8, std.testing.io, rw.wo(), want_exec.OP_PICK);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.PickTask, std.testing.io, rw.wo(), task);
    const stask = sys.Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), stask);
    const job = spawned[1];
    try std.testing.expectError(error.FileNotFound, job.await());
}

// runPlace spawns a want.place job through the System's combined executor and
// returns the resulting Segment.
fn runPlace(system: *sys.System, ro: stores.RO, wo: stores.WO, ents: []const want_exec.PlaceEnt) !wantfs.Segment {
    const task = want_exec.PlaceTask{ .ents = ents };
    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, want_exec.OP_PLACE);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.PlaceTask, std.testing.io, wo, task);

    const stask = sys.Task{ .op_name = op_list, .input = input };
    const spawned = try system.spawn(ro, stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };
    return try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, ro, got);
}

test "want.place mounts files at names, in name order" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();
    const io = std.testing.io;

    // Two single-file Segments, each rooted at the empty path.
    var w1 = wantfs.Writer.init(std.testing.allocator, wo);
    defer w1.deinit();
    try w1.putFile(io, "", 0o100644, "alpha");
    const f1 = try w1.flush(io);

    var w2 = wantfs.Writer.init(std.testing.allocator, wo);
    defer w2.deinit();
    try w2.putFile(io, "", 0o100755, "beta");
    const f2 = try w2.flush(io);

    // Deliberately out of name order; the op must sort.
    const ents = [_]want_exec.PlaceEnt{
        .{ .name = "bin/beta", .file = f2 },
        .{ .name = "alpha.txt", .file = f1 },
    };
    const placed = try runPlace(&system, rw.ro(), wo, &ents);

    var files = try collectTree(std.testing.allocator, io, rw.ro(), placed);
    defer freeTree(&files);
    try std.testing.expectEqual(@as(usize, 2), files.items.len);
    try std.testing.expectEqualStrings("alpha.txt", files.items[0].path);
    try std.testing.expectEqualStrings("alpha", files.items[0].data.items);
    try std.testing.expectEqualStrings("bin/beta", files.items[1].path);
    try std.testing.expectEqualStrings("beta", files.items[1].data.items);

    // The merged index's first/last keys span the placed files: "alpha.txt"
    // (end_at 0) through "bin/beta" (end_at 4 = len "beta").
    var fbuf: wantfs.PathBuf = undefined;
    var lbuf: wantfs.PathBuf = undefined;
    const span = try placed.span(io, rw.ro(), &fbuf, &lbuf);
    try std.testing.expectEqualStrings("alpha.txt", span.beg.include.path);
    try std.testing.expectEqual(@as(u64, 0), span.beg.include.end_at);
    try std.testing.expectEqualStrings("bin/beta", span.end.include.path);
    try std.testing.expectEqual(@as(u64, 4), span.end.include.end_at);

    // readFileAlloc walks the info + extent entries, exercising the merged
    // per-file end_at chain.
    const beta = try wantfs.readFileAlloc(io, std.testing.allocator, rw.ro(), placed, "bin/beta");
    defer std.testing.allocator.free(beta);
    try std.testing.expectEqualStrings("beta", beta);
}

// runPlan spawns a want.plan job through the System's combined executor and
// returns the resulting wire Plan, allocated from `alloc`.
fn runPlan(alloc: std.mem.Allocator, system: *sys.System, ro: stores.RO, wo: stores.WO, cfgfs: wantfs.Segment) !want_exec.Plan {
    const task = want_exec.PlanTask{ .cfgfs = cfgfs };
    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, want_exec.OP_PLAN);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.PlanTask, std.testing.io, wo, task);

    const stask = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const spawned = try system.spawn(ro, stask);
    const job = spawned[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };
    return try exec_root.task_marshaller.unwrapAnyValue(want_exec.Plan, std.testing.io, alloc, ro, got);
}

test "want.plan returns a dummy target per planning file" {
    // The runner logs at warn by default; raise it so the op's success log
    // is visible in the test output.
    std.testing.log_level = .info;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    // Build a planning tree in the system store so the op can read it.
    var w = wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    try w.putFile(std.testing.io, "build/app.want", 0o100644, "1\n");
    try w.putFile(std.testing.io, "lib/gen.wants", 0o100644, "2\n");
    const cfgfs = try w.flush(std.testing.io);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const planned = try runPlan(arena.allocator(), &system, rw.ro(), wo, cfgfs);

    // One dummy target per planning file, in path order; dst is the file
    // path as a unit spec and src is the inert Proc placeholder.
    try std.testing.expectEqual(@as(usize, 2), planned.targets.len);
    try std.testing.expectEqualStrings("build/app.want", planned.targets[0].dst);
    try std.testing.expectEqualStrings("lib/gen.wants", planned.targets[1].dst);
    try std.testing.expectEqual(false, planned.targets[0].src.fs.prog.has_data);
}

// buildLsTree writes a small tree into `wo`: a root file "a.txt", a directory
// "sub" containing "sub/b.txt", and an empty directory "empty".
fn buildLsTree(wo: stores.WO) !wantfs.Segment {
    const io = std.testing.io;
    var w = wantfs.Writer.init(std.heap.page_allocator, wo);
    defer w.deinit();
    try w.putFile(io, "a.txt", 0o100644, "hello");
    try w.startFile(io, "empty", 0o040000);
    try w.startFile(io, "sub", 0o040000);
    try w.putFile(io, "sub/b.txt", 0o100644, "world");
    return try w.flush(io);
}

// runLs spawns a want.ls job through the System's combined executor and returns
// the resulting child list, allocated from `alloc`.
fn runLs(alloc: std.mem.Allocator, system: *sys.System, ro: stores.RO, wo: stores.WO, seg: wantfs.Segment, path: []const u8) ![][]const u8 {
    const task = want_exec.LsTask{ .root = seg, .path = path };
    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, want_exec.OP_LS);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.LsTask, std.testing.io, wo, task);

    const stask = sys.Task{ .op_name = op_list, .input = input };
    const spawned = try system.spawn(ro, stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };
    return try exec_root.task_marshaller.unwrapAnyValue([][]const u8, std.testing.io, alloc, ro, got);
}

test "want.ls lists the immediate children of the root" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    const root = try buildLsTree(wo);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const names = try runLs(arena.allocator(), &system, rw.ro(), wo, root, "");

    // Ascending byte order, deduplicated, including the empty directory.
    try std.testing.expectEqual(@as(usize, 3), names.len);
    try std.testing.expectEqualStrings("a.txt", names[0]);
    try std.testing.expectEqualStrings("empty", names[1]);
    try std.testing.expectEqualStrings("sub", names[2]);
}

test "want.ls lists a subdirectory and an empty directory" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    const root = try buildLsTree(wo);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const sub = try runLs(alloc, &system, rw.ro(), wo, root, "sub");
    try std.testing.expectEqual(@as(usize, 1), sub.len);
    try std.testing.expectEqualStrings("b.txt", sub[0]);

    const empty = try runLs(alloc, &system, rw.ro(), wo, root, "empty");
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "want.ls reports NotADirectory for a file path" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    const root = try buildLsTree(wo);

    const task = want_exec.LsTask{ .root = root, .path = "a.txt" };
    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, want_exec.OP_LS);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.LsTask, std.testing.io, wo, task);
    const stask = sys.Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    // NotADirectory is an application error: it is marshalled into the job's
    // Result.err rather than propagated as a system error.
    try std.testing.expect(res == .err);
}

test "want.emptyDir returns a root with no entries" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    const task = want_exec.EmptyDirTask{};
    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, want_exec.OP_EMPTY_DIR);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.EmptyDirTask, std.testing.io, wo, task);
    const stask = sys.Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };
    const seg = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u64, 0), seg.idx.item_count);
}
