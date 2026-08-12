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

    try std.Io.Dir.cwd().createDirPath(io, "/tmp/want");
    var runtime_dir = try std.Io.Dir.openDirAbsolute(io, "/tmp/want", .{ .iterate = true });
    defer runtime_dir.close(io);

    var system = try sys.System.init(arena, io, runtime_dir);
    try system.loadJobs();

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

    if (std.mem.eql(u8, command, "exec")) {
        if (args.len < 3) return error.MissingArgument;
        try execCommand(arena, io, args[2..]);
        return;
    }

    try printHelp(io, program_name);
    return error.UnknownCommand;
}

fn execCommand(alloc: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    const SpawnConfig = @import("exec/linux/spawn.zig").SpawnConfig;
    const MountConfig = @import("exec/linux/config.zig").MountConfig;

    const path = args[0];

    const binary = blk: {
        var file = if (std.fs.path.isAbsolute(path))
            try std.Io.Dir.openFileAbsolute(io, path, .{ .allow_directory = false })
        else
            try std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
        defer file.close(io);

        const stat = try file.stat(io);
        const buf = try alloc.alloc(u8, stat.size);
        errdefer alloc.free(buf);

        var reader: std.Io.File.Reader = .initSize(file, io, &.{}, stat.size);
        try reader.interface.readSliceAll(buf);
        break :blk buf;
    };

    var exec_args = try alloc.alloc([]const u8, args.len);
    for (args, 0..) |arg, i| {
        exec_args[i] = arg;
    }

    const mounts = [_]MountConfig{
        .{ .dst = "/proc", .src = .procfs },
        .{ .dst = "/root", .src = .{ .tmpfs = .{ .max_size = 100e6 } } },
        .{ .dst = "/tmp", .src = .{ .tmpfs = .{ .max_size = 100e6 } } },
        .{ .dst = "/var/tmp", .src = .{ .tmpfs = .{ .max_size = 100e6 } } },
        .{ .dst = "/sys", .src = .sysfs },

        // .{ .dst = "/usr/lib", .src = .{ .host_ro = "/usr/lib" } },
        // .{ .dst = "/usr/lib64", .src = .{ .host_ro = "/usr/lib64" } },
        // .{ .dst = "/usr/share", .src = .{ .host_ro = "/usr/share" } },
        // .{ .dst = "/usr/bin", .src = .{ .host_ro = "/usr/bin" } },
        .{ .dst = "/usr", .src = .{ .host_ro = "/usr" } },
        .{ .dst = "/lib", .src = .{ .host_ro = "/lib" } },
        .{ .dst = "/lib64", .src = .{ .host_ro = "/lib64" } },
        .{ .dst = "/bin", .src = .{ .host_ro = "/bin" } },

        // .{ .dst = "/dev", .src = .devtmpfs },
        .{ .dst = "/dev", .src = .{ .tmpfs = .{ .max_size = 100e6 } } },
        .{ .dst = "/dev/zero", .src = .{ .host_rw = "/dev/zero" } },
        .{ .dst = "/dev/null", .src = .{ .host_rw = "/dev/null" } },
        .{ .dst = "/dev/urandom", .src = .{ .host_rw = "/dev/urandom" } },
        .{ .dst = "/dev/tty", .src = .{ .host_rw = "/dev/tty" } },
        .{ .dst = "/dev/shm", .src = .{ .host_rw = "/dev/shm" } },
        .{ .dst = "/dev/pts", .src = .devpts },
        .{ .dst = "/dev/dri", .src = .{ .host_rw = "/dev/dri" } },
        .{ .dst = "/dev/ptmx", .src = .{ .symlink = "pts/ptmx" } },
        .{ .dst = "/sys/fs/cgroup", .src = .cgroup2fs },

        .{ .dst = "/run/user/0", .src = .{ .tmpfs = .{ .max_size = 100e6 } } },
        .{ .dst = "/run/user/0/wayland-1", .src = .{ .host_rw = "/run/user/1000/wayland-1" } },
    };

    const env: []const []const u8 = &[_][]const u8{
        "PATH=/usr/bin:/usr/local/sbin",
        "SHELL=/usr/bin/fish",
        "HOME=/root",
        "USER=root",
        "XDG_RUNTIME_DIR=/run/user/0",
        "WAYLAND_DISPLAY=wayland-1",
        "XDG_SESSION_TYPE=wayland",
    };

    var env_args = try alloc.alloc([]const u8, 2);
    env_args[0] = "PATH=/usr/bin:/bin:/usr/sbin:/sbin";
    env_args[1] = "TERM=xterm-256color";

    const rootfs = try tmpDir(io, "want-exec");

    const cfg = SpawnConfig{
        .binary = binary,
        .args = exec_args,
        .env = env[0..],
        .root = rootfs,
        .mounts = mounts[0..],
        .network = &.{},
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    };

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;

    try stdout_writer.print("SpawnConfig:\n", .{});
    try stdout_writer.print("  binary: {d} bytes\n", .{cfg.binary.len});
    try stdout_writer.print("  args: {any}\n", .{cfg.args});
    try stdout_writer.print("  env: {any}\n", .{cfg.env});
    try stdout_writer.print("  mounts: {any}\n", .{cfg.mounts});
    try stdout_writer.print("  network: {any}\n", .{cfg.network});
    try stdout_writer.print("  stdin: {}\n", .{cfg.stdin});
    try stdout_writer.print("  stdout: {}\n", .{cfg.stdout});
    try stdout_writer.print("  stderr: {}\n", .{cfg.stderr});
    try stdout_writer.flush();

    const spawn_mod = @import("exec/linux/spawn.zig");
    var child = try spawn_mod.spawn(io, alloc, cfg);
    const term = try child.wait(io);

    try stdout_writer.print("Child exited with {any}\n", .{term});
    try stdout_writer.flush();
}

fn printHelp(io: std.Io, program_name: []const u8) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;

    try stdout_writer.print("Usage: {s} <command>\n\n", .{program_name});
    try stdout_writer.writeAll("Commands:\n");
    try stdout_writer.writeAll("  build   Import and build the current workspace\n");
    try stdout_writer.writeAll("  ui      Start the interactive UI\n");
    try stdout_writer.writeAll("  exec    Execute a binary within a container\n");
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

// tmpDir creates a new directory at /tmp/{pat}-{8 * base64 random characters}
fn tmpDir(io: std.Io, pat: []const u8) !std.Io.Dir {
    const prefix = "/tmp/";

    var random_bytes: [6]u8 = undefined;
    std.Io.random(io, &random_bytes);

    var path_buf: [256]u8 = undefined;
    const total_len = prefix.len + pat.len + "-".len + 8;
    if (total_len > path_buf.len) return error.PathTooLong;

    @memcpy(path_buf[0..prefix.len], prefix);
    @memcpy(path_buf[prefix.len..][0..pat.len], pat);
    path_buf[prefix.len + pat.len] = '-';
    _ = std.base64.url_safe_no_pad.Encoder.encode(
        path_buf[prefix.len + pat.len + 1 ..][0..8],
        &random_bytes,
    );

    const path = path_buf[0..total_len];
    return std.Io.Dir.cwd().createDirPathOpen(io, path, .{
        .open_options = .{ .iterate = true },
    });
}
