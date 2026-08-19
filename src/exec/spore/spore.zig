const std = @import("std");
const sys = @import("../../sys/root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const spore = @import("spore");

/// Task is the input for the OP_COMPILE op: the sources to build from and the
/// path within them to compile and print. Each Source namespaces its files
/// under a `prefix`; the standard library is added implicitly by the Builder,
/// so it need not be listed here.
pub const Task = struct {
    srcs: []const Source,
    path: []const u8,
};

/// Source is a filesystem root plus the prefix its files live under.
pub const Source = struct {
    prefix: []const u8,
    root: wantfs.Root,
};

pub const OP_COMPILE = "spore.compile";

pub const Executor = struct {
    pub const op_names = [_][]const u8{
        OP_COMPILE,
    };

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myc.String)) !void {
        for (op_names) |name| {
            try out.append(try zigcelium.marshal([]const u8, io, s, name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !sys.Result {
        _ = self;
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{.{ "eval", OP_COMPILE, Task }},
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .eval => |t| run(jc, alloc, t),
        };
    }
};

/// spawn marshals a spore.compile task into `wo` and schedules it as a root job.
pub fn spawn(
    io: std.Io,
    bsys: *sys.System,
    ro: stores.RO,
    wo: stores.WO, x: Task) !struct { sys.FQJobID, *sys.Job } {
    const task = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, wo, OP_COMPILE),
        .input = try zigcelium.makeAnyValue(Task, io, wo, x),
    };
    return try bsys.spawn(ro, task);
}

fn run(jc: *sys.JobCtx, alloc: std.mem.Allocator, t: Task) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();
    const wo = jc.store.wo();

    // Each Task source becomes a WantFSSource carrying the prefix it was told
    // to live under. The standard library is appended as the final source, so
    // the caller only names the sources it actually owns.
    const srcs: []spore.Source = try alloc.alloc(spore.Source, t.srcs.len + 1);
    var entrypoint: ?spore.Source = null;
    for (t.srcs, 0..) |s, i| {
        const wf = try alloc.create(spore.WantFSSource);
        wf.* = spore.WantFSSource.init(ro, s.root);
        var src = wf.source();
        src.prefix = s.prefix;
        if (std.mem.startsWith(u8, t.path, src.prefix)) {
            entrypoint = src;
        }
        srcs[i] = src;
    }
    srcs[t.srcs.len] = spore.StdLib.source();

    var builder = spore.Builder.init(alloc, srcs);
    defer builder.deinit();

    _ = try builder.build(io, ro, wo, t.path);

    const files = try entrypoint.?.import(io, alloc, t.path);

    var parser = spore.Parser.init(alloc);
    defer parser.deinit();

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const w = &stdout_file_writer.interface;

    for (files) |file| {
        const ast = try parser.parseStr(file.contents);
        try spore.printAst(w, ast);
        try w.writeAll("\n");
    }
    try stdout_file_writer.flush();

    return .{ .ok = try zigcelium.makeAnyValue(void, io, wo, {}) };
}

test "spore.compile Task marshals and unmarshals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.Writer.init(alloc, std.testing.io, store.wo());
    defer w.deinit();
    try w.putFile("a.sp", 0o100644, "(def x 1)\n");
    const root = try w.flush();

    const task = Task{ .srcs = &.{ .{ .prefix = "", .root = root } }, .path = "a.sp" };
    const av = try zigcelium.makeAnyValue(Task, std.testing.io, store.wo(), task);
    const got = try zigcelium.unwrapAnyValue(Task, std.testing.io, alloc, store.ro(), av);

    try std.testing.expectEqualStrings("a.sp", got.path);
    try std.testing.expectEqual(@as(usize, 1), got.srcs.len);
}

test "spore.compile Task syncs across stores" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var src = stores.Mem.init(alloc);
    defer src.deinit();
    var dst = stores.Mem.init(alloc);
    defer dst.deinit();

    var w = wantfs.Writer.init(alloc, std.testing.io, src.wo());
    defer w.deinit();
    try w.putFile("a.sp", 0o100644, "(def x 1)\n");
    const root = try w.flush();

    const task = Task{ .srcs = &.{ .{ .prefix = "", .root = root } }, .path = "a.sp" };
    const av = try zigcelium.makeAnyValue(Task, std.testing.io, src.wo(), task);
    const stask = sys.Task{ .op_name = try zigcelium.marshal([]const u8, std.testing.io, src.wo(), "spore.eval"), .input = av };

    try zigcelium.sync(sys.Task, std.testing.io, src.ro(), dst.wo(), stask);

    var cids = [_]stores.CID{ root.idx.entries.ref.cid };
    try std.testing.expect(try dst.ro().exists(std.testing.io, &cids));
}

test "spore.eval Task syncs a directory tree across stores" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var src = stores.Mem.init(alloc);
    defer src.deinit();
    var dst = stores.Mem.init(alloc);
    defer dst.deinit();

    var w = wantfs.Writer.init(alloc, std.testing.io, src.wo());
    defer w.deinit();
    try w.startFile("mod", 0o040000);
    try w.putFile("mod/a.sp", 0o100644, "(def a 1)\n");
    try w.putFile("mod/b.sp", 0o100644, "(def b 2)\n");
    const root = try w.flush();

    const task = Task{ .srcs = &.{ .{ .prefix = "", .root = root } }, .path = "mod" };
    const av = try zigcelium.makeAnyValue(Task, std.testing.io, src.wo(), task);
    const stask = sys.Task{ .op_name = try zigcelium.marshal([]const u8, std.testing.io, src.wo(), "spore.eval"), .input = av };

    try zigcelium.sync(sys.Task, std.testing.io, src.ro(), dst.wo(), stask);

    const mentries = try zigcelium.unmarshal([]wantfs.MEntry, alloc, std.testing.io, src.ro(), root.idx.entries);
    defer alloc.free(mentries);
    for (mentries) |me| {
        switch (me.value) {
            .extent => |ext| {
                var cids = [_]stores.CID{ext.ref.cid};
                try std.testing.expect(try dst.ro().exists(std.testing.io, &cids));
            },
            .info => {},
        }
        if (me.key.append.ref.cid != 0) {
            var cids = [_]stores.CID{me.key.append.ref.cid};
            try std.testing.expect(try dst.ro().exists(std.testing.io, &cids));
        }
    }
}
