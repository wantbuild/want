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
    defer system.deinit();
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
        try execCommand(io, arena, &system, args[2..]);
        return;
    }

    if (std.mem.eql(u8, command, "eval")) {
        if (args.len < 3) return error.MissingArgument;
        try evalCommand(io, &system, args[2..]);
        return;
    }

    try printHelp(io, program_name);
    return error.UnknownCommand;
}

fn execCommand(io: std.Io, alloc: std.mem.Allocator, bsys: *sys.System, args: []const [:0]const u8) !void {
    if (args.len < 1) return error.MissingArgument;
    const program_path = args[0];
    var s = stores.Mem.init(alloc);
    defer s.deinit();
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    const wt = try bsys.addDir(dir);
    const spawned = try execTerminal(io, s.rw(), bsys, wt, program_path);
    const job = spawned[1];
    _ = try job.await();
}

fn evalCommand(io: std.Io, bsys: *sys.System, args: []const [:0]const u8) !void {
    if (args.len < 1) return error.MissingArgument;
    const path: []const u8 = args[0];
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    const wt = try bsys.addDir(dir);
    var snap = try wt.view(io, null);
    defer snap.deinit();
    const spore_exec = @import("exec/spore/spore.zig");
    const task = spore_exec.Task{ .root = snap.root(), .path = path };
    const spawned = try spore_exec.spawn(io, bsys, snap.ro, snap.wo(), task);
    const job = spawned[1];
    _ = try job.await();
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
    try stdout_writer.writeAll("  eval    Compile and print a spore module\n");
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

const stores = @import("stores");

/// execTerminal runs a terminal
pub fn execTerminal(io: std.Io, s: stores.RW, bsys: *sys.System, _: *sys.WorkTree, program_path: []const u8) !struct { sys.FQJobID, *sys.Job } {
    const env: []const []const u8 = &.{
        "PATH=/usr/bin:/usr/local/sbin",
        "SHELL=/usr/bin/fish",
        "HOME=/root",
        "USER=root",
        "XDG_RUNTIME_DIR=/run/user/0",
        "WAYLAND_DISPLAY=wayland-1",
        "XDG_SESSION_TYPE=wayland",
        "TERM=xterm-256color",
    };
    const wantfs = @import("wantfs");
    const initBin = try wantfs.importPath(io, s.wo(), program_path);
    const exec_linux = @import("exec/linux/linux.zig");
    var mounts = [_]exec_linux.CSpawnTask.Mount{
        .{ .dst = "/proc", .src = .procfs },
        .{ .dst = "/root", .src = .empty_dir },
        .{ .dst = "/tmp", .src = .empty_dir },
        .{ .dst = "/sys", .src = .sysfs },
        .{ .dst = "/sys/fs/cgroup", .src = .cgroup2fs },
        .{ .dst = "/dev", .src = .empty_dir },
        .{ .dst = "/dev/pts", .src = .devpts },

        .{ .dst = "/usr", .src = try exec_linux.createHostPathMountSrc(bsys, "/usr", .host_ro) },
        .{ .dst = "/lib", .src = try exec_linux.createHostPathMountSrc(bsys, "/lib", .host_ro) },
        .{ .dst = "/lib64", .src = try exec_linux.createHostPathMountSrc(bsys, "/lib64", .host_ro) },
        .{ .dst = "/bin", .src = try exec_linux.createHostPathMountSrc(bsys, "/bin", .host_ro) },
        .{ .dst = "/run", .src = try exec_linux.createHostPathMountSrc(bsys, "/run", .host_ro) },
        // .{
        //     .dst = "_",
        //     .src = try exec_linux.createWorkTreeMountSrc(bsys, wt, .wtrw),
        // },
    };
    const x = exec_linux.CSpawnTask{
        .init = initBin,
        .args = &.{program_path},
        .env = env,
        .wd = "/root",
        .mounts = &mounts,
        .stdin = .{ .attach = try bsys.add_port(.stdin) },
        .stderr = .{ .log = {} },
        .stdout = .{ .log = {} },
    };
    return try exec_linux.cspawn(io, bsys, s, x);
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
