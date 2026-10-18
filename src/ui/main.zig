const std = @import("std");
const zio = @import("zio");
const sys = @import("sys");
const exec = @import("exec");
const git = @import("git");
const ui = @import("ui");

/// zio_options is zio's compile-time configuration, read from the root module.
pub const zio_options: zio.Options = .{ .scheduling = .work_stealing };

pub fn main(init: std.process.Init) !void {
    const alloc: std.mem.Allocator = init.gpa;

    // zio is the process-wide io (see src/cmd/main.zig). The UI runs on the
    // raylib thread, which stays a plain OS thread but acts as executor 0
    // (enable_main_executor): its update-loop tasks wait on the runtime's
    // regular io the way production code does. The blocking handle is avoided
    // deliberately — zio's foreign-thread blocking path can panic in
    // Group.cancel when a canceled blocking task waits on a group.
    var rt = try zio.Runtime.init(init.gpa, .{
        .executors = .auto,
        .enable_main_executor = true,
        .stack_pool = sys.runtime_options.stack_pool,
    });
    defer rt.deinit();
    const io = rt.io();

    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);

    const runtime_path = init.environ_map.get("WANT_RUNTIME_DIR") orelse "/tmp/want";
    try std.Io.Dir.cwd().createDirPath(io, runtime_path);
    var runtime_dir = try std.Io.Dir.openDirAbsolute(io, runtime_path, .{ .iterate = true });
    defer runtime_dir.close(io);

    var system = try sys.System.init(alloc, io, rt, runtime_dir, try exec.Executor.create(io, alloc), .{ .limits = try sys.systemLimit() });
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
