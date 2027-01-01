const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");
const want = @import("want");
const cpio = @import("cpio");
const want_exec = @import("want.zig");

test "want executor advertises its ops" {
    try std.testing.expectEqualStrings(want_exec.OP_PICK, want_exec.Executor.op_names[0]);
    try std.testing.expectEqualStrings(want_exec.OP_PLACE, want_exec.Executor.op_names[1]);
    try std.testing.expectEqualStrings(want_exec.OP_ASSEMBLEFS, want_exec.Executor.op_names[2]);
    try std.testing.expectEqualStrings(want_exec.OP_PLAN, want_exec.Executor.op_names[3]);
    try std.testing.expectEqualStrings(want_exec.OP_LS, want_exec.Executor.op_names[4]);
    try std.testing.expectEqualStrings(want_exec.OP_EMPTY_DIR, want_exec.Executor.op_names[5]);
    try std.testing.expectEqualStrings(want_exec.OP_FILTER_PATHS, want_exec.Executor.op_names[6]);
    try std.testing.expectEqualStrings(want_exec.OP_SINK, want_exec.Executor.op_names[7]);
    try std.testing.expectEqualStrings(want_exec.OP_BUILD, want_exec.Executor.op_names[8]);
    try std.testing.expectEqualStrings(want_exec.OP_FILE, want_exec.Executor.op_names[9]);
    try std.testing.expectEqualStrings(want_exec.OP_CPIO, want_exec.Executor.op_names[10]);
    try std.testing.expectEqualStrings(want_exec.OP_UNCPIO, want_exec.Executor.op_names[11]);
    try std.testing.expectEqualStrings(want_exec.OP_MERGE, want_exec.Executor.op_names[12]);
    try std.testing.expectEqualStrings(want_exec.OP_AS_FS, want_exec.Executor.op_names[13]);

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var ops = std.array_list.Managed(myccanon.SmallString).init(alloc);
    defer ops.deinit();
    try want_exec.Executor.ops(io, store.wo(), &ops);
    try std.testing.expectEqual(@as(usize, 14), ops.items.len);
}

test "pick task round-trips" {
    const alloc = std.testing.allocator;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();
    const io = std.testing.io;
    var w = try wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "a", 0o100644, "hello");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    const task = want_exec.PickTask{ .root = root, .path = "a" };
    const av = try exec_root.task_marshaller.makeAnyValue(want_exec.PickTask, std.testing.io, store.wo(), task);
    const got = try exec_root.task_marshaller.unwrapAnyValue(want_exec.PickTask, std.testing.io, aalloc, store.ro(), av);
    try std.testing.expectEqualStrings("a", got.path);
}

// buildTree writes a small tree into `wo`: usr/bin/bash, usr/bin/foo, and
// etc/passwd, returning its Segment.
fn buildTree(wo: stores.WO) !wantfs.Segment {
    const io = std.testing.io;
    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    try w.putFile(io, "etc/passwd", 0o100644, "root:x:0:0:\n");
    try w.putFile(io, "usr/bin/bash", 0o100755, "bash-content");
    try w.putFile(io, "usr/bin/foo", 0o100644, "foo-content");
    return try (try w.flush(io)).clone(std.testing.allocator);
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
                const got = try ro.get(io, ext.ref, f.data.items[start..]);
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
    const op_list = try myccanon.SmallString.init(want_exec.OP_PICK);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.PickTask, std.testing.io, wo, task);

    const stask = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const spawned = try system.spawn(ro, stask);
    const job = spawned[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    return try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, ro, got);
}

test "want.pick shifts a file to the root" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // Build the input tree in the system store so the op can read it.
    const root = try buildTree(wo);
    defer root.deinit(std.testing.allocator);

    const picked = try runPick(&system, rw.ro(), wo, root, "/usr/bin/bash");
    defer picked.deinit(std.testing.allocator);

    var files = try collectTree(std.testing.allocator, std.testing.io, rw.ro(), picked);
    defer freeTree(&files);

    try std.testing.expectEqual(@as(usize, 1), files.items.len);
    try std.testing.expectEqualStrings("", files.items[0].path);
    try std.testing.expectEqualStrings("bash-content", files.items[0].data.items);
}

test "want.pick shifts a directory subtree to the root" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const root = try buildTree(wo);
    defer root.deinit(std.testing.allocator);

    const picked = try runPick(&system, rw.ro(), wo, root, "/usr/bin");
    defer picked.deinit(std.testing.allocator);

    var files = try collectTree(std.testing.allocator, std.testing.io, rw.ro(), picked);
    defer freeTree(&files);

    // Two files, now rooted at the top level.
    try std.testing.expectEqual(@as(usize, 2), files.items.len);
    try std.testing.expectEqualStrings("bash", files.items[0].path);
    try std.testing.expectEqualStrings("foo", files.items[1].path);
}

test "want.pick skips a sibling that extends the target name" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const io = std.testing.io;
    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    // "usr.txt" sorts between the target "usr" and its subtree "usr/..."
    // ('\x2e' < '/'), the same shape as a planning file beside its output
    // (build/zig-pkg.want next to the picked build/zig-pkg subtree).
    try w.putFile(io, "usr.txt", 0o100644, "sibling");
    try w.putFile(io, "usr/bin/bash", 0o100755, "bash-content");
    try w.putFile(io, "usr/bin/foo", 0o100644, "foo-content");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    const picked = try runPick(&system, rw.ro(), wo, root, "usr");
    defer picked.deinit(std.testing.allocator);

    var files = try collectTree(std.testing.allocator, io, rw.ro(), picked);
    defer freeTree(&files);

    // The sibling is not part of the subtree: only usr/bin's files re-root.
    try std.testing.expectEqual(@as(usize, 2), files.items.len);
    try std.testing.expectEqualStrings("bin/bash", files.items[0].path);
    try std.testing.expectEqualStrings("bin/foo", files.items[1].path);
}

test "want.pick keeps a directory entry with its children past a sibling" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const io = std.testing.io;
    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    // The directory's stored entry ("usr/"), a sibling that sorts before it
    // ("usr.txt": '.' orders before '/'), then the children. The scan must
    // keep the directory with its children and drop the sibling.
    try w.putFile(io, "usr.txt", 0o100644, "sibling");
    try w.push(io, .{ .key = .{ .path = "usr/", .end_at = 0 }, .value = .{ .info = .{ .mode = 0o040755 } } });
    try w.putFile(io, "usr/bin/bash", 0o100755, "bash-content");
    try w.putFile(io, "usr/bin/foo", 0o100644, "foo-content");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    const picked = try runPick(&system, rw.ro(), wo, root, "usr");
    defer picked.deinit(std.testing.allocator);

    var files = try collectTree(std.testing.allocator, io, rw.ro(), picked);
    defer freeTree(&files);

    // The directory's own entry (stripped to the root) plus its two files;
    // the sibling is not part of the subtree.
    try std.testing.expectEqual(@as(usize, 3), files.items.len);
    try std.testing.expectEqualStrings("", files.items[0].path);
    try std.testing.expectEqualStrings("bin/bash", files.items[1].path);
    try std.testing.expectEqualStrings("bin/foo", files.items[2].path);
}

test "want.pick reports FileNotFound for a missing path" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();

    const root = try buildTree(rw.wo());
    defer root.deinit(std.testing.allocator);

    const task = want_exec.PickTask{ .root = root, .path = "does/not/exist" };
    const op_list = try myccanon.SmallString.init(want_exec.OP_PICK);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.PickTask, std.testing.io, rw.wo(), task);
    const stask = sys.Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), stask);
    const job = spawned[1];
    try std.testing.expectError(error.FileNotFound, job.await());
}

// runAssembleFS spawns a want.assemblefs job through the System's combined executor and
// returns the resulting Segment.
fn runAssembleFS(system: *sys.System, ro: stores.RO, wo: stores.WO, ents: []const want_exec.AssembleEnt) !wantfs.Segment {
    const task = want_exec.AssembleFSTask{ .ents = ents };
    const op_list = try myccanon.SmallString.init(want_exec.OP_ASSEMBLEFS);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.AssembleFSTask, std.testing.io, wo, task);

    const stask = sys.Task{ .op_name = op_list, .input = input };
    const spawned = try system.spawn(ro, stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    return try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, ro, got);
}

test "want.assemblefs mounts files at names, in name order" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();
    const io = std.testing.io;

    // Two single-file Segments, each rooted at the empty path.
    var w1 = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w1.deinit();
    try w1.putFile(io, "", 0o100644, "alpha");
    const f1 = try (try w1.flush(io)).clone(std.testing.allocator);
    defer f1.deinit(std.testing.allocator);

    var w2 = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w2.deinit();
    try w2.putFile(io, "", 0o100755, "beta");
    const f2 = try (try w2.flush(io)).clone(std.testing.allocator);
    defer f2.deinit(std.testing.allocator);

    // Deliberately out of name order; the op must sort.
    const ents = [_]want_exec.AssembleEnt{
        .{ .name = "bin/beta", .file = f2 },
        .{ .name = "alpha.txt", .file = f1 },
    };
    const placed = try runAssembleFS(&system, rw.ro(), wo, &ents);
    defer placed.deinit(std.testing.allocator);

    var files = try collectTree(std.testing.allocator, io, rw.ro(), placed);
    defer freeTree(&files);
    try std.testing.expectEqual(@as(usize, 2), files.items.len);
    try std.testing.expectEqualStrings("alpha.txt", files.items[0].path);
    try std.testing.expectEqualStrings("alpha", files.items[0].data.items);
    try std.testing.expectEqualStrings("bin/beta", files.items[1].path);
    try std.testing.expectEqualStrings("beta", files.items[1].data.items);

    // The merged index's first/last keys span the placed files: "alpha.txt"
    // (end_at 0) through "bin/beta" (end_at 4 = len "beta").
    const span = try placed.spanAlloc(io, std.testing.allocator, rw.ro());
    defer wantfs.freeSpan(std.testing.allocator, span);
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

// runPlace spawns a want.place job through the System's combined executor and
// returns the resulting Segment.
fn runPlace(system: *sys.System, ro: stores.RO, wo: stores.WO, segment: wantfs.Segment, path: []const u8) !wantfs.Segment {
    const task = want_exec.PlaceTask{ .segment = segment, .path = path };
    const op_list = try myccanon.SmallString.init(want_exec.OP_PLACE);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.PlaceTask, std.testing.io, wo, task);

    const stask = sys.Task{ .op_name = op_list, .input = input };
    const spawned = try system.spawn(ro, stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    return try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, ro, got);
}

test "want.place mounts a segment under a path, the inverse of pick" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();
    const io = std.testing.io;

    // A flat single-file Segment, then place it under a directory path.
    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    try w.putFile(io, "", 0o100644, "hello");
    const file = try (try w.flush(io)).clone(std.testing.allocator);
    defer file.deinit(std.testing.allocator);

    const placed = try runPlace(&system, rw.ro(), wo, file, "a/b/c");
    defer placed.deinit(std.testing.allocator);
    const data = try wantfs.readFileAlloc(io, std.testing.allocator, rw.ro(), placed, "a/b/c");
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("hello", data);

    // Picking a/b/c back out returns the original flat file, so place and pick
    // are inverses.
    const picked = try placed.pick(io, std.testing.allocator, rw.ro(), wo, "a/b/c");
    const back = try wantfs.readFileAlloc(io, std.testing.allocator, rw.ro(), picked, "");
    defer std.testing.allocator.free(back);
    try std.testing.expectEqualStrings("hello", back);
}

// runPlan spawns a want.plan job through the System's combined executor and
// returns the resulting wire Plan, allocated from `alloc`.
fn runPlan(alloc: std.mem.Allocator, system: *sys.System, ro: stores.RO, wo: stores.WO, cfgfs: wantfs.Segment) !want.Planner.Plan {
    const task = want_exec.PlanTask{
        .cfgfs = cfgfs,
        .submods = try zmyc.marshal([]const []const u8, std.testing.io, wo, &.{}),
        .stdlib = try want.STDLIB_WANTFS(alloc, std.testing.io, wo),
        .metadata = try myccanon.makeNS(std.testing.io, wo, &.{}),
    };
    const op_list = try myccanon.SmallString.init(want_exec.OP_PLAN);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.PlanTask, std.testing.io, wo, task);

    const stask = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const spawned = try system.spawn(ro, stask);
    const job = spawned[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    return try exec_root.task_marshaller.unwrapAnyValue(want.Planner.Plan, std.testing.io, alloc, ro, got);
}

// planningSnippet is a .want file body that compiles against the UnitFile
// shape using only the spore stdlib: an empty input list and an inert do
// proc (its declared out type conforms to AnyValue, so the unit body is
// wrapped with #anyValue).
const planningSnippet =
    \\ns = (#import "core:ns")
    \\.input = []
    \\.do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }
    \\
;

// multiSnippet is a .wants file body that compiles against the MultiFile
// shape: one target with empty input and output lists and an inert do proc.
const multiSnippet =
    \\ns = (#import "core:ns")
    \\.targets = [{.input = [] .output = [] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }}]
    \\
;

test "want.plan parses a target per planning file" {
    // Keep the default (warn) level: the op's success log writes to the test
    // process's stderr, which makes `zig build` report a spurious failed
    // command for the test step (the tests still pass).

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // The System and its plan jobs live in an arena: the plan's allocations
    // are not released by the machinery yet, so they must not read as the
    // testing allocator's leaks.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), arena.allocator()));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // Build a planning tree in the system store so the op can read it. The
    // stdlib tree is empty: the snippets only import the spore stdlib (ns).
    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    try w.putFile(std.testing.io, "WANT", 0o100644, "{.deps = []}\n");
    try w.putFile(std.testing.io, "build/app.want", 0o100644, planningSnippet);
    try w.putFile(std.testing.io, "lib/gen.wants", 0o100644, multiSnippet);
    const cfgfs = try (try w.flush(std.testing.io)).clone(std.testing.allocator);
    defer cfgfs.deinit(std.testing.allocator);
    var sw = try wantfs.Writer.init(std.testing.allocator, wo);
    defer sw.deinit();
    _ = try sw.flush(std.testing.io);

    const planned = try runPlan(arena.allocator(), &system, rw.ro(), wo, cfgfs);

    // One target per planning file, in path order; each parses the body's
    // exports into the UnitFile/MultiFile shapes.
    try std.testing.expectEqual(@as(usize, 2), planned.targets.len);
    // The unit file: empty inputs; the output is the derived path (the
    // filename minus .want), rooted at the file's directory.
    try std.testing.expectEqual(@as(usize, 0), planned.targets[0].input.len);
    try std.testing.expectEqual(@as(usize, 1), planned.targets[0].output.len);
    try std.testing.expectEqualStrings("app", planned.targets[0].output[0].unit);
    try std.testing.expectEqualStrings("build", std.fs.path.dirname(planned.targets[0].defined_at.path).?);
    // The do export compiles to a real Proc.
    try std.testing.expectEqual(true, planned.targets[0].work.prog.has_data);
    // The multi file's single target is rooted at the .wants file's
    // directory, with its (empty) declared output list.
    try std.testing.expectEqual(@as(usize, 0), planned.targets[1].input.len);
    try std.testing.expectEqual(@as(usize, 0), planned.targets[1].output.len);
    try std.testing.expectEqualStrings("lib", std.fs.path.dirname(planned.targets[1].defined_at.path).?);
}

test "want.plan parses a target's needs specs" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // The System and its plan jobs live in an arena: the plan's allocations
    // are not released by the machinery yet, so they must not read as the
    // testing allocator's leaks.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), arena.allocator()));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // The stdlib tree holds a paths package under build/. The planning file
    // (also in build/) imports it explicitly as "want:build/paths". The
    // package's Set cases mirror PathSet's (empty/unit/prefix/suffix, in
    // order).
    var sw = try wantfs.Writer.init(std.testing.allocator, wo);
    defer sw.deinit();
    try sw.putFile(std.testing.io, "build/paths/paths.sp", 0o100644,
        \\.Set = (#TaggedUnion {.empty = Unit .all = Unit .unit = String .prefix = String .suffix = String .not = (#Ref Set) .and = (#List (#Ref Set))})
        \\.unit = \(x: String) Set {
        \\{.unit = x}
        \\}
        \\.prefix = \(x: String) Set {
        \\{.prefix = x}
        \\}
        \\.suffix = \(x: String) Set {
        \\{.suffix = x}
        \\}
        \\.not = \(x: Set) Set {
        \\{.not = (#post x)}
        \\}
        \\.and = \(xs: (#List Set)) Set {
        \\{.and = (#map xs \(x: Set) (#Ref Set) { (#post x) })}
        \\}
        \\
    );
    _ = try sw.flush(std.testing.io);

    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    try w.putFile(std.testing.io, "WANT", 0o100644,
        \\.deps = [
        \\    {"want", \(_: Ctx) FS LATEST},
        \\]
        \\
    );
    try w.putFile(std.testing.io, "build/app.want", 0o100644,
        \\paths = (#import "want:build/paths")
        \\ns = (#import "core:ns")
        \\.input = [(paths.unit "build.zig"), (paths.prefix "stdlib/")]
        \\.do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }
        \\
    );
    const cfgfs = try (try w.flush(std.testing.io)).clone(std.testing.allocator);
    defer cfgfs.deinit(std.testing.allocator);

    const planned = try runPlan(arena.allocator(), &system, rw.ro(), wo, cfgfs);

    // A plain string in the input list is a unit spec.
    try std.testing.expectEqual(@as(usize, 2), planned.targets[0].input.len);
    try std.testing.expectEqualStrings("build.zig", planned.targets[0].input[0].unit);
    try std.testing.expectEqualStrings("stdlib/", planned.targets[0].input[1].prefix);
    // The target is rooted at the planning file's directory, with the
    // derived single-path output.
    try std.testing.expectEqualStrings("build", std.fs.path.dirname(planned.targets[0].defined_at.path).?);
    try std.testing.expectEqual(@as(usize, 1), planned.targets[0].output.len);
    try std.testing.expectEqualStrings("app", planned.targets[0].output[0].unit);
}

test "want.plan derives a .wants file's targets" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // The System and its plan jobs live in an arena: the plan's allocations
    // are not released by the machinery yet, so they must not read as the
    // testing allocator's leaks.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), arena.allocator()));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // The module tree holds a paths package under proto/, imported with the
    // module-relative path "proto/paths", declaring the empty/unit/prefix/
    // suffix spec cases.
    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    try w.putFile(std.testing.io, "WANT", 0o100644, "{.deps = []}\n");
    try w.putFile(std.testing.io, "proto/api.wants", 0o100644,
        \\paths = (#import "proto/paths")
        \\ns = (#import "core:ns")
        \\.targets = [
        \\  {.input = [(paths.unit "src/api.proto")] .output = [(paths.suffix ".pb.go")]
        \\   .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }},
        \\  {.input = [] .output = [(paths.unit "./gen.txt")]
        \\   .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }}
        \\]
        \\
    );
    try w.putFile(std.testing.io, "proto/paths/paths.sp", 0o100644,
        \\.Set = (#TaggedUnion {.empty = Unit .all = Unit .unit = String .prefix = String .suffix = String .not = (#Ref Set) .and = (#List (#Ref Set))})
        \\.unit = \(x: String) Set {
        \\{.unit = x}
        \\}
        \\.prefix = \(x: String) Set {
        \\{.prefix = x}
        \\}
        \\.suffix = \(x: String) Set {
        \\{.suffix = x}
        \\}
        \\.not = \(x: Set) Set {
        \\{.not = (#post x)}
        \\}
        \\.and = \(xs: (#List Set)) Set {
        \\{.and = (#map xs \(x: Set) (#Ref Set) { (#post x) })}
        \\}
        \\
    );

    const cfgfs = try (try w.flush(std.testing.io)).clone(std.testing.allocator);
    defer cfgfs.deinit(std.testing.allocator);

    const planned = try runPlan(arena.allocator(), &system, rw.ro(), wo, cfgfs);

    // One target per .targets entry, all rooted at the .wants file's
    // directory.
    try std.testing.expectEqual(@as(usize, 2), planned.targets.len);
    try std.testing.expectEqualStrings("proto", std.fs.path.dirname(planned.targets[0].defined_at.path).?);
    try std.testing.expectEqualStrings("proto", std.fs.path.dirname(planned.targets[1].defined_at.path).?);
    // The first target's input and suffix output specs.
    try std.testing.expectEqual(@as(usize, 1), planned.targets[0].input.len);
    try std.testing.expectEqualStrings("src/api.proto", planned.targets[0].input[0].unit);
    try std.testing.expectEqual(@as(usize, 1), planned.targets[0].output.len);
    try std.testing.expectEqualStrings(".pb.go", planned.targets[0].output[0].suffix);
    // The second target's output spec: a leading ./ is redundant in the
    // result frame and stripped.
    try std.testing.expectEqual(@as(usize, 1), planned.targets[1].output.len);
    try std.testing.expectEqualStrings("gen.txt", planned.targets[1].output[0].unit);
}

test "want.plan makes ./ inputs relative to the planning file" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // The System and its plan jobs live in an arena: the plan's allocations
    // are not released by the machinery yet, so they must not read as the
    // testing allocator's leaks.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), arena.allocator()));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    try w.putFile(std.testing.io, "WANT", 0o100644, "{.deps = []}\n");
    try w.putFile(std.testing.io, "build/app.want", 0o100644,
        \\ns = (#import "core:ns")
        \\.input = [{.unit = "./input.txt"} {.prefix = "src/"}]
        \\.do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }
        \\
    );
    const cfgfs = try (try w.flush(std.testing.io)).clone(std.testing.allocator);
    defer cfgfs.deinit(std.testing.allocator);
    var sw = try wantfs.Writer.init(std.testing.allocator, wo);
    defer sw.deinit();
    _ = try sw.flush(std.testing.io);

    const planned = try runPlan(arena.allocator(), &system, rw.ro(), wo, cfgfs);

    // The ./ spec joins the planning file's directory; the other spec stays
    // module-root relative.
    try std.testing.expectEqual(@as(usize, 2), planned.targets[0].input.len);
    try std.testing.expectEqualStrings("build/input.txt", planned.targets[0].input[0].unit);
    try std.testing.expectEqualStrings("src/", planned.targets[0].input[1].prefix);
}

test "want.plan rejects an absolute input path" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // The System and its plan jobs live in an arena: the plan's allocations
    // are not released by the machinery yet, so they must not read as the
    // testing allocator's leaks.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), arena.allocator()));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    try w.putFile(std.testing.io, "WANT", 0o100644, "{.deps = []}\n");
    try w.putFile(std.testing.io, "build/app.want", 0o100644,
        \\ns = (#import "core:ns")
        \\.input = [{.unit = "/etc/passwd"}]
        \\.do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }
        \\
    );
    const cfgfs = try (try w.flush(std.testing.io)).clone(std.testing.allocator);
    defer cfgfs.deinit(std.testing.allocator);
    var sw = try wantfs.Writer.init(std.testing.allocator, wo);
    defer sw.deinit();
    _ = try sw.flush(std.testing.io);

    const task = want_exec.PlanTask{
        .cfgfs = cfgfs,
        .submods = try zmyc.marshal([]const []const u8, std.testing.io, wo, &.{}),
        .stdlib = try want.STDLIB_WANTFS(arena.allocator(), std.testing.io, wo),
        .metadata = try myccanon.makeNS(std.testing.io, wo, &.{}),
    };
    const op_list = try myccanon.SmallString.init(want_exec.OP_PLAN);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.PlanTask, std.testing.io, wo, task);
    const stask = sys.Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const err_val = switch (res) {
        .ok => return error.Unexpected,
        .err => |v| v,
    };
    // PlainFailure mirrors exec_root.Failure's marshaled shape (a plain
    // struct of three strings), so the strings unmarshal as slices.
    const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
    const fail = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, std.testing.io, std.testing.allocator, rw.ro(), err_val);
    defer {
        std.testing.allocator.free(fail.code);
        std.testing.allocator.free(fail.message);
        std.testing.allocator.free(fail.trace);
    }
    try std.testing.expectEqualStrings("AbsolutePath", fail.code);
    try std.testing.expect(std.mem.indexOf(u8, fail.message, "build/app.want") != null);
    try std.testing.expect(std.mem.indexOf(u8, fail.message, "may not start with '/'") != null);
}

test "want.plan rejects a .. input path" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // The System and its plan jobs live in an arena: the plan's allocations
    // are not released by the machinery yet, so they must not read as the
    // testing allocator's leaks.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), arena.allocator()));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    try w.putFile(std.testing.io, "WANT", 0o100644, "{.deps = []}\n");
    try w.putFile(std.testing.io, "build/app.want", 0o100644,
        \\ns = (#import "core:ns")
        \\.input = [{.unit = "../secret.txt"}]
        \\.do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }
        \\
    );
    const cfgfs = try (try w.flush(std.testing.io)).clone(std.testing.allocator);
    defer cfgfs.deinit(std.testing.allocator);
    var sw = try wantfs.Writer.init(std.testing.allocator, wo);
    defer sw.deinit();
    _ = try sw.flush(std.testing.io);

    const task = want_exec.PlanTask{
        .cfgfs = cfgfs,
        .submods = try zmyc.marshal([]const []const u8, std.testing.io, wo, &.{}),
        .stdlib = try want.STDLIB_WANTFS(arena.allocator(), std.testing.io, wo),
        .metadata = try myccanon.makeNS(std.testing.io, wo, &.{}),
    };
    const op_list = try myccanon.SmallString.init(want_exec.OP_PLAN);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.PlanTask, std.testing.io, wo, task);
    const stask = sys.Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const err_val = switch (res) {
        .ok => return error.Unexpected,
        .err => |v| v,
    };
    const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
    const fail = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, std.testing.io, std.testing.allocator, rw.ro(), err_val);
    defer {
        std.testing.allocator.free(fail.code);
        std.testing.allocator.free(fail.message);
        std.testing.allocator.free(fail.trace);
    }
    try std.testing.expectEqualStrings("DotDotPath", fail.code);
    try std.testing.expect(std.mem.indexOf(u8, fail.message, "may not contain '..'") != null);
}

test "want.plan reports a planning file's compile diagnostics" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // The System and its plan jobs live in an arena: the plan's allocations
    // are not released by the machinery yet, so they must not read as the
    // testing allocator's leaks.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), arena.allocator()));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // A body whose do export does not compile.
    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    try w.putFile(std.testing.io, "WANT", 0o100644, "{.deps = []}\n");
    try w.putFile(std.testing.io, "build/app.want", 0o100644,
        \\.input = []
        \\.do = missing
        \\
    );
    const cfgfs = try (try w.flush(std.testing.io)).clone(std.testing.allocator);
    defer cfgfs.deinit(std.testing.allocator);
    var sw = try wantfs.Writer.init(std.testing.allocator, wo);
    defer sw.deinit();
    _ = try sw.flush(std.testing.io);

    const task = want_exec.PlanTask{
        .cfgfs = cfgfs,
        .submods = try zmyc.marshal([]const []const u8, std.testing.io, wo, &.{}),
        .stdlib = try want.STDLIB_WANTFS(arena.allocator(), std.testing.io, wo),
        .metadata = try myccanon.makeNS(std.testing.io, wo, &.{}),
    };
    const op_list = try myccanon.SmallString.init(want_exec.OP_PLAN);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.PlanTask, std.testing.io, wo, task);
    const stask = sys.Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const err_val = switch (res) {
        .ok => return error.Unexpected,
        .err => |v| v,
    };
    // PlainFailure mirrors exec_root.Failure's marshaled shape (a plain
    // struct of three strings), so the strings unmarshal as slices.
    const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
    const fail = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, std.testing.io, std.testing.allocator, rw.ro(), err_val);
    defer {
        std.testing.allocator.free(fail.code);
        std.testing.allocator.free(fail.message);
        std.testing.allocator.free(fail.trace);
    }
    try std.testing.expectEqualStrings("CompileFailed", fail.code);
    try std.testing.expect(std.mem.indexOf(u8, fail.message, "undefined symbol") != null);
}

// buildLsTree writes a small tree into `wo`: a root file "a.txt", a directory
// "sub" containing "sub/b.txt", and an empty directory "empty".
fn buildLsTree(wo: stores.WO) !wantfs.Segment {
    const io = std.testing.io;
    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    try w.putFile(io, "a.txt", 0o100644, "hello");
    try w.startFile(io, "empty/", 0o040000);
    try w.startFile(io, "sub/", 0o040000);
    try w.putFile(io, "sub/b.txt", 0o100644, "world");
    return try (try w.flush(io)).clone(std.testing.allocator);
}

// runLs spawns a want.ls job through the System's combined executor and returns
// the resulting child list, allocated from `alloc`.
fn runLs(alloc: std.mem.Allocator, system: *sys.System, ro: stores.RO, wo: stores.WO, seg: wantfs.Segment, path: []const u8) ![][]const u8 {
    const task = want_exec.LsTask{ .root = seg, .path = path };
    const op_list = try myccanon.SmallString.init(want_exec.OP_LS);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.LsTask, std.testing.io, wo, task);

    const stask = sys.Task{ .op_name = op_list, .input = input };
    const spawned = try system.spawn(ro, stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    return try exec_root.task_marshaller.unwrapAnyValue([][]const u8, std.testing.io, alloc, ro, got);
}

test "want.ls lists the immediate children of the root" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const root = try buildLsTree(wo);
    defer root.deinit(std.testing.allocator);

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

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const root = try buildLsTree(wo);
    defer root.deinit(std.testing.allocator);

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

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const root = try buildLsTree(wo);
    defer root.deinit(std.testing.allocator);

    const task = want_exec.LsTask{ .root = root, .path = "a.txt" };
    const op_list = try myccanon.SmallString.init(want_exec.OP_LS);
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

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const task: want_exec.EmptyDirTask = {};
    const op_list = try myccanon.SmallString.init(want_exec.OP_EMPTY_DIR);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.EmptyDirTask, std.testing.io, wo, task);
    const stask = sys.Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const seg = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, rw.ro(), got);
    defer seg.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 0), seg.index.cumm_count);
}

test "want.file makes a single-file FS from bytes and mode" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const rw = system.store.rw();

    const task = want_exec.FileTask{ .data = "git metadata\n", .mode = 0o100755 };
    const op_list = try myccanon.SmallString.init(want_exec.OP_FILE);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.FileTask, io, rw.wo(), task);
    const stask = sys.Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const seg = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, io, std.testing.allocator, rw.ro(), got);
    defer seg.deinit(std.testing.allocator);

    // The result is a flat single-file FS: the bytes read back at the root
    // path, and the root's info entry carries the mode.
    const data = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, "");
    defer alloc.free(data);
    try std.testing.expectEqualStrings("git metadata\n", data);

    var it = try wantfs.Iter.init(io, alloc, rw.ro(), seg, .{});
    defer it.deinit();
    const first = (try it.next(io)).?;
    try std.testing.expectEqualStrings("", first.key.path);
    try std.testing.expectEqual(@as(u32, 0o100755), first.value.info.mode);
}

test "want.cpio serializes a tree into a newc archive" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const rw = system.store.rw();
    const wo = rw.wo();

    // A tree with an explicit directory, a symlink, a top-level file, and a
    // nested file whose parent directories are not recorded (so the op must
    // synthesize them for the kernel's unpacker).
    var w = try wantfs.Writer.init(alloc, wo);
    defer w.deinit();
    try w.push(io, .{ .key = .{ .path = "bin/", .end_at = 0 }, .value = .{ .info = .{ .mode = 0o040755 } } });
    try w.putFile(io, "bin/sh", 0o120777, "busybox");
    try w.putFile(io, "init", 0o100755, "#!/bin/sh\n");
    try w.putFile(io, "lib/modules/foo.ko", 0o100644, "ko");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    const task = want_exec.CpioTask{ .root = root };
    const op_list = try myccanon.SmallString.init(want_exec.OP_CPIO);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.CpioTask, io, wo, task);
    const spawned = try system.spawn(rw.ro(), sys.Task{ .op_name = op_list, .input = input });
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const seg = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, io, std.testing.allocator, rw.ro(), got);
    defer seg.deinit(std.testing.allocator);

    const bytes = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, "");
    defer alloc.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), bytes.len % cpio.block_size);

    var decoder = cpio.Decoder.init(bytes);
    const expected = [_]struct { name: []const u8, kind: cpio.Kind, data: []const u8 = "" }{
        .{ .name = "bin", .kind = .directory },
        .{ .name = "bin/sh", .kind = .symlink, .data = "busybox" },
        .{ .name = "init", .kind = .file, .data = "#!/bin/sh\n" },
        .{ .name = "lib", .kind = .directory },
        .{ .name = "lib/modules", .kind = .directory },
        .{ .name = "lib/modules/foo.ko", .kind = .file, .data = "ko" },
    };
    var i: usize = 0;
    while (try decoder.next()) |entry| : (i += 1) {
        try std.testing.expect(i < expected.len);
        try std.testing.expectEqualStrings(expected[i].name, entry.name);
        try std.testing.expectEqual(expected[i].kind, entry.kind);
        try std.testing.expectEqualStrings(expected[i].data, entry.data);
    }
    try std.testing.expectEqual(expected.len, i);
}

test "want.uncpio expands a newc archive, normalizing names" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const rw = system.store.rw();
    const wo = rw.wo();

    // A CPIO archive written with "./"-prefixed names, a directory, a symlink,
    // a nested file whose parent is absent, a char device, and a top-level
    // file. The "./" prefix and the archive order must both be normalized on
    // expansion.
    var abuf: std.Io.Writer.Allocating = .init(alloc);
    defer abuf.deinit();
    var enc = cpio.Encoder.init(&abuf.writer);
    try enc.addDirectory("./bin", 0o755);
    try enc.addSymlink("./bin/sh", "busybox");
    try enc.addCharDevice("./dev/console", 0o600, 5, 1);
    try enc.addFile("./etc/hostname", "host\n", 0o644);
    try enc.addFile("init", "#!/bin/sh\n", 0o755);
    try enc.finish();

    var w = try wantfs.Writer.init(alloc, wo);
    defer w.deinit();
    try w.putFile(io, "", 0o100644, abuf.written());
    const archive = try (try w.flush(io)).clone(std.testing.allocator);
    defer archive.deinit(std.testing.allocator);

    const task = want_exec.UncpioTask{ .root = archive };
    const op_list = try myccanon.SmallString.init(want_exec.OP_UNCPIO);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.UncpioTask, io, wo, task);
    const spawned = try system.spawn(rw.ro(), sys.Task{ .op_name = op_list, .input = input });
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const seg = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, io, std.testing.allocator, rw.ro(), got);
    defer seg.deinit(std.testing.allocator);

    // Names lose the "./" prefix, directories gain their trailing slash, and
    // the tree comes out in wantfs order with the type bits preserved.
    var it = try wantfs.Iter.init(io, alloc, rw.ro(), seg, .{});
    defer it.deinit();
    const expected = [_]struct { path: []const u8, mode: u32 }{
        .{ .path = "bin/", .mode = 0o040755 },
        .{ .path = "bin/sh", .mode = 0o120777 },
        .{ .path = "dev/console", .mode = 0o020600 },
        .{ .path = "etc/hostname", .mode = 0o100644 },
        .{ .path = "init", .mode = 0o100755 },
    };
    var i: usize = 0;
    while (try it.next(io)) |entry| {
        const info = switch (entry.value) {
            .info => |info| info,
            .extent => continue,
        };
        try std.testing.expect(i < expected.len);
        try std.testing.expectEqualStrings(expected[i].path, entry.key.path);
        try std.testing.expectEqual(expected[i].mode, info.mode);
        i += 1;
    }
    try std.testing.expectEqual(expected.len, i);

    // File and symlink contents survive the round trip.
    const sh = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, "bin/sh");
    defer alloc.free(sh);
    try std.testing.expectEqualStrings("busybox", sh);
    const hostname = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, "etc/hostname");
    defer alloc.free(hostname);
    try std.testing.expectEqualStrings("host\n", hostname);
}

test "want.merge overlays trees, later roots winning whole files" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const rw = system.store.rw();
    const wo = rw.wo();

    var bw = try wantfs.Writer.init(alloc, wo);
    defer bw.deinit();
    try bw.push(io, .{ .key = .{ .path = "bin/", .end_at = 0 }, .value = .{ .info = .{ .mode = 0o040755 } } });
    try bw.putFile(io, "bin/sh", 0o120777, "busybox");
    try bw.putFile(io, "init", 0o100755, "old\n");
    try bw.putFile(io, "keep", 0o100644, "keep\n");
    const base = try (try bw.flush(io)).clone(std.testing.allocator);
    defer base.deinit(std.testing.allocator);

    var ow = try wantfs.Writer.init(alloc, wo);
    defer ow.deinit();
    try ow.putFile(io, "added", 0o100644, "added\n");
    try ow.putFile(io, "init", 0o100755, "new\n");
    const over = try (try ow.flush(io)).clone(std.testing.allocator);
    defer over.deinit(std.testing.allocator);

    const task = want_exec.MergeTask{ .roots = &.{ base, over } };
    const op_list = try myccanon.SmallString.init(want_exec.OP_MERGE);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.MergeTask, io, wo, task);
    const spawned = try system.spawn(rw.ro(), sys.Task{ .op_name = op_list, .input = input });
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const seg = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, io, std.testing.allocator, rw.ro(), got);
    defer seg.deinit(std.testing.allocator);

    // The later root replaces init whole: the new bytes win and the old file's
    // extent is not spliced in.
    const init = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, "init");
    defer alloc.free(init);
    try std.testing.expectEqualStrings("new\n", init);

    // Paths present in only one root survive.
    const keep = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, "keep");
    defer alloc.free(keep);
    try std.testing.expectEqualStrings("keep\n", keep);
    const added = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, "added");
    defer alloc.free(added);
    try std.testing.expectEqualStrings("added\n", added);
    const sh = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, "bin/sh");
    defer alloc.free(sh);
    try std.testing.expectEqualStrings("busybox", sh);
}

test "want.as_fs turns an AnyValue into a filesystem manifest" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const rw = system.store.rw();
    const wo = rw.wo();

    // An AnyValue wrapping a string, the shape a volume's root cell carries.
    const text = "as_fs payload\n";
    const str = try myc.String.init(io, wo, text);
    const av = try myc.AnyValue.init(myc.String, io, wo, str);

    const task = want_exec.AsFSTask{ .value = av };
    const op_list = try myccanon.SmallString.init(want_exec.OP_AS_FS);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.AsFSTask, io, wo, task);
    const spawned = try system.spawn(rw.ro(), sys.Task{ .op_name = op_list, .input = input });
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const seg = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, io, std.testing.allocator, rw.ro(), got);
    defer seg.deinit(std.testing.allocator);

    // "0" is the AnyValue's canonical byte image.
    var x = av;
    const cell_bytes = myc.asBytes(myc.AnyValue, &x);
    const cell = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, "0");
    defer alloc.free(cell);
    try std.testing.expectEqualSlices(u8, cell_bytes, cell);

    // The string's data blob is listed as a b/<hex> file and reads back.
    var found = false;
    var it = try wantfs.Iter.init(io, alloc, rw.ro(), seg, .{});
    defer it.deinit();
    while (try it.next(io)) |ent| {
        if (ent.key.end_at != 0) continue;
        if (!std.mem.startsWith(u8, ent.key.path, "b/")) continue;
        const data = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, ent.key.path);
        defer alloc.free(data);
        if (std.mem.eql(u8, data, text)) found = true;
    }
    try std.testing.expect(found);
}

// runFilterPaths spawns a want.filterPaths job through the System's combined
// executor and returns the resulting Segment.
fn runFilterPaths(system: *sys.System, ro: stores.RO, wo: stores.WO, seg: wantfs.Segment, paths: want.PathSet) !wantfs.Segment {
    const task = want_exec.FilterPathsTask{ .root = seg, .paths = paths };
    const op_list = try myccanon.SmallString.init(want_exec.OP_FILTER_PATHS);
    const input = try exec_root.task_marshaller.makeAnyValue(want_exec.FilterPathsTask, std.testing.io, wo, task);

    const stask = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const spawned = try system.spawn(ro, stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    return try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, ro, got);
}

test "want.filterPaths keeps only the path a unit spec names" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const root = try buildTree(wo);
    defer root.deinit(std.testing.allocator);
    const filtered = try runFilterPaths(&system, rw.ro(), wo, root, .{ .unit = "etc/passwd" });
    defer filtered.deinit(std.testing.allocator);

    var files = try collectTree(std.testing.allocator, std.testing.io, rw.ro(), filtered);
    defer freeTree(&files);
    try std.testing.expectEqual(@as(usize, 1), files.items.len);
    // The kept entry keeps its original path: filtering does not re-root.
    try std.testing.expectEqualStrings("etc/passwd", files.items[0].path);
    try std.testing.expectEqualStrings("root:x:0:0:\n", files.items[0].data.items);
}

test "want.filterPaths keeps every file under a prefix" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const root = try buildTree(wo);
    defer root.deinit(std.testing.allocator);
    const filtered = try runFilterPaths(&system, rw.ro(), wo, root, .{ .prefix = "usr/bin/" });
    defer filtered.deinit(std.testing.allocator);

    var files = try collectTree(std.testing.allocator, std.testing.io, rw.ro(), filtered);
    defer freeTree(&files);
    try std.testing.expectEqual(@as(usize, 2), files.items.len);
    try std.testing.expectEqualStrings("usr/bin/bash", files.items[0].path);
    try std.testing.expectEqualStrings("bash-content", files.items[0].data.items);
    try std.testing.expectEqualStrings("usr/bin/foo", files.items[1].path);
    try std.testing.expectEqualStrings("foo-content", files.items[1].data.items);
}

test "want.filterPaths keeps every file ending in a suffix" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const root = try buildTree(wo);
    defer root.deinit(std.testing.allocator);
    const filtered = try runFilterPaths(&system, rw.ro(), wo, root, .{ .suffix = "/bash" });
    defer filtered.deinit(std.testing.allocator);

    var files = try collectTree(std.testing.allocator, std.testing.io, rw.ro(), filtered);
    defer freeTree(&files);
    try std.testing.expectEqual(@as(usize, 1), files.items.len);
    try std.testing.expectEqualStrings("usr/bin/bash", files.items[0].path);
}

test "want.filterPaths drops directory entries a prefix does not name" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // The tree has a root file, two directories, and a nested file. Prefix
    // "sub/b" names the nested file but not its "sub/" directory entry (nor
    // the sibling directory), so only the file survives.
    const root = try buildLsTree(wo);
    defer root.deinit(std.testing.allocator);
    const filtered = try runFilterPaths(&system, rw.ro(), wo, root, .{ .prefix = "sub/b" });
    defer filtered.deinit(std.testing.allocator);

    var files = try collectTree(std.testing.allocator, std.testing.io, rw.ro(), filtered);
    defer freeTree(&files);
    try std.testing.expectEqual(@as(usize, 1), files.items.len);
    try std.testing.expectEqualStrings("sub/b.txt", files.items[0].path);
    try std.testing.expectEqualStrings("world", files.items[0].data.items);

    // Prefix "sub/" does name the directory's stored entry ("sub/"; see
    // wantfs.comparePaths), which survives with its child.
    const with_dir = try runFilterPaths(&system, rw.ro(), wo, root, .{ .prefix = "sub/" });
    defer with_dir.deinit(std.testing.allocator);
    var dir_files = try collectTree(std.testing.allocator, std.testing.io, rw.ro(), with_dir);
    defer freeTree(&dir_files);
    try std.testing.expectEqual(@as(usize, 2), dir_files.items.len);
    try std.testing.expectEqualStrings("sub/", dir_files.items[0].path);
    try std.testing.expectEqualStrings("sub/b.txt", dir_files.items[1].path);
}

test "want.filterPaths yields an empty tree when nothing matches" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const root = try buildTree(wo);
    defer root.deinit(std.testing.allocator);
    const filtered = try runFilterPaths(&system, rw.ro(), wo, root, .{ .suffix = ".nope" });
    defer filtered.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 0), filtered.index.cumm_count);
}

test "want.plan rejects unsorted submodule paths" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // The System and its plan jobs live in an arena: the planner's
    // allocations are not released by the machinery yet.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), arena.allocator()));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    var w = try wantfs.Writer.init(std.testing.allocator, wo);
    defer w.deinit();
    try w.putFile(std.testing.io, "WANT", 0o100644, "{.deps = []}\n");
    const cfgfs = try (try w.flush(std.testing.io)).clone(std.testing.allocator);
    defer cfgfs.deinit(std.testing.allocator);

    // Targets index the submodule list, so the Planner refuses to plan
    // against an out-of-order one.
    const task = want_exec.PlanTask{
        .cfgfs = cfgfs,
        .submods = try zmyc.marshal([]const []const u8, std.testing.io, wo, &.{ "b", "a" }),
        .stdlib = try want.STDLIB_WANTFS(arena.allocator(), std.testing.io, wo),
        .metadata = try myccanon.makeNS(std.testing.io, wo, &.{}),
    };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(want_exec.OP_PLAN),
        .input = try exec_root.task_marshaller.makeAnyValue(want_exec.PlanTask, std.testing.io, wo, task),
    };
    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const val = switch (res) {
        .ok => return error.Unexpected,
        .err => |v| v,
    };
    const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
    const fail = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, std.testing.io, arena.allocator(), rw.ro(), val);
    try std.testing.expectEqualStrings("SubmodsNotSorted", fail.code);
}
