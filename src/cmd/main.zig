const std = @import("std");
const sys = @import("sys");
const git = @import("git");
const spore_cmd = @import("spore.zig");
const fmt_cmd = @import("fmt.zig");
const want = @import("want");

const exec_linux = sys.exec.linux;

/// interrupted tracks whether the user has signalled the process while a
/// container was active (the handler killed it; the command unwinds and the
/// CLI exits with the interrupted status).
var interrupted = std.atomic.Value(bool).init(false);

/// program_io and program_start are shared with timedLogFn, which has no io
/// parameter of its own: main sets them (before anything logs) so every
/// std.log line can be stamped with the seconds elapsed since startup. They
/// are written once before any threads spawn and read-only afterwards.
var program_io: std.Io = undefined;
var program_start: std.Io.Timestamp = undefined;

pub const std_options: std.Options = .{
    .logFn = timedLogFn,
};

/// timedLogFn is std.log's default terminal formatter with the elapsed
/// seconds since program start prepended to each line: a dim timestamp, then
/// the colored level (and scope, when set), then the message.
fn timedLogFn(comptime level: std.log.Level, comptime scope: @TypeOf(.enum_literal), comptime format: []const u8, args: anytype) void {
    const elapsed = program_start.durationTo(std.Io.Timestamp.now(program_io, .awake)).nanoseconds;
    const seconds: f64 = @as(f64, @floatFromInt(elapsed)) / std.time.ns_per_s;

    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    var buffer: [256]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer).terminal();
    defer std.debug.unlockStderr();

    stderr.setColor(.dim) catch {};
    stderr.writer.print("[{d: >7.3}s] ", .{seconds}) catch {};
    stderr.setColor(switch (level) {
        .err => .red,
        .warn => .yellow,
        .info => .green,
        .debug => .magenta,
    }) catch {};
    stderr.setColor(.bold) catch {};
    stderr.writer.writeAll(level.asText()) catch {};
    stderr.setColor(.reset) catch {};
    stderr.setColor(.dim) catch {};
    stderr.setColor(.bold) catch {};
    if (scope != .default) stderr.writer.print("({t})", .{scope}) catch {};
    stderr.writer.writeAll(": ") catch {};
    stderr.setColor(.reset) catch {};
    stderr.writer.print(format ++ "\n", args) catch {};
}

/// cliSignalHandler implements Ctrl-C for the CLI: if a container is running,
/// kill it (the executor's blocking wait then returns and the command
/// unwinds); otherwise exit directly. Only swap/kill happen here, keeping
/// the handler async-signal-safe.
fn cliSignalHandler(sig: std.posix.SIG) callconv(.c) void {
    const pgid = exec_linux.active_container_pgid.swap(0, .seq_cst);
    if (pgid != 0) {
        std.posix.kill(-pgid, std.posix.SIG.KILL) catch {};
        interrupted.store(true, .seq_cst);
        return;
    }
    _ = sig;
    std.process.exit(130);
}

pub fn main(init: std.process.Init) !void {
    const alloc: std.mem.Allocator = init.gpa;

    // Io.Evented (io_uring) has no networking yet (netLookup/netConnectIp/
    // net_send/net_write are stubs returning error.NetworkDown / panicking in
    // lib/std/Io/Uring.zig), so we run on Io.Threaded until Evented gains real
    // DNS + TCP/UDP support. When it does, switch back by uncommenting the
    // evented.init(...) block below and deleting the threaded block.
    //var evented: std.Io.Evented = undefined;
    //try evented.init(init.gpa, .{
    //    .backing_allocator_needs_mutex = true,
    //    .log2_ring_entries = 8,
    //});
    //defer evented.deinit();
    //const io = evented.io();

    var threaded: std.Io.Threaded = undefined;
    // A generous async_limit keeps outbound connects from falling into
    // Threaded's eager/inline fallback (threaded.zig groupAsync) when the
    // worker pool saturates. With the default (CPU-count - 1) and a hostname
    // that resolves to many addresses (e.g. 8 A + 8 AAAA), the concurrent
    // happy-eyeballs connects in HostName.connectMany can exhaust the pool and
    // run one address inline, blocking the loop on a dead address family.
    threaded = std.Io.Threaded.init(init.gpa, .{ .async_limit = .limited(256) });
    defer threaded.deinit();
    const io = threaded.io();

    // Stamp the clock before anything logs, so log lines carry the seconds
    // since program start (see timedLogFn).
    program_io = io;
    program_start = std.Io.Timestamp.now(io, .awake);

    const args = try init.minimal.args.toSlice(alloc);
    defer alloc.free(args);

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

    var system = try sys.System.init(alloc, io, runtime_dir);
    defer system.deinit();

    // Ctrl-C: kill the active container (if any) and unwind; without a
    // container the signal exits directly from the handler.
    const sig_act: std.posix.Sigaction = .{
        .handler = .{ .handler = cliSignalHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &sig_act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &sig_act, null);

    if (std.mem.eql(u8, command, "build")) {
        // spawnBuild reports "not a module" errors (with compile diagnostics)
        // itself; exit non-zero without printing again.
        want.spawnBuild(&system) catch |err| {
            if (err == error.NotAModule or err == error.InvalidModuleConfig) std.process.exit(1);
            return err;
        };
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

        var ui = try @import("ui").UI.init(&system, alloc, io, repo);
        ui.run();
        return;
    }

    if (std.mem.eql(u8, command, "exec")) {
        if (args.len < 3) return error.MissingArgument;
        try execCommand(io, alloc, &system, args[2..]);
        return;
    }

    if (std.mem.eql(u8, command, "run")) {
        if (args.len < 3) return error.MissingArgument;
        try want.run(io, &system, args[2]);
        // A ^C while the container ran kills it and unwinds here; report the
        // interrupted status instead of success.
        if (interrupted.load(.seq_cst)) std.process.exit(130);
        return;
    }

    if (std.mem.eql(u8, command, "sp")) {
        if (args.len < 3) return error.MissingArgument;
        try spore_cmd.main(io, &system, args[2..]);
        return;
    }

    if (std.mem.eql(u8, command, "fmt")) {
        const out = try fmt_cmd.run(io, alloc, args[2..], .all, ".");
        if (out.parse_errors or (out.changed and !out.write)) std.process.exit(1);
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

fn printHelp(io: std.Io, program_name: []const u8) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;

    try stdout_writer.print("Usage: {s} <command>\n\n", .{program_name});
    try stdout_writer.writeAll("Commands:\n");
    try stdout_writer.writeAll("  build   Import and build the current workspace\n");
    try stdout_writer.writeAll("  ui      Start the interactive UI\n");
    try stdout_writer.writeAll("  exec    Execute a binary within a container\n");
    try stdout_writer.writeAll("  run     Compile and run a spore program with a build context\n");
    try stdout_writer.writeAll("  sp      Compile and run a spore module (sp build | sp run | sp test | sp fmt)\n");
    try stdout_writer.writeAll("  fmt     Check formatting of spore and config files; -w rewrites them\n");
    try stdout_writer.writeAll("  help    Show this help message\n");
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
    const initBin = try wantfs.importPath(io, bsys.alloc, s.wo(), program_path);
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
        .init = .{ .memfd = initBin },
        .args = &.{program_path},
        .env = env,
        .wd = "/root",
        .mounts = &mounts,
        .stdin = .{ .attach = try bsys.add_port(.{ .stdin = std.Io.File.stdin() }) },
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
