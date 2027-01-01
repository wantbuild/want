const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys");
const exec = @import("exec");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");
const zio = @import("zio");

const spore_cmd = @import("spore.zig");
const fmt_cmd = @import("fmt.zig");
const init_cmd = @import("init.zig");
const create_cmd = @import("create.zig");
const run_cmd = @import("run.zig");
const secrets_cmd = @import("secrets.zig");
const config = @import("config.zig");
const build_cmd = @import("build.zig");
const jobs_cmd = @import("jobs.zig");
const logs_cmd = @import("logs.zig");
const loop_cmd = @import("loop.zig");
const purge_cmd = @import("purge.zig");
const prune_cmd = @import("prune.zig");
const version_cmd = @import("version.zig");
const cache_ports = @import("cache_ports.zig");
const publish = @import("publish");

/// interrupted tracks whether the user has signalled the process while a
/// command was running (the watcher cancelled its root jobs; the command
/// unwinds and the CLI exits with the interrupted status).
var interrupted = std.atomic.Value(bool).init(false);

/// log_level is the runtime log filter, configured by WANT_LOG_LEVEL. It
/// defaults to errors only: normal builds stay quiet (the tty job tree carries
/// progress), and `WANT_LOG_LEVEL=info`/`debug` restores the chattier output.
/// It is written once in main before any thread exists and read-only after.
var log_level: std.log.Level = .err;

/// program_io and program_start are shared with timedLogFn, which has no io
/// parameter of its own: main sets them (before anything logs) so every
/// std.log line can be stamped with the seconds elapsed since startup. They
/// are written once before any threads spawn and read-only afterwards.
/// program_io starts at the debug io so that a log emitted before the runtime
/// exists (or by the runtime while it initializes) can still take a
/// timestamp; main replaces it with the runtime io as soon as it is up.
var program_io: std.Io = null_io;
var program_start: std.Io.Timestamp = .zero;

/// null_io is a stand-in used until main installs the runtime io. It is only
/// ever asked for timestamps, which must work during early startup.
const null_io: std.Io = std.Options.debug_io;

pub const std_options: std.Options = .{
    .logFn = timedLogFn,
    // Compile in every level so WANT_LOG_LEVEL can raise verbosity at runtime
    // in release builds too (their default ceiling is only .info); timedLogFn
    // applies the runtime filter.
    .log_level = .debug,
};

/// zio_options is zio's compile-time configuration, read from the root module.
/// Work-stealing keeps every executor busy on an uneven job graph.
pub const zio_options: zio.Options = .{ .scheduling = .work_stealing };

/// LogLevelSetting is parseLogLevel's result: the level to use, and the
/// unrecognized WANT_LOG_LEVEL value (if any) so main can report it.
const LogLevelSetting = struct {
    level: std.log.Level,
    bad: ?[]const u8 = null,
};

/// parseLogLevel interprets WANT_LOG_LEVEL, accepting error/err, warn/warning,
/// info, and debug case-insensitively. An unset or unrecognized value selects
/// errors only; unrecognized values are returned in `bad`.
fn parseLogLevel(value: ?[]const u8) LogLevelSetting {
    const text = value orelse return .{ .level = .err };
    if (std.ascii.eqlIgnoreCase(text, "error") or std.ascii.eqlIgnoreCase(text, "err")) return .{ .level = .err };
    if (std.ascii.eqlIgnoreCase(text, "warn") or std.ascii.eqlIgnoreCase(text, "warning")) return .{ .level = .warn };
    if (std.ascii.eqlIgnoreCase(text, "info")) return .{ .level = .info };
    if (std.ascii.eqlIgnoreCase(text, "debug")) return .{ .level = .debug };
    return .{ .level = .err, .bad = text };
}

/// logEnabled reports whether a message at `level` passes the WANT_LOG_LEVEL
/// filter.
fn logEnabled(level: std.log.Level) bool {
    return @backingInt(level) <= @backingInt(log_level);
}

/// raiseOpenFileLimit lifts the soft RLIMIT_NOFILE to the hard limit. The
/// limit is per process, and a build keeps one directory open per job for its
/// lifetime, so a cold build's job tree (hundreds of jobs) exceeds the common
/// 1024 soft default (login shells, desktop sessions) and dies with
/// ProcessFdQuotaExceeded. Growing to the hard limit -- which the user or
/// service manager chose -- keeps the build within what the system allows;
/// any failure leaves the inherited budget untouched.
fn raiseOpenFileLimit() void {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const budget = std.posix.getrlimit(.NOFILE) catch return;
    if (budget.cur >= budget.max) return;
    std.posix.setrlimit(.NOFILE, .{ .cur = budget.max, .max = budget.max }) catch return;
}

/// timedLogFn is std.log's default terminal formatter with the elapsed
/// seconds since program start prepended to each line: a dim timestamp, then
/// the colored level (and scope, when set), then the message. Messages above
/// the WANT_LOG_LEVEL filter (default: errors only) are dropped. When a tty
/// job tree is live, the tree region is erased first and repainted on the next
/// frame, so log lines scroll above the tree instead of corrupting it.
fn timedLogFn(comptime level: std.log.Level, comptime scope: @TypeOf(.enum_literal), comptime format: []const u8, args: anytype) void {
    if (!logEnabled(level)) return;

    const elapsed = program_start.durationTo(std.Io.Timestamp.now(program_io, .awake)).nanoseconds;
    const seconds: f64 = @as(f64, @floatFromInt(elapsed)) / std.time.ns_per_s;

    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    var buffer: [256]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer).terminal();
    defer std.debug.unlockStderr();

    // logBegin/logEnd hold the reporter's lock across the whole line, so a
    // frame cannot repaint between the erase and the message.
    const reporter = build_cmd.active_reporter.load(.acquire);
    if (reporter) |r| r.logBegin();
    defer if (reporter) |r| r.logEnd();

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

/// signalWatcher waits for SIGINT/SIGTERM on a runtime task and cancels every
/// root job, so one ^C tears the whole build down instead of killing a single
/// registered container. It runs as a task because a signal handler cannot
/// take the System lock or walk the job tree; zio installs an async-signal-safe
/// OS handler that only wakes this waiter. A second signal force-exits without
/// waiting for the build to unwind.
fn signalWatcher(io: std.Io, system: *sys.System, sigint: *zio.Signal, sigterm: *zio.Signal) void {
    waitForSignal(io, sigint, sigterm) catch return;
    if (build_cmd.active_reporter.load(.seq_cst)) |r| r.eraseForSignal();
    interrupted.store(true, .seq_cst);
    // With no running root job (a serve loop, an import) nothing else will
    // stop, so exit now rather than leave the command waiting.
    if (system.cancelRootJobs() == 0) std.process.exit(130);
    // The root jobs are cancelled and the command is unwinding; a second
    // signal does not wait for that teardown.
    waitForSignal(io, sigint, sigterm) catch return;
    std.process.exit(130);
}

/// waitForSignal blocks until SIGINT or SIGTERM is delivered, racing the two
/// zio watchers so either one wakes it.
fn waitForSignal(io: std.Io, sigint: *zio.Signal, sigterm: *zio.Signal) !void {
    const Race = union(enum) { interrupt: void, terminate: void };
    var storage: [2]Race = undefined;
    var select = std.Io.Select(Race).init(io, &storage);
    select.async(.interrupt, waitForOne, .{sigint});
    select.async(.terminate, waitForOne, .{sigterm});
    defer select.cancelDiscard();
    _ = try select.await();
}

/// waitForOne is waitForSignal's Select arm: it waits on one zio.Signal. A
/// cancellation (the watcher is being torn down) ends the wait.
fn waitForOne(sig: *zio.Signal) void {
    sig.wait() catch {};
}

pub fn main(init: std.process.Init) !void {
    const alloc: std.mem.Allocator = init.gpa;

    // WANT_LOG_LEVEL selects the CLI's log verbosity (default: errors only).
    // Parse it before any thread exists; timedLogFn reads the global.
    const log_setting = parseLogLevel(init.environ_map.get("WANT_LOG_LEVEL"));
    log_level = log_setting.level;

    // Raise the soft open-file limit before any build runs (see
    // raiseOpenFileLimit): the common 1024 soft default is below what a cold
    // build's job tree uses.
    raiseOpenFileLimit();

    // zio is the process-wide io: an async runtime (io_uring on Linux) whose
    // std.Io implementation includes the networking the old Threaded backend
    // provided. The CLI body runs as one runtime task, so any future created
    // with the runtime's regular io can be awaited; only the signal handler
    // stays on the plain main thread.
    //
    // enable_main_executor is off deliberately: with the main thread acting as
    // executor 0, a blocking-mode file op issued from main deadlocks while any
    // long-lived blocking task runs on zio's thread pool (repro: Runtime with
    // enable_main_executor = true, `blockingIo().async(idleLoop)`, then
    // `blockingIo().symLink(...)` from main never returns). Keeping main a
    // plain thread also keeps the signal handler off the runtime's threads.
    var rt = try zio.Runtime.init(init.gpa, sys.runtime_options);
    defer rt.deinit();

    // Stamp the clock before anything logs, so log lines carry the seconds
    // since program start (see timedLogFn). This runs on the plain main
    // thread, before any task exists, so early logs (including zio's own) are
    // safe.
    program_io = rt.io();
    program_start = std.Io.Timestamp.now(program_io, .awake);

    var handle = try rt.spawn(runCommand, .{ rt, init, alloc, log_setting });
    handle.join() catch |err| {
        // A ^C cancels the running build and unwinds it; report the
        // conventional interrupted status instead of an error trace.
        if (interrupted.load(.seq_cst)) std.process.exit(130);
        return err;
    };
}

/// CmdContext is the state the dispatcher hands to a subcommand's run
/// function. The workspace-only fields (`dir` and `system`) are null for
/// commands flagged `needs_system = false`.
pub const CmdContext = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    init: std.process.Init,
    program_name: []const u8,
    /// args is the command line following the command name.
    args: []const [:0]const u8,
    state_path: []const u8,
    config_path: []const u8,
    /// dir is the current directory, opened for workspace commands.
    dir: ?std.Io.Dir = null,
    /// system is the initialized build system for workspace commands.
    system: ?*sys.System = null,
};

/// Flag is a command-line option rendered beneath its command in the
/// top-level help. `value` is the metavariable following the flag name, or
/// null for a boolean flag.
pub const Flag = struct {
    name: []const u8,
    value: ?[]const u8 = null,
    help: []const u8,
};

/// Cmd is a subcommand: its dispatch function along with the metadata used to
/// describe it.
pub const Cmd = struct {
    name: []const u8,
    usage: []const u8,
    examples: []const []const u8 = &.{},
    /// flags are the command's options, rendered under its usage line.
    flags: []const Flag = &.{},
    help: []const u8,
    run: *const fn (ctx: *const CmdContext) anyerror!void,
    /// needs_system marks the commands that require the current directory, the
    /// state directory, the config budget, and a sys.System before run is
    /// called.
    needs_system: bool = true,
};

const build_flags = [_]Flag{
    .{ .name = "--publish", .help = "Run the unit wantfiles' .sink procs once the build is green" },
    .{ .name = "--json", .help = "Write JSON Lines job events on stdout instead of the live job tree (mutually exclusive with --no-tty)" },
    .{ .name = "--no-tty", .help = "Print one changed job id per line instead of the live job tree (mutually exclusive with --json)" },
    .{ .name = "--sqlite", .value = "DSN", .help = "Open and initialize a SQLite database for the build's job events" },
    .{ .name = "--secret", .value = "NAME:PATH", .help = "Supply a raw secret for a --publish build" },
    .{ .name = "--secrets", .value = "NAME:PATH", .help = "Supply a spore map of named values for a --publish build" },
    .{ .name = "--http", .value = "NAME:PATH", .help = "Supply a host-pinned HTTP session (a base URL) for a --publish build" },
};

const generate_flags = [_]Flag{
    .{ .name = "--json", .help = "Write JSON Lines job events on stdout instead of the live job tree (mutually exclusive with --no-tty)" },
    .{ .name = "--no-tty", .help = "Print one changed job id per line instead of the live job tree (mutually exclusive with --json)" },
};

const export_flags = [_]Flag{
    .{ .name = "-f", .help = "Overwrite an existing destination (alias: --force)" },
    .{ .name = "--git", .value = "REF", .help = "Build this Git revision with Git metadata instead of the workspace" },
    .{ .name = "--json", .help = "Write JSON Lines job events on stdout instead of the live job tree (mutually exclusive with --no-tty)" },
    .{ .name = "--no-tty", .help = "Print one changed job id per line instead of the live job tree (mutually exclusive with --json)" },
    .{ .name = "--sqlite", .value = "DSN", .help = "Open and initialize a SQLite database for the build's job events" },
};

/// Cmds lists every top-level subcommand, in help-display order. The dispatcher
/// indexes it by name (see buildCommandIndex); -h/--help are aliases for help.
const Cmds = [_]Cmd{
    .{
        .name = "init",
        .usage = "init",
        .help = "Initialize the current directory as a want module (writes WANT and .wantignore)",
        .run = cmdInit,
        .needs_system = false,
    },
    .{
        .name = "create",
        .usage = "create <path>",
        .examples = &.{"create hello_world.want"},
        .help = "Create an empty templated .want or .wants planning file",
        .run = cmdCreate,
        .needs_system = false,
    },
    .{
        .name = "build",
        .usage = "build [path...]",
        .examples = &.{"build --json"},
        .flags = &build_flags,
        .help = "Import and build the workspace (default all targets)",
        .run = cmdBuild,
    },
    .{
        .name = "generate",
        .usage = "generate <path...>",
        .examples = &.{"generate --json"},
        .flags = &generate_flags,
        .help = "Build the workspace, then write the derived files matching the query into it (refuses to overwrite source-tree files unless they are in .wantignore)",
        .run = cmdGenerate,
    },
    .{
        .name = "ls",
        .usage = "ls [--git REF] [path]",
        .flags = &.{
            .{ .name = "--git", .value = "REF", .help = "Build this Git revision with Git metadata instead of the workspace" },
        },
        .help = "Build, then list the output filesystem",
        .run = cmdLs,
    },
    .{
        .name = "cat",
        .usage = "cat [--git REF] <path>",
        .flags = &.{
            .{ .name = "--git", .value = "REF", .help = "Build this Git revision with Git metadata instead of the workspace" },
        },
        .help = "Build, then write an output file to stdout",
        .run = cmdCat,
    },
    .{
        .name = "export",
        .usage = "export [--git REF] [-f] <dest>:<path>...",
        .examples = &.{"export --git HEAD /usr/local/bin/want:build/exec/want-amd64-linux"},
        .flags = &export_flags,
        .help = "Build, then copy the requested output files or directories to local paths (refuses to overwrite unless -f)",
        .run = cmdExport,
    },
    .{
        .name = "serve-http",
        .usage = "serve-http <addr>",
        .examples = &.{"serve-http 127.0.0.1:8080"},
        .help = "Build, then serve the output filesystem over HTTP",
        .run = cmdServeHttp,
    },
    .{
        .name = "host-run",
        .usage = "host-run <path>",
        .examples = &.{"host-run --net eth0:stdout build/net-demo.sp"},
        .flags = &.{
            .{ .name = "--net", .value = "[<name>:]<internet|private|stdout|loopback>", .help = "Attach a network backend to the program's container (loopback may omit the name)" },
        },
        .help = "Compile and run a spore program with a build context",
        .run = cmdRun,
    },
    .{
        .name = "run",
        .usage = "run <url>",
        .examples = &.{"run ./volume"},
        .help = "Pull a spore procedure volume (a local ./dir or http(s) URL) and run it with stdin/stdout/stderr",
        .run = cmdRunUrl,
    },
    .{
        .name = "pull",
        .usage = "pull <url>",
        .examples = &.{"pull http://127.0.0.1:8080/"},
        .help = "Pull a volume's root cell and blobs into the local store",
        .run = cmdPull,
    },
    .{
        .name = "sp",
        .usage = "sp <build|run|test|fmt> ...",
        .help = "Compile and run a spore package",
        .run = cmdSp,
    },
    .{
        .name = "fmt",
        .usage = "fmt [path...]",
        .flags = &.{
            .{ .name = "-w", .help = "Rewrite files in place (alias: --write)" },
        },
        .help = "Check formatting of spore and config files",
        .run = cmdFmt,
    },
    .{
        .name = "build-git",
        .usage = "build-git [ref] [path...]",
        .examples = &.{"build-git HEAD --json"},
        .flags = &build_flags,
        .help = "Build a WANT module loaded from Git (default ref: HEAD, all targets)",
        .run = cmdBuildGit,
    },
    .{
        .name = "version",
        .usage = "version",
        .help = "Print the Zig compiler version and the Git revision metadata embedded in this binary",
        .run = cmdVersion,
        .needs_system = false,
    },
    .{
        .name = "loop",
        .usage = "loop",
        .help = "Watch the current workspace and print filesystem change events",
        .run = cmdLoop,
        .needs_system = false,
    },
    .{
        .name = "jobs",
        .usage = "jobs",
        .help = "List the root jobs recorded in the state directory",
        .run = cmdJobs,
    },
    .{
        .name = "logs",
        .usage = "logs [job-id]",
        .examples = &.{"logs --logname stderr"},
        .flags = &.{
            .{ .name = "--logname", .value = "NAME", .help = "Restrict the output to a single stream (for example stderr)" },
        },
        .help = "Print a root job's logs and its children's logs (default: the last root job)",
        .run = cmdLogs,
    },
    .{
        .name = "config",
        .usage = "config",
        .help = "Print the resolved state and config directories, the config package's exports, secrets, and HTTP clients",
        .run = cmdConfig,
        .needs_system = false,
    },
    .{
        .name = "purge",
        .usage = "purge",
        .help = "Clear the local and git import caches and cached non-IO tasks",
        .run = cmdPurge,
    },
    .{
        .name = "prune",
        .usage = "prune",
        .help = "Remove job history older than an hour with no cache entry, then garbage-collect the blob store",
        .run = cmdPrune,
    },
    .{
        .name = "help",
        .usage = "help",
        .help = "Show this help message",
        .run = cmdHelp,
        .needs_system = false,
    },
};

/// buildCommandIndex maps every Cmds name (plus the -h/--help aliases) to its
/// command. The keys borrow the static Cmds entries, so the index needs no
/// ownership of them.
fn buildCommandIndex(alloc: std.mem.Allocator) !std.StringHashMap(*const Cmd) {
    var index = std.StringHashMap(*const Cmd).init(alloc);
    errdefer index.deinit();
    for (&Cmds) |*cmd| try index.put(cmd.name, cmd);
    if (index.get("help")) |help| {
        try index.put("-h", help);
        try index.put("--help", help);
    }
    return index;
}

fn cmdHelp(ctx: *const CmdContext) !void {
    try printHelp(ctx.io, ctx.program_name);
}

fn cmdJobs(ctx: *const CmdContext) !void {
    try jobs_cmd.run(ctx.io, ctx.system.?, ctx.alloc);
}

fn cmdLogs(ctx: *const CmdContext) !void {
    try logs_cmd.run(ctx.io, ctx.system.?, ctx.alloc, ctx.args, ctx.program_name);
}

fn cmdLoop(ctx: *const CmdContext) !void {
    var dir = try std.Io.Dir.cwd().openDir(ctx.io, ".", .{ .iterate = true });
    defer dir.close(ctx.io);
    try loop_cmd.run(ctx.io, dir, ctx.alloc);
}

fn cmdPurge(ctx: *const CmdContext) !void {
    try purge_cmd.run(ctx.io, ctx.dir.?, ctx.system.?);
}

fn cmdPrune(ctx: *const CmdContext) !void {
    try prune_cmd.run(ctx.io, ctx.system.?);
}

fn cmdConfig(ctx: *const CmdContext) !void {
    // A config package that fails to compile was already reported by
    // loadPackage; exit non-zero without an error trace.
    config.printConfig(ctx.io, ctx.alloc, ctx.init.environ_map, ctx.state_path, ctx.config_path) catch |err| switch (err) {
        error.CompileFailed => std.process.exit(1),
        else => return err,
    };
}

fn cmdInit(ctx: *const CmdContext) !void {
    init_cmd.run(ctx.io, std.Io.Dir.cwd()) catch |err| switch (err) {
        error.AlreadyAModule => {
            std.log.err("init: a WANT file already exists; this directory is already a module", .{});
            std.process.exit(1);
        },
        else => return err,
    };
}

fn cmdCreate(ctx: *const CmdContext) !void {
    const path = parseCreatePath(ctx.args) catch |err| {
        try printCreateUsage(ctx.io, ctx.program_name, err);
        std.process.exit(2);
    };
    create_cmd.run(ctx.io, std.Io.Dir.cwd(), path) catch |err| switch (err) {
        error.EmptyPath, error.UnknownExtension => {
            try printCreateUsage(ctx.io, ctx.program_name, err);
            std.process.exit(2);
        },
        error.PathAlreadyExists => {
            std.log.err("create: {s} already exists", .{path});
            std.process.exit(1);
        },
        else => return err,
    };
}

fn cmdBuild(ctx: *const CmdContext) !void {
    try build_cmd.build(ctx.io, ctx.dir.?, ctx.system.?, ctx.alloc, ctx.args, ctx.init.environ_map, ctx.program_name, ctx.config_path);
}

fn cmdBuildGit(ctx: *const CmdContext) !void {
    try build_cmd.buildGit(ctx.io, ctx.dir.?, ctx.system.?, ctx.alloc, ctx.args, ctx.init.environ_map, ctx.program_name, ctx.config_path);
}

fn cmdVersion(ctx: *const CmdContext) !void {
    try version_cmd.run(ctx.io);
}

fn cmdGenerate(ctx: *const CmdContext) !void {
    try build_cmd.generate(ctx.io, ctx.dir.?, ctx.system.?, ctx.alloc, ctx.args, ctx.init.environ_map, ctx.program_name);
}

fn cmdLs(ctx: *const CmdContext) !void {
    try build_cmd.ls(ctx.io, ctx.dir.?, ctx.system.?, ctx.alloc, ctx.args, ctx.init.environ_map);
}

fn cmdCat(ctx: *const CmdContext) !void {
    try build_cmd.cat(ctx.io, ctx.dir.?, ctx.system.?, ctx.alloc, ctx.args, ctx.init.environ_map);
}

fn cmdExport(ctx: *const CmdContext) !void {
    try build_cmd.exportFiles(ctx.io, ctx.dir.?, ctx.system.?, ctx.alloc, ctx.args, ctx.init.environ_map, ctx.program_name);
}

fn cmdServeHttp(ctx: *const CmdContext) !void {
    try build_cmd.serveHttp(ctx.io, ctx.dir.?, ctx.system.?, ctx.alloc, ctx.args, ctx.init.environ_map, ctx.program_name);
}

fn cmdRun(ctx: *const CmdContext) !void {
    const opts = parseRunArgs(ctx.args) catch |err| {
        try printRunUsage(ctx.io, ctx.program_name, err);
        std.process.exit(2);
    };
    var ws = try build_cmd.openWorkspace(ctx.io, ctx.dir.?, ctx.system.?);
    defer ws.deinit(ctx.io, ctx.system.?.alloc);
    try run_cmd.run(ctx.io, ctx.system.?, ws.source(), opts.path, opts.net);
    // A ^C while the container ran kills it and unwinds here; report the
    // interrupted status instead of success.
    if (interrupted.load(.seq_cst)) std.process.exit(130);
}

fn cmdRunUrl(ctx: *const CmdContext) !void {
    if (ctx.args.len != 1) {
        var eb: [256]u8 = undefined;
        var ew = std.Io.File.Writer.init(.stderr(), ctx.io, &eb);
        ew.interface.print("usage: {s} run <url>\n", .{ctx.program_name}) catch {};
        ew.interface.flush() catch {};
        std.process.exit(2);
    }
    const io = ctx.io;
    var stdin_buf: [4096]u8 = undefined;
    var stdin_reader = std.Io.File.Reader.init(.stdin(), io, &stdin_buf);
    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buf);
    var stderr_buf: [4096]u8 = undefined;
    var stderr_writer = std.Io.File.Writer.init(.stderr(), io, &stderr_buf);
    const stdio = run_cmd.Stdio{
        .stdin = &stdin_reader.interface,
        .stdout = &stdout_writer.interface,
        .stderr = &stderr_writer.interface,
    };
    const result = run_cmd.runUrl(ctx.system.?, ctx.args[0], stdio) catch |err| {
        stderr_writer.interface.print("want run: {s}\n", .{@errorName(err)}) catch {};
        stderr_writer.interface.flush() catch {};
        std.process.exit(1);
    };
    const store = ctx.system.?.store.rw().ro();
    run_cmd.reportResult(io, ctx.alloc, store, &stderr_writer.interface, result) catch {};
    stdout_writer.interface.flush() catch {};
    stderr_writer.interface.flush() catch {};
    switch (result) {
        .ok => {},
        .err => std.process.exit(1),
    }
}

fn cmdPull(ctx: *const CmdContext) !void {
    if (ctx.args.len != 1) {
        var eb: [256]u8 = undefined;
        var ew = std.Io.File.Writer.init(.stderr(), ctx.io, &eb);
        ew.interface.print("usage: {s} pull <url>\n", .{ctx.program_name}) catch {};
        ew.interface.flush() catch {};
        std.process.exit(2);
    }
    _ = publish.pull(ctx.io, ctx.alloc, ctx.system.?.store.rw().wo(), ctx.args[0]) catch |err| {
        var eb: [512]u8 = undefined;
        var ew = std.Io.File.Writer.init(.stderr(), ctx.io, &eb);
        ew.interface.print("want pull: {s}\n", .{@errorName(err)}) catch {};
        ew.interface.flush() catch {};
        std.process.exit(1);
    };
}

fn cmdSp(ctx: *const CmdContext) !void {
    if (ctx.args.len < 1) return error.MissingArgument;
    try spore_cmd.main(ctx.io, ctx.system.?, ctx.args);
}

fn cmdFmt(ctx: *const CmdContext) !void {
    const out = try fmt_cmd.run(ctx.io, ctx.alloc, ctx.args, .all, ".");
    if (out.parse_errors or (out.changed and !out.write)) std.process.exit(1);
}

/// runCommand is the CLI body, running as one runtime task so every io handle
/// it creates (reporter loops, build workers, job tasks) can await within
/// the runtime. It owns nothing the main thread needs after the join.
fn runCommand(rt: *zio.Runtime, init: std.process.Init, alloc: std.mem.Allocator, log_setting: LogLevelSetting) !void {
    const io = rt.io();

    // Report an unrecognized WANT_LOG_LEVEL directly (not through std.log, so
    // it is visible even though the fallback level is errors only).
    if (log_setting.bad) |bad| {
        var stderr_buffer: [256]u8 = undefined;
        var stderr_writer: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
        const w = &stderr_writer.interface;
        w.print("want: unknown WANT_LOG_LEVEL '{s}'; expected error, warn, info, or debug (using error)\n", .{bad}) catch {};
        w.flush() catch {};
    }

    const args = try init.minimal.args.toSlice(alloc);
    defer alloc.free(args);

    const program_name = if (args.len > 0) args[0] else "want";
    if (args.len < 2) {
        try printHelp(io, program_name);
        return;
    }

    // The state store (blob cache, job dirs, LMDB task cache) lives under
    // WANT_STATE_DIR, defaulting to $HOME/.want. Point it at a roomier
    // filesystem when the default is too small (the worktree snapshot and
    // container materializations can be large).
    var state_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const state_path = try config.resolveStatePath(init.environ_map, &state_path_buf);

    // The config directory lives under WANT_CONFIG_DIR, defaulting to
    // $HOME/.config/want; `want config` reports both paths.
    var config_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = try config.resolveConfigPath(init.environ_map, &config_path_buf);

    // Index Cmds by name (with the -h/--help aliases) and dispatch. An
    // unknown command falls back to the full help text.
    var index = try buildCommandIndex(alloc);
    defer index.deinit();
    const cmd = index.get(args[1]) orelse {
        try printHelp(io, program_name);
        return error.UnknownCommand;
    };

    var ctx = CmdContext{
        .io = io,
        .alloc = alloc,
        .init = init,
        .program_name = program_name,
        .args = args[2..],
        .state_path = state_path,
        .config_path = config_path,
    };

    // help/config/init/create do not need a workspace, state directory, or
    // build system.
    if (!cmd.needs_system) {
        try cmd.run(&ctx);
        return;
    }

    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    ctx.dir = dir;

    try std.Io.Dir.cwd().createDirPath(io, state_path);
    var state_dir = try std.Io.Dir.openDirAbsolute(io, state_path, .{ .iterate = true });
    defer state_dir.close(io);

    // The root job's ceiling comes from the config's `.budget`, or the 75%
    // default when it is unset (a missing config directory included). A config
    // package that fails to compile was already reported by loadPackage; exit
    // non-zero without an error trace.
    const budget = config.resolveBudget(io, alloc, config_path) catch |err| switch (err) {
        error.CompileFailed => std.process.exit(1),
        else => return err,
    };
    var system = try sys.System.init(alloc, io, rt, state_dir, try exec.Executor.create(io, alloc), .{ .budget = budget });
    defer system.deinit();
    try cache_ports.registerStdlibCachePorts(&system);
    ctx.system = &system;

    // Ctrl-C: a zio signal watcher cancels the running build's root jobs, so
    // one ^C takes the whole job tree down. The watcher is an ordinary task;
    // the OS handler zio installs only wakes it (see signalWatcher).
    var sigint = try zio.Signal.init(.interrupt);
    defer sigint.deinit();
    var sigterm = try zio.Signal.init(.terminate);
    defer sigterm.deinit();
    var watcher = try rt.spawn(signalWatcher, .{ io, &system, &sigint, &sigterm });
    defer watcher.cancel();

    try cmd.run(&ctx);
}

const RunOptions = struct {
    path: []const u8,
    net: ?run_cmd.NetSpec = null,
};

/// parseRunArgs parses `host-run`'s arguments: `[--net <name>:<backend>] <path>`,
/// where backend is one of internet, private, or stdout. The flag may appear
/// before or after the program path; `--net=<name>:<backend>` is also accepted.
fn parseRunArgs(args: []const [:0]const u8) !RunOptions {
    var opts = RunOptions{ .path = "" };
    var have_path = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--net")) {
            i += 1;
            if (i >= args.len) return error.MissingNetValue;
            opts.net = try parseNetSpec(args[i]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--net=")) {
            opts.net = try parseNetSpec(arg["--net=".len..]);
            continue;
        }
        if (arg.len > 1 and arg[0] == '-') return error.UnknownFlag;
        if (have_path) return error.TooManyArguments;
        opts.path = arg;
        have_path = true;
    }
    if (!have_path) return error.MissingArgument;
    return opts;
}

/// parseNetSpec parses `<name>:<backend>`, where backend is one of internet,
/// private, stdout, or loopback. The name is required (an explicit interface
/// name keeps the container's `ip link` output predictable); `loopback` is a
/// special case that may omit it and implies the name "lo".
fn parseNetSpec(s: []const u8) !run_cmd.NetSpec {
    if (std.mem.eql(u8, s, "loopback")) return .{ .name = "lo", .backend = .loopback };
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return error.NetMissingName;
    const name = s[0..colon];
    if (name.len == 0) return error.NetMissingName;
    if (name.len >= std.os.linux.IFNAMESIZE) return error.InterfaceNameTooLong;
    const backend = try parseNetBackend(s[colon + 1 ..]);
    if (backend == .loopback and !std.mem.eql(u8, name, "lo")) return error.LoopbackNameMismatch;
    return .{ .name = name, .backend = backend };
}

fn parseNetBackend(s: []const u8) !run_cmd.NetBackend {
    if (std.mem.eql(u8, s, "internet")) return .internet;
    if (std.mem.eql(u8, s, "private")) return .private;
    if (std.mem.eql(u8, s, "stdout") or std.mem.eql(u8, s, "log")) return .stdout;
    if (std.mem.eql(u8, s, "loopback")) return .loopback;
    return error.UnknownNetBackend;
}

/// parseCreatePath validates `create`'s single path argument: exactly one
/// non-empty argument is required.
fn parseCreatePath(args: []const [:0]const u8) ![]const u8 {
    if (args.len == 0) return error.MissingArgument;
    if (args.len > 1) return error.TooManyArguments;
    if (args[0].len == 0) return error.EmptyPath;
    return args[0];
}

/// printCreateUsage reports a `create` argument or template error with usage
/// and an example.
fn printCreateUsage(io: std.Io, program_name: []const u8, err: anyerror) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.init(.stderr(), io, &buf);
    const w = &fw.interface;
    const reason = switch (err) {
        error.MissingArgument => "want create needs a path",
        error.TooManyArguments => "too many arguments",
        error.EmptyPath => "path cannot be empty",
        error.UnknownExtension => "path must end in .want or .wants",
        else => "invalid arguments",
    };
    try w.print("error: {s}\n\n", .{reason});
    try w.print("usage: {s} create <path>\n", .{program_name});
    try w.print("example: {s} create hello_world.want\n", .{program_name});
    try fw.interface.flush();
}

/// printRunUsage reports a `host-run` argument error with usage and an example.
fn printRunUsage(io: std.Io, program_name: []const u8, err: anyerror) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.init(.stderr(), io, &buf);
    const w = &fw.interface;
    const reason = switch (err) {
        error.MissingArgument => "want host-run needs a program path",
        error.MissingNetValue => "--net needs a value: <name>:<backend>",
        error.NetMissingName => "--net needs an interface name before the backend",
        error.InterfaceNameTooLong => "--net interface name is too long (max 15 bytes)",
        error.LoopbackNameMismatch => "--net loopback interface must be named \"lo\"",
        error.UnknownNetBackend => "unknown network backend",
        error.UnknownFlag => "unknown flag",
        error.TooManyArguments => "too many arguments",
        else => "invalid arguments",
    };
    try w.print("error: {s}\n\n", .{reason});
    try w.print("usage: {s} host-run [--net [<name>:]<internet|private|stdout|loopback>] <path>\n", .{program_name});
    try w.print("example: {s} host-run --net eth0:stdout build/net-demo.sp\n", .{program_name});
    try fw.interface.flush();
}

fn printHelp(io: std.Io, program_name: []const u8) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;

    try stdout_writer.print("Usage: {s} <command>\n\n", .{program_name});
    try stdout_writer.writeAll("Commands:\n");
    for (Cmds) |cmd| {
        try stdout_writer.print("  {s}  {s}\n", .{ cmd.usage, cmd.help });
        for (cmd.flags) |flag| {
            if (flag.value) |value| {
                try stdout_writer.print("    {s} {s}  {s}\n", .{ flag.name, value, flag.help });
            } else {
                try stdout_writer.print("    {s}  {s}\n", .{ flag.name, flag.help });
            }
        }
        for (cmd.examples) |example| {
            try stdout_writer.print("    example: {s} {s}\n", .{ program_name, example });
        }
    }
    try stdout_writer.flush();
}

test "parseLogLevel defaults to errors and accepts level names" {
    const Case = struct {
        value: ?[]const u8,
        level: std.log.Level,
        bad: bool,
    };
    const cases = [_]Case{
        .{ .value = null, .level = .err, .bad = false },
        .{ .value = "error", .level = .err, .bad = false },
        .{ .value = "ERR", .level = .err, .bad = false },
        .{ .value = "warn", .level = .warn, .bad = false },
        .{ .value = "Warning", .level = .warn, .bad = false },
        .{ .value = "info", .level = .info, .bad = false },
        .{ .value = "debug", .level = .debug, .bad = false },
        // Anything else is errors-only, and flagged so main can report it.
        .{ .value = "", .level = .err, .bad = true },
        .{ .value = "trace", .level = .err, .bad = true },
    };

    for (cases) |case| {
        const got = parseLogLevel(case.value);
        try std.testing.expectEqual(case.level, got.level);
        try std.testing.expectEqual(case.bad, got.bad != null);
    }
}

test "log filtering honors the runtime level" {
    const prev = log_level;
    defer log_level = prev;

    log_level = .err;
    try std.testing.expect(logEnabled(.err));
    try std.testing.expect(!logEnabled(.warn));
    try std.testing.expect(!logEnabled(.info));
    try std.testing.expect(!logEnabled(.debug));

    log_level = .info;
    try std.testing.expect(logEnabled(.warn));
    try std.testing.expect(logEnabled(.info));
    try std.testing.expect(!logEnabled(.debug));

    log_level = .debug;
    try std.testing.expect(logEnabled(.debug));
}

test "assembleCtx interns the well-known run-context ports" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    // The assembled ports borrow these interfaces; the test frame keeps them
    // alive. They back onto /dev/null and the test's tmp dir, never the real
    // process stdio: a port that borrowed fd 0/1/2 would let a write land in
    // the test runner's protocol stream (see DEV.md).
    var stdin_file = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{});
    defer stdin_file.close(std.testing.io);
    var stdin_buf: [64]u8 = undefined;
    var stdin_reader = std.Io.File.Reader.init(stdin_file, std.testing.io, &stdin_buf);
    var stdout_file = try tmp.dir.createFile(std.testing.io, "port-stdout.txt", .{});
    defer stdout_file.close(std.testing.io);
    var stdout_buf: [64]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(stdout_file, std.testing.io, &stdout_buf);
    var stderr_file = try tmp.dir.createFile(std.testing.io, "port-stderr.txt", .{});
    defer stderr_file.close(std.testing.io);
    var stderr_buf: [64]u8 = undefined;
    var stderr_writer = std.Io.File.Writer.init(stderr_file, std.testing.io, &stderr_buf);
    const ns = try run_cmd.assembleCtx(std.testing.io, &system, rw.wo(), null, .{
        .stdin = &stdin_reader.interface,
        .stdout = &stdout_writer.interface,
        .stderr = &stderr_writer.interface,
    });

    const entries = try myccanon.nsList(std.testing.io, rw.ro(), alloc, ns);
    defer alloc.free(entries);

    try std.testing.expectEqual(@as(usize, 6), entries.len);

    const exp = [_]struct { key: []const u8, tag: std.meta.Tag(sys.Capability) }{
        .{ .key = "sys", .tag = .sys },
        .{ .key = "stdin", .tag = .bytes_in },
        .{ .key = "stdout", .tag = .bytes_out },
        .{ .key = "stderr", .tag = .bytes_out },
        .{ .key = "cwd", .tag = .fs },
        .{ .key = "devnull", .tag = .fs },
    };

    var tokens = std.AutoHashMap(u256, void).init(alloc);
    defer tokens.deinit();
    for (entries, 0..) |e, i| {
        var key_buf: [32]u8 = undefined;
        const key_len = try myc.readString(std.testing.io, rw.ro(), e.key, &key_buf);
        try std.testing.expectEqualStrings(exp[i].key, key_buf[0..key_len]);

        var port = myc.Port(void, void){ .token = 0 };
        if (std.mem.eql(u8, exp[i].key, "sys")) {
            // The sys entry carries the canonical (Port JobReq JobResp)
            // descriptor, so it does not unwrap as Port(void, void). Read its
            // token directly; the descriptor's own match is exercised by the
            // spore jobPort tests.
            var buf: [32]u8 = undefined;
            const n = try rw.ro().get(std.testing.io, e.value.ref.cid, &buf);
            try std.testing.expectEqual(@as(usize, 32), n);
            @memcpy(std.mem.asBytes(&port.token), &buf);
        } else {
            port = try zigcelium.unwrapAnyValue(myc.Port(void, void), std.testing.io, alloc, rw.ro(), e.value);
        }
        const got = system.get_port(port) orelse return error.UnknownPort;
        try std.testing.expect(std.meta.activeTag(got) == exp[i].tag);

        // The sys port is the canonical token 0; every token is unique.
        if (exp[i].tag == .sys) {
            try std.testing.expectEqual(@as(u256, 0), port.token);
        } else {
            try std.testing.expect(port.token != 0);
        }
        try std.testing.expect(tokens.get(port.token) == null);
        try tokens.put(port.token, {});

        // The cwd port holds the test's working directory open and writable;
        // devnull is an open file.
        if (exp[i].tag == .fs) {
            try std.testing.expect(got.fs.flags.allow_write);
            if (std.mem.eql(u8, exp[i].key, "cwd")) try std.testing.expect(got.fs.flags.is_dir);
            if (std.mem.eql(u8, exp[i].key, "devnull")) try std.testing.expect(!got.fs.flags.is_dir);
        }
    }
}

test "secrets.parseSpec splits name and path at the first colon" {
    const spec = try secrets_cmd.parseSpec("cloudflare:/a:b/c.sp", true);
    try std.testing.expectEqualStrings("cloudflare", spec.name);
    try std.testing.expectEqualStrings("/a:b/c.sp", spec.path);
    try std.testing.expect(spec.map);
    try std.testing.expect(!spec.config);

    // A leading '@' makes the path a config secret, not a host path. The
    // loader appends `.sp`; it is not part of the `@` name here.
    const at = try secrets_cmd.parseSpec("cloudflare:@map", true);
    try std.testing.expectEqualStrings("cloudflare", at.name);
    try std.testing.expectEqualStrings("map", at.path);
    try std.testing.expect(at.config);
    const raw = try secrets_cmd.parseSpec("TOKEN:@token", false);
    try std.testing.expect(raw.config);
    try std.testing.expect(!raw.map);
    try std.testing.expectError(error.SecretPathEmpty, secrets_cmd.parseSpec("name:@", false));

    try std.testing.expectError(error.SecretSpecMissingColon, secrets_cmd.parseSpec("nocolon", false));
    try std.testing.expectError(error.SecretNameEmpty, secrets_cmd.parseSpec(":path", false));
    try std.testing.expectError(error.SecretPathEmpty, secrets_cmd.parseSpec("name:", false));
}

test "secrets.load reads a raw secret" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "token.txt", .data = "hunter2" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const token_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, "token.txt", &path_buf)];

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const spec = secrets_cmd.Spec{ .name = "TOKEN", .path = token_path, .map = false };
    const port = try secrets_cmd.load(&system, alloc, spec, "");
    defer system.drop_port(port);

    const cap = system.get_port(port).?;
    try std.testing.expectEqualStrings("hunter2", cap.secret);
}

test "secrets.load compiles a spore map" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "cloudflare.sp", .data =
        \\.CLOUDFLARE_API_TOKEN = "token-value"
        \\.CLOUDFLARE_ACCOUNT_ID = "acct-value"
        \\
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const map_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, "cloudflare.sp", &path_buf)];

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const spec = secrets_cmd.Spec{ .name = "cloudflare", .path = map_path, .map = true };
    const port = try secrets_cmd.load(&system, alloc, spec, "");
    defer system.drop_port(port);

    const cap = system.get_port(port).?;
    try std.testing.expectEqualStrings("token-value", cap.secrets.get("CLOUDFLARE_API_TOKEN").?);
    try std.testing.expectEqualStrings("acct-value", cap.secrets.get("CLOUDFLARE_ACCOUNT_ID").?);
}

test "secrets.load resolves @ paths in the config secret directory" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // The config directory holds the secrets `@` paths name.
    var cfg = std.testing.tmpDir(.{ .iterate = true });
    defer cfg.cleanup();
    try cfg.dir.createDirPath(io, "secret");
    try cfg.dir.writeFile(io, .{ .sub_path = "secret/token.sp", .data = "hunter2" });
    try cfg.dir.writeFile(io, .{ .sub_path = "secret/map.sp", .data =
        \\.CLOUDFLARE_API_TOKEN = "token-value"
        \\
    });
    var config_buf: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = config_buf[0..try std.Io.Dir.realPath(cfg.dir, io, &config_buf)];

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const raw_spec = secrets_cmd.Spec{ .name = "TOKEN", .path = "token", .map = false, .config = true };
    const raw_port = try secrets_cmd.load(&system, alloc, raw_spec, config_path);
    defer system.drop_port(raw_port);
    const map_spec = secrets_cmd.Spec{ .name = "cloudflare", .path = "map", .map = true, .config = true };
    const map_port = try secrets_cmd.load(&system, alloc, map_spec, config_path);
    defer system.drop_port(map_port);

    try std.testing.expectEqualStrings("hunter2", system.get_port(raw_port).?.secret);
    try std.testing.expectEqualStrings("token-value", system.get_port(map_port).?.secrets.get("CLOUDFLARE_API_TOKEN").?);
}

// A test artifact only covers its root file plus the files its tests reach, so
// pull in the command modules explicitly: their test blocks (build, fmt, init)
// would otherwise be skipped silently.
test {
    _ = @import("build.zig");
    _ = @import("jsonout.zig");
    _ = @import("sqliteout.zig");
    _ = @import("fmt.zig");
    _ = @import("init.zig");
    _ = @import("create.zig");
    _ = @import("run.zig");
    _ = @import("secrets.zig");
    _ = @import("serve_http.zig");
    _ = @import("spore.zig");
    _ = @import("config.zig");
    _ = @import("jobs.zig");
    _ = @import("logs.zig");
    _ = @import("joblogs.zig");
    _ = @import("purge.zig");
    _ = @import("prune.zig");
}
