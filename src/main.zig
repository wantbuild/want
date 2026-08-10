const std = @import("std");
const sys = @import("sys/root.zig");
const git = @import("git.zig");

pub fn main(init: std.process.Init) !void {
    const arena: std.mem.Allocator = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    const program_name = if (args.len > 0) args[0] else "want";
    if (args.len < 2) {
        try printHelp(io, program_name);
        return;
    }
    const command = args[1];

    if (std.mem.eql(u8, command, "help") or
        std.mem.eql(u8, command, "-h") or
        std.mem.eql(u8, command, "--help"))
    {
        try printHelp(io, program_name);
        return;
    }

    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);

    var system = sys.System.init(arena, io);

    if (std.mem.eql(u8, command, "build")) {
        try build(&system, io, dir);
        return;
    }

    if (std.mem.eql(u8, command, "ui")) {
        const repo = git.Repo.init(dir, io) catch |err| {
            if (err == error.NotAGitRepository) {
                var stdout_buffer: [4096]u8 = undefined;
                var stdout_file_writer: std.Io.File.Writer = .init(.stderr(), io, &stdout_buffer);
                const stdout_writer = &stdout_file_writer.interface;
                stdout_writer.writeAll("Error: current directory is not a git repository.\n") catch {};
                stdout_writer.flush() catch {};
                return;
            }
            return err;
        };

        var ui = try @import("ui/ui.zig").UI.init(&system, arena, io, repo);
        ui.run();
        return;
    }

    try printHelp(io, program_name);
    return error.UnknownCommand;
}

fn printHelp(io: std.Io, program_name: []const u8) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;

    try stdout_writer.print("Usage: {s} <command>\n\n", .{program_name});
    try stdout_writer.writeAll("Commands:\n");
    try stdout_writer.writeAll("  build   Import and build the current workspace\n");
    try stdout_writer.writeAll("  ui      Start the interactive UI\n");
    try stdout_writer.writeAll("  help    Show this help message\n");
    try stdout_writer.flush();
}

pub fn build(bsys: *sys.System, io: std.Io, dir: std.Io.Dir) !void {
    const fs = try bsys.import(dir);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;
    try stdout_writer.writeAll("Imported FS:\n");
    try fs.print(stdout_writer);
    try stdout_writer.flush();
}
