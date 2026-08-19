const std = @import("std");
const sys = @import("../sys/root.zig");
const spore_exec = @import("../exec/spore/spore.zig");

/// main dispatches the `want sp` command. `args` are the arguments following
/// `sp` on the command line; the first is the subcommand name.
pub fn main(io: std.Io, bsys: *sys.System, args: []const [:0]const u8) !void {
    if (args.len < 1) return error.MissingArgument;
    const subcommand = args[0];
    if (std.mem.eql(u8, subcommand, "build")) {
        return build(io, bsys, args[1..]);
    }
    return error.UnknownCommand;
}

fn build(io: std.Io, bsys: *sys.System, args: []const [:0]const u8) !void {
    if (args.len < 1) return error.MissingArgument;
    const path: []const u8 = args[0];
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    const wt = try bsys.addDir(dir);
    var snap = try wt.view(io, null);
    defer snap.deinit();

    // The worktree root lives under the "_/" namespace so user files can't
    // collide with the standard library's top-level packages. The source's
    // prefix strips "_/" before the unprefixed root is queried.
    var target_buf: [1024]u8 = undefined;
    const target = try std.fmt.bufPrint(&target_buf, "_/{s}", .{path});

    const task = spore_exec.Task{
        .srcs = &.{ .{ .prefix = "_/", .root = snap.root() } },
        .path = target,
    };
    const spawned = try spore_exec.spawn(io, bsys, snap.ro, snap.wo(), task);
    const job = spawned[1];
    _ = try job.await();
}
