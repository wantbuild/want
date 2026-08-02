const std = @import("std");
const want = @import("want/root.zig");

pub fn main(init: std.process.Init) !void {
    const arena: std.mem.Allocator = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) return error.MissingCommand;
    const command = args[1];

    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);

    var system = want.System.init(arena, io);

    if (std.mem.eql(u8, command, "build")) {
        try build(&system, io, dir);
        return;
    }

    if (std.mem.eql(u8, command, "ui")) {
        var ui = try @import("ui/ui.zig").UI.init(&system, arena, io, dir);
        ui.run();
        return;
    }

    return error.UnknownCommand;
}

pub fn build(sys: *want.System, io: std.Io, dir: std.Io.Dir) !void {
    const fs = try sys.import(dir);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;
    try stdout_writer.writeAll("Imported FS:\n");
    try want.printFS(stdout_writer, fs);
    try stdout_writer.flush();

    const modfile = try sys.importModfile(dir);
    const task: want.Task = .{ .BuildModule = .{
        .fs = fs,
        .modfile = modfile,
    } };
    const built_any = try sys.spawn_root(task);
    const built: *const @import("exec/wantvm.zig").Module = @ptrCast(&built_any);

    try stdout_writer.writeAll("Built Module:\n");
    try want.printFS(stdout_writer, built.fs);
    try stdout_writer.writeAll("ModuleFile:\n");
    try stdout_writer.writeAll(built.modfile.source);
    try stdout_writer.writeByte('\n');
    try stdout_writer.flush();
}
