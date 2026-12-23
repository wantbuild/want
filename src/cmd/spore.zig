const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");
const worktree = @import("worktree");
const spore = @import("spore");
const spore_exec = exec.spore;
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const stores = @import("stores");
const wantfs = @import("wantfs");
const fmt_cmd = @import("fmt.zig");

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

/// View mounts the current working directory and imports it into a source
/// segment, along with the target path for `path`. The mounted `dir` is
/// borrowed and kept open for the view's lifetime.
const View = struct {
    dir: std.Io.Dir,
    wt: *worktree.WorkTree,
    segment: wantfs.Segment,
    target: []u8,

    fn deinit(self: *View, io: std.Io, allocator: std.mem.Allocator) void {
        allocator.free(self.target);
        self.wt.deinit(io);
        allocator.destroy(self.wt);
        self.dir.close(io);
    }
};

fn view(io: std.Io, bsys: *sys.System, path: []const u8) !View {
    const dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    errdefer dir.close(io);
    const wt = try bsys.alloc.create(worktree.WorkTree);
    errdefer bsys.alloc.destroy(wt);
    wt.init(dir);
    errdefer wt.deinit(io);
    const segment = try wt.loadfs(bsys);

    // The worktree is the unnamed source, so the target path is package-relative
    // as given.
    const target = try bsys.alloc.dupe(u8, path);
    errdefer bsys.alloc.free(target);

    return .{ .dir = dir, .wt = wt, .segment = segment, .target = target };
}

fn build(io: std.Io, bsys: *sys.System, args: []const [:0]const u8) !void {
    if (args.len < 1) return error.MissingArgument;
    const path: []const u8 = args[0];
    var v = try view(io, bsys, path);
    defer v.deinit(io, bsys.alloc);

    const allocator = bsys.alloc;
    const ro = bsys.import().ro();

    // Reconstruct the compile sources (the unnamed worktree; the Session
    // appends the standard library) and print the entrypoint's AST. Printing
    // is a CLI concern: the compile op is pure and never writes to shared
    // stdout.
    const srcs: []spore.Source = try allocator.alloc(spore.Source, 1);
    defer allocator.free(srcs);
    var wf = try allocator.create(spore.WantFSSource);
    defer allocator.destroy(wf);
    wf.* = spore.WantFSSource.init(ro, v.segment);
    srcs[0] = wf.source();

    var session = try spore.Session.init(allocator, srcs, .{ .store = bsys.import().rw() });
    defer session.deinit();
    var build_diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer build_diags.deinit();
    _ = session.build(io, v.target, &build_diags) catch |err| switch (err) {
        error.CompileFailed => {
            var buf: std.Io.Writer.Allocating = .init(allocator);
            defer buf.deinit();
            build_diags.renderTo(&buf.writer, .{ .fallback_file = v.target }) catch {
                std.log.err("{s}: failed to compile", .{v.target});
                std.process.exit(1);
            };
            std.log.err("{s}: failed to compile:\n{s}", .{ v.target, buf.written() });
            std.process.exit(1);
        },
        else => return err,
    };

    const files = try srcs[0].import(io, allocator, v.target);
    defer {
        for (files) |file| {
            allocator.free(file.name);
            allocator.free(file.contents);
        }
        allocator.free(files);
    }

    var nodes: std.ArrayList(spore.ast.Node) = .empty;
    defer nodes.deinit(allocator);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;
    for (files) |file| {
        nodes.clearRetainingCapacity();
        var diags: std.ArrayList(spore.Diagnostic) = .empty;
        defer diags.deinit(allocator);
        try spore.parse(allocator, file.contents, &nodes, &diags);
        try spore.printAST(w, allocator, file.contents, nodes.items, nodes.items[nodes.items.len - 1]);
    }
    try stdout_writer.flush();
}

/// test builds the package at `path` including its `_test.sp` sources and runs
/// every test, printing a line per test along with the count of pass/fail. The
/// path `./...` (mirroring `go test ./...`) instead runs every package in the
/// tree via the spore.run_all_tests op.
fn testCmd(io: std.Io, bsys: *sys.System, args: []const [:0]const u8) !void {
    if (args.len < 1) return error.MissingArgument;
    const path: []const u8 = args[0];
    var v = try view(io, bsys, path);
    defer v.deinit(io, bsys.alloc);

    const spawned = if (std.mem.eql(u8, path, "./..."))
        try spore_exec.spawnRunAllTests(io, bsys, bsys.import().ro(), bsys.import().wo(), .{
            .srcs = &.{.{ .prefix = "", .root = v.segment }},
            .path = v.target,
        })
    else
        try spore_exec.spawnRunTests(io, bsys, bsys.import().ro(), bsys.import().wo(), .{
            .srcs = &.{.{ .prefix = "", .root = v.segment }},
            .path = v.target,
        });
    const job = spawned[1];
    const result = try job.await();

    const store = bsys.store.rw().ro();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;
    switch (result) {
        .ok => |ok| switch (std.mem.eql(u8, path, "./...")) {
            true => try printTestAll(w, io, bsys, store, ok.value),
            false => try printTestResults(w, io, bsys, store, ok.value),
        },
        .err => |value| {
            try w.writeAll("error: ");
            if (!try spore.renderTaskFailure(io, bsys.alloc, store, value, w, .{})) {
                try w.writeAll("job failed");
            }
        },
    }
    try w.writeAll("\n");
    try stdout_writer.flush();
}

/// printTestResults unmarshals a run-tests result list and prints each test's
/// name and outcome, followed by a pass/fail summary.
fn printTestResults(w: *std.Io.Writer, io: std.Io, bsys: *sys.System, ro: stores.RO, value: myc.AnyValue) !void {
    const alloc = bsys.alloc;
    const entries = try spore.Session.unmarshalResult(alloc, io, ro, value);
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
            // The failure payload: a spore compile error renders as a
            // diagnostic; a #check names its source location, a #panic its
            // value.
            try w.print("{s}: FAILED: ", .{name});
            if (!try spore.renderTaskFailure(io, alloc, ro, entry.outcome.field(1), w, .{})) {
                try myc.print.AnyValue(w, io, alloc, ro, entry.outcome.field(1));
            }
            try w.writeAll("\n");
        }
    }
    try w.print("passed {d}, failed {d}\n", .{ passed, failed });
}

/// printTestAll unmarshals a run_all_tests result (per-package groups) and
/// prints each package's tests, followed by a total pass/fail summary.
fn printTestAll(w: *std.Io.Writer, io: std.Io, bsys: *sys.System, ro: stores.RO, value: myc.AnyValue) !void {
    const alloc = bsys.alloc;
    const groups = try zmyc.unwrapAnyValue([]spore.Session.PackageResults, io, alloc, ro, value);
    defer alloc.free(groups);

    var total_passed: usize = 0;
    var total_failed: usize = 0;
    for (groups) |g| {
        const package = try zmyc.unmarshal([]u8, alloc, io, ro, g.package);
        defer alloc.free(package);
        try w.print("{s}:\n", .{package});

        const results = try zmyc.unmarshal([]spore.Session.TestEntry, alloc, io, ro, g.results);
        defer alloc.free(results);
        for (results) |entry| {
            const name = try zmyc.unmarshal([]u8, alloc, io, ro, entry.name);
            defer alloc.free(name);
            if (entry.outcome.tag == 0) {
                total_passed += 1;
                try w.print("    {s}: ok\n", .{name});
            } else {
                total_failed += 1;
                try w.print("    {s}: FAILED: ", .{name});
                if (!try spore.renderTaskFailure(io, alloc, ro, entry.outcome.field(1), w, .{})) {
                    try myc.print.AnyValue(w, io, alloc, ro, entry.outcome.field(1));
                }
                try w.writeAll("\n");
            }
        }
    }
    try w.print("passed {d}, failed {d}\n", .{ total_passed, total_failed });
}

fn run(io: std.Io, bsys: *sys.System, args: []const [:0]const u8) !void {
    if (args.len < 1) return error.MissingArgument;
    const path: []const u8 = args[0];
    var v = try view(io, bsys, path);
    defer v.deinit(io, bsys.alloc);

    const ns = try spore_exec.emptyNS(io, bsys.import().wo());
    const task = spore_exec.RunTask{
        .srcs = &.{.{ .prefix = "", .root = v.segment }},
        .path = v.target,
        .ns = ns,
    };
    const spawned = try spore_exec.spawnRun(io, bsys, bsys.import().ro(), bsys.import().wo(), task);
    const job = spawned[1];
    const result = try job.await();

    // Printing the returned value is a CLI concern; the ops never write to the
    // shared stdout. The value's blobs live in the system store.
    const store = bsys.store.rw().ro();

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;
    switch (result) {
        .ok => |ok| try myc.print.AnyValue(w, io, bsys.alloc, store, ok.value),
        .err => |value| {
            try w.writeAll("error: ");
            if (!try spore.renderTaskFailure(io, bsys.alloc, store, value, w, .{})) {
                try w.writeAll("job failed");
            }
        },
    }
    try w.writeAll("\n");
    try stdout_writer.flush();
}
