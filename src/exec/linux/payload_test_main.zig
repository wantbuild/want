const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) return error.InvalidArguments;

    var file = try std.Io.Dir.createFileAbsolute(io, args[1], .{ .read = true, .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, "spawn-ok\n");
}
