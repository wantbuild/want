const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");
const git = @import("git");
const ui = @import("ui");

pub fn main(init: std.process.Init) !void {
    const alloc: std.mem.Allocator = init.gpa;

    // Io.Evented (io_uring) has no networking yet, so run on Io.Threaded; see
    // src/cmd/main.zig for the full rationale.
    var threaded: std.Io.Threaded = undefined;
    threaded = std.Io.Threaded.init(init.gpa, .{ .async_limit = .limited(64) });
    defer threaded.deinit();
    const io = threaded.io();

    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);

    const runtime_path = init.environ_map.get("WANT_RUNTIME_DIR") orelse "/tmp/want";
    try std.Io.Dir.cwd().createDirPath(io, runtime_path);
    var runtime_dir = try std.Io.Dir.openDirAbsolute(io, runtime_path, .{ .iterate = true });
    defer runtime_dir.close(io);

    var system = try sys.System.init(alloc, io, runtime_dir, try exec.Executor.create(io, alloc), .{ .limits = try sys.systemLimit() });
    defer system.deinit();

    const repo = git.Repo.open(dir, io) catch |err| {
        if (err == error.NotAGitRepository) {
            var stderr_buffer: [4096]u8 = undefined;
            var stderr_file_writer: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
            const stderr_writer = &stderr_file_writer.interface;
            stderr_writer.writeAll("Error: current directory is not a git repository.\n") catch {};
            stderr_writer.flush() catch {};
            return;
        }
        return err;
    };

    var app = try ui.UI.init(&system, alloc, io, repo);
    app.run();
}
