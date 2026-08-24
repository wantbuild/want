const std = @import("std");
const sys = @import("sys");
const spore = @import("spore");
const spore_exec = sys.exec.spore;
const myc = @import("mycelium");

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
    return error.UnknownCommand;
}

/// View mounts the current working directory and returns the worktree snapshot
/// along with the `_/`-prefixed target path for `path`.
const View = struct {
    snap: sys.Handle,
    target: []u8,

    fn deinit(self: *View, allocator: std.mem.Allocator) void {
        allocator.free(self.target);
        self.snap.deinit();
    }
};

fn view(io: std.Io, bsys: *sys.System, path: []const u8) !View {
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    const wt = try bsys.addDir(dir);
    var snap = try wt.view(io, null);
    errdefer snap.deinit();

    // The worktree root lives under the "_/" namespace so user files can't
    // collide with the standard library's top-level packages. The source's
    // prefix strips "_/" before the unprefixed root is queried.
    const target = try std.fmt.allocPrint(bsys.alloc, "_/{s}", .{path});
    errdefer bsys.alloc.free(target);

    return .{ .snap = snap, .target = target };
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
    wf.* = spore.WantFSSource.init(ro, v.snap.root());
    var entrypoint = wf.source();
    entrypoint.prefix = "_/";
    srcs[0] = entrypoint;
    srcs[1] = spore.StdLib.source();

    var builder = spore.Builder.init(allocator, srcs);
    defer builder.deinit();
    var build_diags = spore.Diagnostics.init(allocator);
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

    var parser = spore.Parser.init(allocator);
    defer parser.deinit();

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;
    for (files) |file| {
        var diags = spore.Diagnostics.init(allocator);
        defer diags.deinit();
        var ast = try parser.parseStr(file.contents, &diags);
        defer ast.deinit(allocator);
        try spore.printAst(w, ast);
        try w.writeAll("\n");
    }
    try stdout_writer.flush();
}

fn run(io: std.Io, bsys: *sys.System, args: []const [:0]const u8) !void {
    if (args.len < 1) return error.MissingArgument;
    const path: []const u8 = args[0];
    var v = try view(io, bsys, path);
    defer v.deinit(bsys.alloc);

    const task = spore_exec.Task{
        .srcs = &.{.{ .prefix = "_/", .root = v.snap.root() }},
        .path = v.target,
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
