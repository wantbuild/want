const std = @import("std");
const sys = @import("sys");
const pipeline = @import("pipeline");
const spore = @import("spore");
const spore_exec = sys.exec.spore;
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const stores = @import("stores");
const fmt_cmd = @import("fmt.zig");

const spore_test = spore.test_runner;

/// main dispatches the `want sp` command. `args` are the arguments following
/// `sp` on the command line; the first is the subcommand name.
pub fn main(io: std.Io, bsys: *sys.System, args: []const [:0]const u8) !void {
    if (args.len < 1) return error.MissingArgument;
    const subcommand = args[0];
    if (std.mem.eql(u8, subcommand, "build")) {
        return build(io, bsys, args[1..]);
    }
    if (std.mem.eql(u8, subcommand, "run")) {
        return run(io, bsys, args[1..]);
    }
    if (std.mem.eql(u8, subcommand, "test")) {
        return testCmd(io, bsys, args[1..]);
    }
    if (std.mem.eql(u8, subcommand, "fmt")) {
        return fmtCmd(io, bsys, args[1..]);
    }
    return error.UnknownCommand;
}

/// fmtCmd formats every `.sp` file under the given directory. Without `-w` it
/// reports differences and exits non-zero; with `-w` it rewrites them. Parse
/// errors are always non-zero.
fn fmtCmd(io: std.Io, bsys: *sys.System, args: []const [:0]const u8) !void {
    const out = try fmt_cmd.run(io, bsys.alloc, args, .spore_only, null);
    if (out.parse_errors or (out.changed and !out.write)) std.process.exit(1);
}

/// View mounts the current working directory and returns the worktree snapshot
/// along with the `_/`-prefixed target path for `path`.
const View = struct {
    wt: *pipeline.WorkTree,
    snap: pipeline.Handle,
    target: []u8,

    fn deinit(self: *View, allocator: std.mem.Allocator) void {
        allocator.free(self.target);
        self.snap.deinit();
        self.wt.destroy(allocator);
    }
};

fn view(io: std.Io, bsys: *sys.System, path: []const u8) !View {
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    const wt = try pipeline.WorkTree.createOn(bsys, dir);
    errdefer wt.destroy(bsys.alloc);
    var snap = try wt.view(io, null);
    errdefer snap.deinit();

    // The worktree root lives under the "_/" namespace so user files can't
    // collide with the standard library's top-level packages. The source's
    // prefix strips "_/" before the unprefixed root is queried.
    const target = try std.fmt.allocPrint(bsys.alloc, "_/{s}", .{path});
    errdefer bsys.alloc.free(target);

    return .{ .wt = wt, .snap = snap, .target = target };
}

fn build(io: std.Io, bsys: *sys.System, args: []const [:0]const u8) !void {
    if (args.len < 1) return error.MissingArgument;
    const path: []const u8 = args[0];
    var v = try view(io, bsys, path);
    defer v.deinit(bsys.alloc);

    const allocator = bsys.alloc;
    const ro = v.snap.ro;
    const wo = v.snap.wo();

    // Reconstruct the compile sources (the worktree under "_/" plus the
    // standard library) and print the entrypoint's AST. Printing is a CLI
    // concern: the compile op is pure and never writes to shared stdout.
    const srcs: []spore.Source = try allocator.alloc(spore.Source, 2);
    defer allocator.free(srcs);
    var wf = try allocator.create(spore.WantFSSource);
    defer allocator.destroy(wf);
    wf.* = spore.WantFSSource.init(ro, v.snap.segment());
    var entrypoint = wf.source();
    entrypoint.prefix = "_/";
    srcs[0] = entrypoint;
    srcs[1] = spore.StdLib.source();

    var builder = spore.Builder.init(allocator, srcs);
    defer builder.deinit();
    var build_diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer build_diags.deinit();
    _ = try builder.build(io, ro, wo, v.target, &build_diags);

    const files = try entrypoint.import(io, allocator, v.target);
    defer {
        for (files) |file| {
            allocator.free(file.name);
            allocator.free(file.contents);
        }
        allocator.free(files);
    }

    var parser = spore.Parser.init(std.heap.ArenaAllocator.init(allocator));
    defer parser.deinit();

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;
    for (files) |file| {
        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
        defer diags.deinit();
        const ast = try parser.parseStr(file.contents, &diags);
        try spore.printASTSrc(w, ast, file.contents);
    }
    try stdout_writer.flush();
}

/// test builds the module at `path` including its `_test.sp` sources and runs
/// every test, printing a line per test along with the count of pass/fail. The
/// path `./...` (mirroring `go test ./...`) instead runs every module in the
/// tree via the spore.run_all_tests op.
fn testCmd(io: std.Io, bsys: *sys.System, args: []const [:0]const u8) !void {
    if (args.len < 1) return error.MissingArgument;
    const path: []const u8 = args[0];
    var v = try view(io, bsys, path);
    defer v.deinit(bsys.alloc);

    const spawned = if (std.mem.eql(u8, path, "./..."))
        try spore_exec.spawnRunAllTests(io, bsys, v.snap.ro, v.snap.wo(), .{
            .srcs = &.{.{ .prefix = "_/", .root = v.snap.segment() }},
            .path = v.target,
        })
    else
        try spore_exec.spawnRunTests(io, bsys, v.snap.ro, v.snap.wo(), .{
            .srcs = &.{.{ .prefix = "_/", .root = v.snap.segment() }},
            .path = v.target,
        });
    const job = spawned[1];
    const result = try job.await();

    const store = bsys.fsstore.rw().ro();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;
    switch (result) {
        .ok => |value| switch (std.mem.eql(u8, path, "./...")) {
            true => try printTestAll(w, io, bsys, store, value),
            false => try printTestResults(w, io, bsys, store, value),
        },
        .err => |value| {
            try w.writeAll("error: ");
            try myc.print.AnyValue(w, io, bsys.alloc, store, value);
        },
    }
    try w.writeAll("\n");
    try stdout_writer.flush();
}

/// printTestResults unmarshals a run-tests result list and prints each test's
/// name and outcome, followed by a pass/fail summary.
fn printTestResults(w: *std.Io.Writer, io: std.Io, bsys: *sys.System, ro: stores.RO, value: myc.AnyValue) !void {
    const alloc = bsys.alloc;
    const entries = try spore_test.unmarshalResult(alloc, io, ro, value);
    defer alloc.free(entries);

    var passed: usize = 0;
    var failed: usize = 0;
    for (entries) |entry| {
        const name = try zmyc.unmarshal([]u8, alloc, io, ro, entry.name);
        defer alloc.free(name);
        if (entry.outcome.tag == 0) {
            passed += 1;
            try w.print("{s}: ok\n", .{name});
        } else {
            failed += 1;
            try w.print("{s}: FAILED\n", .{name});
        }
    }
    try w.print("passed {d}, failed {d}\n", .{ passed, failed });
}

/// printTestAll unmarshals a run_all_tests result (per-module groups) and
/// prints each module's tests, followed by a total pass/fail summary.
fn printTestAll(w: *std.Io.Writer, io: std.Io, bsys: *sys.System, ro: stores.RO, value: myc.AnyValue) !void {
    const alloc = bsys.alloc;
    const groups = try zmyc.unwrapAnyValue([]spore_test.ModuleResults, io, alloc, ro, value);
    defer alloc.free(groups);

    var total_passed: usize = 0;
    var total_failed: usize = 0;
    for (groups) |g| {
        const module = try zmyc.unmarshal([]u8, alloc, io, ro, g.module);
        defer alloc.free(module);
        try w.print("{s}:\n", .{module});

        const results = try zmyc.unmarshal([]spore_test.TestEntry, alloc, io, ro, g.results);
        defer alloc.free(results);
        for (results) |entry| {
            const name = try zmyc.unmarshal([]u8, alloc, io, ro, entry.name);
            defer alloc.free(name);
            if (entry.outcome.tag == 0) {
                total_passed += 1;
                try w.print("    {s}: ok\n", .{name});
            } else {
                total_failed += 1;
                try w.print("    {s}: FAILED\n", .{name});
            }
        }
    }
    try w.print("passed {d}, failed {d}\n", .{ total_passed, total_failed });
}

fn run(io: std.Io, bsys: *sys.System, args: []const [:0]const u8) !void {
    if (args.len < 1) return error.MissingArgument;
    const path: []const u8 = args[0];
    var v = try view(io, bsys, path);
    defer v.deinit(bsys.alloc);

    const ns = try spore_exec.emptyNS(io, v.snap.wo());
    const task = spore_exec.RunTask{
        .srcs = &.{.{ .prefix = "_/", .root = v.snap.segment() }},
        .path = v.target,
        .ns = ns,
    };
    const spawned = try spore_exec.spawnRun(io, bsys, v.snap.ro, v.snap.wo(), task);
    const job = spawned[1];
    const result = try job.await();

    // Printing the returned value is a CLI concern; the ops never write to the
    // shared stdout. The value's blobs live in the system store.
    const store = bsys.fsstore.rw().ro();

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;
    switch (result) {
        .ok => |value| try myc.print.AnyValue(w, io, bsys.alloc, store, value),
        .err => |value| {
            try w.writeAll("error: ");
            try myc.print.AnyValue(w, io, bsys.alloc, store, value);
        },
    }
    try w.writeAll("\n");
    try stdout_writer.flush();
}
