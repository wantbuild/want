const std = @import("std");

const want = @import("want");

pub fn main(init: std.process.Init) !void {
    const arena: std.mem.Allocator = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    const dir_path = if (args.len > 1) args[1] else ".";
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);

    var system: want.System = .{};
    try system.build(dir, io, arena);
}
