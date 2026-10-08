const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");
const git = @import("git");
const spore_cmd = @import("spore.zig");
const fmt_cmd = @import("fmt.zig");
const init_cmd = @import("init.zig");
const run_cmd = @import("run.zig");
const secrets_cmd = @import("secrets.zig");
const want = @import("want");
const pipeline = @import("pipeline");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");
const tui = @import("tui");

const exec_linux = exec.linux;

/// interrupted tracks whether the user has signalled the process while a
/// container was active (the handler killed it; the command unwinds and the
/// CLI exits with the interrupted status).
var interrupted = std.atomic.Value(bool).init(false);

/// active_reporter is the live tty job-tree renderer, when one is running. The
/// logger and the signal handler consult it; it is null whenever no build is
/// being rendered on a tty.
var active_reporter: std.atomic.Value(?*tui.Reporter) = .init(null);

/// import_lines counts the import progress lines written to a tty by
/// startImport/finishImport. A successful build erases the live job tree and
/// then erases these lines too, so the terminal ends as clean as it started.
var import_lines: usize = 0;

/// log_level is the runtime log filter, configured by WANT_LOG_LEVEL. It
/// defaults to errors only: normal builds stay quiet (the tty job tree carries
/// progress), and `WANT_LOG_LEVEL=info`/`debug` restores the chattier output.
/// It is written once in main before any thread exists and read-only after.
var log_level: std.log.Level = .err;

/// program_io and program_start are shared with timedLogFn, which has no io
/// parameter of its own: main sets them (before anything logs) so every
/// std.log line can be stamped with the seconds elapsed since startup. They
/// are written once before any threads spawn and read-only afterwards.
var program_io: std.Io = undefined;
var program_start: std.Io.Timestamp = undefined;

pub const std_options: std.Options = .{
    .logFn = timedLogFn,
    // Compile in every level so WANT_LOG_LEVEL can raise verbosity at runtime
    // in release builds too (their default ceiling is only .info); timedLogFn
    // applies the runtime filter.
    .log_level = .debug,
};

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
    const reporter = active_reporter.load(.acquire);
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

/// cliSignalHandler implements Ctrl-C for the CLI: if a container is running,
/// kill it (the executor's blocking wait then returns and the command
/// unwinds); otherwise erase any live job-tree region and exit directly. Only
/// swap/kill and an async-signal-safe erase happen here.
fn cliSignalHandler(sig: std.posix.SIG) callconv(.c) void {
    const reporter = active_reporter.load(.seq_cst);
    if (reporter) |r| r.eraseForSignal();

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

    // WANT_LOG_LEVEL selects the CLI's log verbosity (default: errors only).
    // Parse it before any thread exists; timedLogFn reads the global.
    const log_setting = parseLogLevel(init.environ_map.get("WANT_LOG_LEVEL"));
    log_level = log_setting.level;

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
    threaded = std.Io.Threaded.init(init.gpa, .{ .async_limit = .limited(64) });
    defer threaded.deinit();
    const io = threaded.io();

    // Stamp the clock before anything logs, so log lines carry the seconds
    // since program start (see timedLogFn).
    program_io = io;
    program_start = std.Io.Timestamp.now(io, .awake);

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
    const command = args[1];

    if (std.mem.eql(u8, command, "help") or
        std.mem.eql(u8, command, "-h") or
        std.mem.eql(u8, command, "--help"))
    {
        try printHelp(io, program_name);
        return;
    }

    // The state store (blob cache, job dirs, LMDB task cache) lives under
    // WANT_STATE_DIR, defaulting to $HOME/.want. Point it at a roomier
    // filesystem when the default is too small (the worktree snapshot and
    // container materializations can be large).
    var state_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const state_path = try resolveStatePath(init.environ_map, &state_path_buf);

    if (std.mem.eql(u8, command, "config")) {
        try printConfig(io, state_path);
        return;
    }

    if (std.mem.eql(u8, command, "init")) {
        init_cmd.run(io, std.Io.Dir.cwd()) catch |err| switch (err) {
            error.AlreadyAModule => {
                std.log.err("init: a WANT file already exists; this directory is already a module", .{});
                std.process.exit(1);
            },
            else => return err,
        };
        return;
    }

    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);

    try std.Io.Dir.cwd().createDirPath(io, state_path);
    var state_dir = try std.Io.Dir.openDirAbsolute(io, state_path, .{ .iterate = true });
    defer state_dir.close(io);

    var system = try sys.System.init(alloc, io, state_dir, try exec.Executor.create(io, alloc), .{ .limits = try sys.systemLimit() });
    defer system.deinit();

    // Host data a command produces (unwrapped build outputs and query trees)
    // lives in one arena, released when the command returns. The build's own
    // state is already store-backed or job-scoped; this is just the copies
    // this process reads back out.
    var cmd_arena = std.heap.ArenaAllocator.init(alloc);
    defer cmd_arena.deinit();
    const aalloc = cmd_arena.allocator();

    // Ctrl-C: kill the active container (if any) and unwind; without a
    // container the signal exits directly from the handler.
    const sig_act: std.posix.Sigaction = .{
        .handler = .{ .handler = cliSignalHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &sig_act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &sig_act, null);

    if (std.mem.eql(u8, command, "build-git")) {
        const tty_opts = ttyOptions(io, init.environ_map, args[2..]);
        const bargs = parseBuildArgs(aalloc, args[2..]) catch |err| {
            try printBuildUsage(io, program_name, err);
            std.process.exit(2);
        };
        const positionals = bargs.positionals;
        const ref: []const u8 = if (positionals.len > 0) positionals[0] else "HEAD";
        const rest: []const []const u8 = if (positionals.len > 0) positionals[1..] else positionals;
        const query = try parseQuery(aalloc, rest);
        const named = loadSecrets(&system, aalloc, bargs.publish, bargs.secret_specs);
        defer secrets_cmd.unload(&system, named);
        try buildGit(io, aalloc, dir, &system, ref, query, bargs.publish, named, tty_opts);
        return;
    }

    if (std.mem.eql(u8, command, "build")) {
        const tty_opts = ttyOptions(io, init.environ_map, args[2..]);
        const bargs = parseBuildArgs(aalloc, args[2..]) catch |err| {
            try printBuildUsage(io, program_name, err);
            std.process.exit(2);
        };
        const query = try parseQuery(aalloc, bargs.positionals);
        var ws = try openWorkspace(io, &system);
        defer ws.deinit(system.alloc);
        const named = loadSecrets(&system, aalloc, bargs.publish, bargs.secret_specs);
        defer secrets_cmd.unload(&system, named);
        var out = try runBuild(&system, aalloc, ws.source(), query, bargs.publish, named, tty_opts, null);
        out.modcfg.deinit(aalloc);
        return;
    }

    if (std.mem.eql(u8, command, "ls")) {
        const tty_opts = ttyOptions(io, init.environ_map, args[2..]);
        const out = try buildForQuery(io, aalloc, &system, tty_opts);
        try want.listOutput(&system, out, commandArg(args[2..]) orelse "");
        return;
    }

    if (std.mem.eql(u8, command, "cat")) {
        const tty_opts = ttyOptions(io, init.environ_map, args[2..]);
        const path = commandArg(args[2..]) orelse return error.MissingArgument;
        const out = try buildForQuery(io, aalloc, &system, tty_opts);
        want.catOutput(&system, out, path) catch |err| {
            std.log.err("cat: no output file '{s}' ({s})", .{ path, @errorName(err) });
            std.process.exit(1);
        };
        return;
    }

    if (std.mem.eql(u8, command, "run")) {
        const opts = parseRunArgs(args[2..]) catch |err| {
            try printRunUsage(io, program_name, err);
            std.process.exit(2);
        };
        var ws = try openWorkspace(io, &system);
        defer ws.deinit(system.alloc);
        try run_cmd.run(io, &system, ws.source(), opts.path, opts.net);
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

/// Workspace owns a mounted worktree for one CLI invocation (the CLI is
/// single-shot). It exposes the source snapshot `want` builds from without
/// `want` needing to know about the pipeline module.
const Workspace = struct {
    wt: *pipeline.WorkTree,
    snap: pipeline.Handle,

    fn deinit(self: *Workspace, alloc: std.mem.Allocator) void {
        self.snap.deinit();
        self.wt.destroy(alloc);
    }

    fn source(self: Workspace) run_cmd.Source {
        return .{
            .ro = self.snap.ro,
            .segment = self.snap.segment(),
        };
    }
};

/// openWorkspace mounts the current working directory as a worktree and takes
/// a snapshot of it. The host-tree import is reported on stderr: it runs
/// before any job tree exists (and off a tty there is no tree at all), so the
/// wait would otherwise be silent.
fn openWorkspace(io: std.Io, bsys: *sys.System) !Workspace {
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    const import_started = startImport(io);
    const wt = try pipeline.WorkTree.createOn(bsys, dir);
    finishImport(io, import_started);
    errdefer wt.destroy(bsys.alloc);
    var snap = try wt.view(io, null);
    errdefer snap.deinit();
    return .{ .wt = wt, .snap = snap };
}

/// startImport writes the import start marker to stderr and returns the
/// timestamp the import is measured from.
fn startImport(io: std.Io) std.Io.Timestamp {
    importLine(io, "starting import...\n", .{});
    return std.Io.Timestamp.now(io, .awake);
}

/// finishImport writes how long the import took, using the seconds with
/// millisecond precision (`1.234s`) the job tree's left margin shows for a
/// completed job.
fn finishImport(io: std.Io, started: std.Io.Timestamp) void {
    const elapsed_ms: u64 = @intCast(@max(0, started.untilNow(io, .awake).toMilliseconds()));
    var buf: [24]u8 = undefined;
    importLine(io, "imported in {s}s\n", .{formatImportMs(&buf, elapsed_ms)});
}

/// formatImportMs renders an import duration's seconds and milliseconds
/// (`1.234`, `0.041`); the caller appends the `s` suffix.
fn formatImportMs(buf: []u8, ms: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{d}.{d:0>3}", .{ ms / std.time.ms_per_s, ms % std.time.ms_per_s }) catch "?";
}

/// importLine writes one import progress line to stderr. Best-effort: a write
/// failure must not fail the command the line is reporting on. Lines written
/// to a tty are counted so a successful build can erase them (see
/// eraseImportLines). The writer streams (rather than positional writes at
/// offset 0) so each line appends when stderr is a regular file.
fn importLine(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [64]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(.stderr(), io, &buf);
    fw.interface.print(fmt, args) catch {};
    fw.interface.flush() catch {};
    if (std.Io.File.stderr().isTty(io) catch false) import_lines += 1;
}

/// eraseImportLines clears the import progress lines from the terminal after
/// the live job tree has been erased (a successful build), leaving the
/// terminal as if the command had not run. Redirected stderr never counted any
/// lines, so nothing is erased there.
fn eraseImportLines(io: std.Io) void {
    if (import_lines == 0) return;
    var buf: [32]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(.stderr(), io, &buf);
    fw.interface.print("\x1b[{d}A\x1b[0J", .{import_lines}) catch {};
    fw.interface.flush() catch {};
    import_lines = 0;
}

/// TtyOpts is the per-command decision on whether (and how) to render the
/// live job tree: stdout must be a tty, the terminal must not be dumb, and
/// `--no-tty` must be absent. Colors additionally require NO_COLOR to be
/// unset.
const TtyOpts = struct {
    enabled: bool,
    color: bool,
};

/// ttyOptions decides whether a command should render the live job tree.
fn ttyOptions(io: std.Io, environ_map: anytype, args: []const [:0]const u8) TtyOpts {
    if (hasFlag(args, "--no-tty")) return .{ .enabled = false, .color = false };
    if (environ_map.get("TERM")) |term| {
        if (std.mem.eql(u8, term, "dumb")) return .{ .enabled = false, .color = false };
    }
    const is_tty = std.Io.File.stdout().isTty(io) catch false;
    const no_color = if (environ_map.get("NO_COLOR")) |v| v.len > 0 else false;
    return .{ .enabled = is_tty, .color = is_tty and !no_color };
}

fn hasFlag(args: []const [:0]const u8, flag: []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, flag)) return true;
    }
    return false;
}

/// commandArg returns the first command argument that is not the `--no-tty`
/// flag, so `ls`/`cat` keep their positional path and `build-git` its ref.
fn commandArg(args: []const [:0]const u8) ?[]const u8 {
    for (args) |arg| {
        if (!std.mem.eql(u8, arg, "--no-tty")) return arg;
    }
    return null;
}

/// BuildArgs is parseBuildArgs's result: `build` and `build-git`'s flags and
/// their positional arguments (build-query patterns; for `build-git`, the
/// first positional is the ref). The slices are owned by the allocator passed
/// to parseBuildArgs.
const BuildArgs = struct {
    publish: bool = false,
    secret_specs: []const secrets_cmd.Spec = &.{},
    positionals: []const []const u8 = &.{},
};

/// parseBuildArgs parses `build`/`build-git`'s arguments: the flags
/// (`--publish`, `--no-tty`, `--secret NAME:PATH`, `--secrets NAME:PATH`) and
/// every other argument as a positional, in order. `--flag=value` is accepted
/// too. Secret flags may be repeated and mixed; a name supplied twice is
/// error.DuplicateSecretName.
fn parseBuildArgs(alloc: std.mem.Allocator, args: []const [:0]const u8) !BuildArgs {
    var out = BuildArgs{};
    var specs = std.array_list.Managed(secrets_cmd.Spec).init(alloc);
    errdefer specs.deinit();
    var positionals = std.array_list.Managed([]const u8).init(alloc);
    errdefer positionals.deinit();

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--publish")) {
            out.publish = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-tty")) continue;
        if (std.mem.eql(u8, arg, "--secret") or std.mem.eql(u8, arg, "--secrets")) {
            const map = std.mem.eql(u8, arg, "--secrets");
            i += 1;
            if (i >= args.len) return error.MissingSecretValue;
            try specs.append(try secrets_cmd.parseSpec(args[i], map));
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--secrets=")) {
            try specs.append(try secrets_cmd.parseSpec(arg["--secrets=".len..], true));
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--secret=")) {
            try specs.append(try secrets_cmd.parseSpec(arg["--secret=".len..], false));
            continue;
        }
        try positionals.append(arg);
    }
    // A name may be supplied once: a WANT grant resolves to one port, so a
    // duplicate would make the attachment ambiguous.
    for (specs.items, 0..) |spec, si| {
        for (specs.items[0..si]) |prior| {
            if (std.mem.eql(u8, prior.name, spec.name)) return error.DuplicateSecretName;
        }
    }
    out.secret_specs = try specs.toOwnedSlice();
    out.positionals = try positionals.toOwnedSlice();
    return out;
}

/// loadSecrets loads the specs for a build: only a publish build consumes
/// secrets, so a plain build warns and ignores them (keeping its build task,
/// and so the whole-build cache key, free of port tokens). A load failure has
/// already been reported by secrets.load; the CLI exits non-zero.
fn loadSecrets(system: *sys.System, alloc: std.mem.Allocator, publish: bool, specs: []const secrets_cmd.Spec) []const secrets_cmd.NamedSecret {
    if (specs.len == 0) return &.{};
    if (!publish) {
        std.log.warn("build: --secret/--secrets are only used with --publish; ignoring", .{});
        return &.{};
    }
    return secrets_cmd.load(system, alloc, specs) catch {
        std.process.exit(1);
    };
}

/// printBuildUsage reports a build/build-git argument error with usage.
fn printBuildUsage(io: std.Io, program_name: []const u8, err: anyerror) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.init(.stderr(), io, &buf);
    const w = &fw.interface;
    const reason = switch (err) {
        error.MissingSecretValue => "--secret/--secrets need a value: NAME:PATH",
        error.SecretSpecMissingColon => "secret flags take NAME:PATH",
        error.SecretNameEmpty => "the secret name before ':' must not be empty",
        error.SecretPathEmpty => "the secret path after ':' must not be empty",
        error.DuplicateSecretName => "a secret name was supplied twice",
        else => "invalid arguments",
    };
    try w.print("error: {s}\n\n", .{reason});
    try w.print("usage: {s} build [path...] [--publish] [--secret NAME:PATH] [--secrets NAME:PATH]\n", .{program_name});
    try w.print("       {s} build-git [ref] [path...] [--publish] [--secret NAME:PATH] [--secrets NAME:PATH]\n", .{program_name});
    try fw.interface.flush();
}

/// parseQuery interprets each positional argument as a PathSet pattern (see
/// PathSet.parse) and returns the OR'd list. No arguments means the default
/// query, `all`. The list and its strings are owned by `alloc`.
fn parseQuery(alloc: std.mem.Allocator, args: []const []const u8) ![]want.PathSet {
    if (args.len == 0) {
        const query = try alloc.alloc(want.PathSet, 1);
        query[0] = .all;
        return query;
    }
    const query = try alloc.alloc(want.PathSet, args.len);
    var done: usize = 0;
    errdefer {
        for (query[0..done]) |*spec| spec.destroy(alloc);
        alloc.free(query);
    }
    for (args, 0..) |arg, i| {
        query[i] = try want.PathSet.parse(alloc, arg);
        done = i + 1;
    }
    return query;
}

/// startReporter starts the live job-tree renderer for the build's root job
/// when tty output is enabled and registers it with the logger and signal
/// handler. Returns null when rendering is disabled or the renderer cannot
/// start.
fn startReporter(bys: *sys.System, root: *sys.Job, started_ms: i128, opts: TtyOpts) ?*tui.Reporter {
    if (!opts.enabled) return null;
    const rep = tui.Reporter.start(bys.alloc, bys.io, bys, root, started_ms, opts.color) catch return null;
    active_reporter.store(rep, .release);
    return rep;
}

/// finishReporter unregisters the reporter (so later log lines cannot disturb
/// a frozen frame) and ends it: erase on success, freeze on failure. Idempotent
/// with deinitReporter.
fn finishReporter(rep: ?*tui.Reporter, status: tui.Finish) void {
    if (rep) |r| {
        active_reporter.store(null, .release);
        r.finish(status);
    }
}

fn deinitReporter(rep: ?*tui.Reporter) void {
    if (rep) |r| r.deinit();
}

/// buildForQuery runs the workspace build and returns its output tree, for the
/// read-only `ls`/`cat` commands. Build failures exit non-zero, matching
/// `want build`. A tty build renders the live job tree on stdout and erases it
/// before the caller writes the query's output. The read-only commands never
/// publish, so sinks do not run.
fn buildForQuery(io: std.Io, alloc: std.mem.Allocator, bys: *sys.System, tty_opts: TtyOpts) !want.wantfs.Segment {
    var ws = try openWorkspace(io, bys);
    defer ws.deinit(bys.alloc);

    const all_query = [_]want.PathSet{.all};
    var out = try runBuild(bys, alloc, ws.source(), &all_query, false, &.{}, tty_opts, null);
    defer out.modcfg.deinit(alloc);
    // A query sees the whole built module: the original files overlaid with
    // the files the build produced (the two are disjoint).
    return want.wantfs.merge(io, alloc, bys.fsstore.rw(), &.{ out.srcfs, out.outfs });
}

/// isBuildFailure reports whether `err` is one of the build failures the
/// builder has already reported (a "not a module" error with compile
/// diagnostics, the plan op's Failure value, per-violation plan errors, a
/// failed/ambiguous build, or a publish build missing a declared secret). The
/// CLI exits non-zero without printing again.
fn isBuildFailure(err: anyerror) bool {
    return err == error.NotAModule or err == error.InvalidModuleConfig or
        err == error.PlanFailed or err == error.InvalidPlan or
        err == error.BuildFailed or err == error.DuplicateOutput or
        err == error.MissingSecrets;
}

const want_exec = exec.want_exec;

/// runBuild spawns the workspace build for `source` as a root want.build job,
/// renders the live job tree while it runs, and returns the build's Output.
/// `query` selects the targets to build (empty selects the whole plan);
/// `publish` makes the build run the plan's sinks once it is green; `secrets`
/// are the named secret ports a publish build may grant to the files a WANT
/// `.secrets` grant matches; `metadata` is the build's metadata namespace
/// (null for a workspace build's empty namespace; `build-git` passes the
/// source revision's GitInfo). Build failures the builder has already reported
/// exit non-zero with the frozen tree left on screen; any other error
/// propagates to the caller. Outputs stay in the store; nothing is
/// materialized on disk.
fn runBuild(system: *sys.System, alloc: std.mem.Allocator, source: run_cmd.Source, query: []const want.PathSet, publish: bool, secrets: []const secrets_cmd.NamedSecret, tty_opts: TtyOpts, metadata: ?myccanon.NS) !want.Output {
    const io = system.io;
    const rw = system.fsstore.rw();
    const started_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();

    const md = metadata orelse try myccanon.makeNS(io, rw.wo(), &.{});
    const spawned = try want_exec.spawnBuild(io, system, rw.ro(), rw.wo(), source.segment, query, publish, secrets, md);
    const job = spawned[1];

    const rep = startReporter(system, job, started_ms, tty_opts);
    defer deinitReporter(rep);

    const res = job.await() catch |err| {
        finishReporter(rep, .failed);
        printFailedLogs(system, job);
        if (isBuildFailure(err)) std.process.exit(1);
        return err;
    };
    switch (res) {
        .ok => |ok| {
            finishReporter(rep, .ok);
            // The job tree is erased on success; its import lines sit directly
            // above the erased region, so take them with it.
            if (rep != null) eraseImportLines(io);
            return try system.unwrapAnyValue(want.Output, io, alloc, ok.value);
        },
        .err => |val| {
            finishReporter(rep, .failed);
            printFailedLogs(system, job);
            logJobFailure(system, val);
            std.process.exit(1);
        },
    }
}

/// logJobFailure logs a failed build's err payload: its marshalled Failure
/// (a plain struct of three strings) when it unwraps.
fn logJobFailure(system: *sys.System, val: myc.AnyValue) void {
    const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
    if (exec.task_marshaller.unwrapAnyValue(PlainFailure, system.io, system.alloc, system.fsstore.rw().ro(), val)) |fail| {
        defer system.alloc.free(fail.code);
        defer system.alloc.free(fail.message);
        defer system.alloc.free(fail.trace);
        std.log.err("build failed: {s}: {s}", .{ fail.code, fail.message });
    } else |_| {
        std.log.err("build failed", .{});
    }
}

/// printFailedLogs prints the logs of every failing branch of the build tree
/// rooted at `root`, below the frozen tree. A branch is dumped from its
/// deepest failed job down: the job whose error surfaced (a target's mvm.apply
/// job) usually holds no logs, while the child that ran the failing container
/// does -- and a non-zero container exit is an ok Result, so the logs belong to
/// a job that did not fail itself. Successful branches are not printed, and a
/// job with no logs prints nothing. Best-effort: a log that cannot be read is
/// skipped.
fn printFailedLogs(system: *sys.System, root: *sys.Job) void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), system.io, &stdout_buffer);
    dumpFailedLogs(system.io, system.alloc, root, &stdout_writer.interface) catch {};
    stdout_writer.interface.flush() catch {};
}

/// dumpFailedLogs is printFailedLogs against an explicit writer: it collects
/// each failing branch's deepest failed job and prints that job's subtree logs.
fn dumpFailedLogs(io: std.Io, alloc: std.mem.Allocator, root: *sys.Job, w: *std.Io.Writer) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var origins: std.ArrayListUnmanaged(*sys.Job) = .empty;
    _ = try collectFailureOrigins(io, a, root, &origins);

    for (origins.items) |job| try printSubtreeLogs(io, a, job, w);
}

/// collectFailureOrigins appends every failed job with no failed descendant
/// (the deepest failed job of each failing branch) to `out`, in DFS order, and
/// reports whether `job`'s subtree contains a failure.
fn collectFailureOrigins(io: std.Io, alloc: std.mem.Allocator, job: *sys.Job, out: *std.ArrayListUnmanaged(*sys.Job)) !bool {
    const self_failed = jobFailed(job);

    // Snapshot the children under the lock; the list grows while descendants
    // run, but a failed build is quiescent by the time this walks it.
    job.children_lock.lockUncancelable(io);
    const n = job.children.items.len;
    const kids = try alloc.alloc(*sys.Job, n);
    @memcpy(kids, job.children.items);
    job.children_lock.unlock(io);

    var child_failed = false;
    for (kids) |kid| {
        if (try collectFailureOrigins(io, alloc, kid, out)) child_failed = true;
    }
    if (self_failed and !child_failed) try out.append(alloc, job);
    return self_failed or child_failed;
}

/// printSubtreeLogs prints the log streams of `job` and every descendant that
/// has any; one header per job, one name line per non-empty stream.
fn printSubtreeLogs(io: std.Io, alloc: std.mem.Allocator, job: *sys.Job, w: *std.Io.Writer) !void {
    try printJobLogs(io, alloc, job, w);

    job.children_lock.lockUncancelable(io);
    const n = job.children.items.len;
    const kids = try alloc.alloc(*sys.Job, n);
    @memcpy(kids, job.children.items);
    job.children_lock.unlock(io);

    for (kids) |kid| try printSubtreeLogs(io, alloc, kid, w);
}

/// jobFailed reports whether a job's outcome is a failure: an err Result (a
/// marshalled application error) or a system error that faulted the job.
fn jobFailed(job: *sys.Job) bool {
    const info = job.info();
    return switch (info.state) {
        .spawned, .queued, .running => false,
        .done => |d| {
            const res = d.result catch return true;
            return switch (res) {
                .ok => false,
                .err => true,
            };
        },
    };
}

/// printJobLogs prints a job's non-empty log streams under a header naming the
/// job. The header waits until a stream turns out to have bytes, so a failed
/// job with only empty logs prints nothing. Streams are read positionally in
/// chunks, so an arbitrarily large log costs no memory beyond the chunk.
fn printJobLogs(io: std.Io, alloc: std.mem.Allocator, job: *sys.Job, w: *std.Io.Writer) !void {
    const names = job.logNames(alloc) catch return;
    defer {
        for (names) |name| alloc.free(name);
        alloc.free(names);
    }
    if (names.len == 0) return;

    const info = job.info();
    const short_id: u32 = @truncate(job.fqid.random);
    var header_written = false;

    for (names) |name| {
        // Flush the in-memory writer so the job's last lines are on disk.
        _ = job.flushLog(name);
        const reader = job.openLogReader(name) orelse continue;

        var chunk: [4096]u8 = undefined;
        var offset: u64 = 0;
        var wrote = false;
        var last: u8 = '\n';
        while (true) {
            const got = reader.readPositional(io, &chunk, offset) catch break;
            if (got == 0) break;
            if (!wrote) {
                wrote = true;
                if (!header_written) {
                    header_written = true;
                    try w.print("--- logs for {s} (job {x:0>8}) ---\n", .{ info.opName(), short_id });
                }
                try w.print("{s}:\n", .{name});
            }
            try w.writeAll(chunk[0..got]);
            last = chunk[got - 1];
            offset += got;
        }
        if (wrote and last != '\n') try w.writeByte('\n');
    }
}

const RunOptions = struct {
    path: []const u8,
    net: ?run_cmd.NetSpec = null,
};

/// parseRunArgs parses `run`'s arguments: `[--net <name>:<backend>] <path>`,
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

/// printRunUsage reports a `run` argument error with usage and an example.
fn printRunUsage(io: std.Io, program_name: []const u8, err: anyerror) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.init(.stderr(), io, &buf);
    const w = &fw.interface;
    const reason = switch (err) {
        error.MissingArgument => "want run needs a program path",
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
    try w.print("usage: {s} run [--net [<name>:]<internet|private|stdout|loopback>] <path>\n", .{program_name});
    try w.print("example: {s} run --net eth0:stdout build/net-demo.sp\n", .{program_name});
    try fw.interface.flush();
}

/// buildGit is the `build-git` command: it imports the tree of `ref` (the
/// optional argument, defaulting to HEAD) from the current repository into the
/// system store, then builds it exactly as `want build` builds the workspace.
/// `query` selects the targets to build (empty selects the whole plan);
/// `publish` runs the plan's sinks once the build is green; `secrets` are the
/// named secret ports a publish build may grant.
/// Outputs stay in the store; nothing is materialized on disk.
fn buildGit(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, system: *sys.System, ref: []const u8, query: []const want.PathSet, publish: bool, secrets: []const secrets_cmd.NamedSecret, tty_opts: TtyOpts) !void {
    const git_src = gitSource(io, alloc, dir, system, ref) catch |err| switch (err) {
        error.NotAGitRepository => {
            std.log.err("build-git: current directory is not a git repository", .{});
            std.process.exit(1);
        },
        error.UnknownRevision => {
            std.log.err("build-git: unknown revision '{s}'", .{ref});
            std.process.exit(1);
        },
        else => return err,
    };
    // The revision's GitInfo is the build's metadata: a target's do proc
    // reads it from ctx.metadata under the key "git".
    const rw = system.fsstore.rw();
    const metadata = try want.gitMetadata(io, rw.wo(), git_src.info);
    var out = try runBuild(system, alloc, git_src.source, query, publish, secrets, tty_opts, metadata);
    out.modcfg.deinit(alloc);
}

/// GitSource is a Git revision imported as a build source: the source
/// snapshot and the GitInfo describing the revision it came from.
const GitSource = struct {
    source: run_cmd.Source,
    info: want.GitInfo,
};

/// gitSource imports the tree of `ref` from the repository rooted at `dir` into
/// the system store and wraps it as a run source, together with the GitInfo
/// for the commit (its ID, the refs and tags pointing at it, and the
/// requested `ref`). The ref is resolved with git, the commit's tree is
/// imported through the system's persistent git blob cache, and the resulting
/// root is exposed as a segment over the system store.
/// `error.NotAGitRepository` and `error.UnknownRevision` are returned to the
/// caller, which reports them.
fn gitSource(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, system: *sys.System, ref: []const u8) !GitSource {
    const gitimp = try system.gitImporter(dir);
    const commit_id = try gitimp.repo.resolve(io, alloc, ref);

    var hex_buf: [git.MAX_HEX_LEN]u8 = undefined;
    const hex = commit_id.hex(&hex_buf);
    std.log.info("build-git: importing {s}...", .{hex});
    const import_started = startImport(io);
    const root = try gitimp.importCommit(io, alloc, commit_id);
    finishImport(io, import_started);
    std.log.info("build-git: imported {d} entries, {d} bytes", .{ root.item_count, root.byte_count });

    const refs = try gitimp.repo.refsPointingAt(io, alloc, commit_id);
    const tags = try gitimp.repo.tagsPointingAt(io, alloc, commit_id);

    const rw = system.fsstore.rw();
    const segment = try root.segment(io, rw.wo());
    return .{
        .source = .{
            .ro = rw.ro(),
            .segment = segment,
        },
        .info = .{
            // A sha1 ID occupies the low 160 bits; the zero-pad is implicit.
            .commit_id = switch (commit_id) {
                .sha1 => |v| v,
                .sha256 => |v| v,
            },
            .refs = refs,
            .tags = tags,
            .initial_ref = ref,
        },
    };
}

/// resolveStatePath returns the state directory path: the WANT_STATE_DIR
/// environment variable when set, otherwise $HOME/.want. The returned slice
/// points into `buf` for the default case.
fn resolveStatePath(environ_map: anytype, buf: []u8) ![]const u8 {
    if (environ_map.get("WANT_STATE_DIR")) |p| return p;
    const home = environ_map.get("HOME") orelse "/tmp";
    return std.fmt.bufPrint(buf, "{s}/.want", .{home});
}

/// printConfig implements `want config`: it reports the resolved state
/// directory (WANT_STATE_DIR, defaulting to $HOME/.want).
fn printConfig(io: std.Io, state_path: []const u8) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;
    try stdout_writer.print("state_dir = {s}\n", .{state_path});
    try stdout_writer.flush();
}

fn printHelp(io: std.Io, program_name: []const u8) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;

    try stdout_writer.print("Usage: {s} <command>\n\n", .{program_name});
    try stdout_writer.writeAll("Commands:\n");
    try stdout_writer.writeAll("  init    Initialize the current directory as a want module (writes WANT and .wantignore)\n");
    try stdout_writer.writeAll("  build   Import and build the workspace (build [path...] [--publish] [--secret NAME:PATH] [--secrets NAME:PATH]; default all, --no-tty disables the job tree)\n");
    try stdout_writer.writeAll("  ls      Build, then list the output filesystem (ls [path])\n");
    try stdout_writer.writeAll("  cat     Build, then write an output file to stdout (cat <path>)\n");
    try stdout_writer.writeAll("  run     Compile and run a spore program with a build context (--net <name>:<internet|private|stdout>)\n");
    try stdout_writer.writeAll("  sp      Compile and run a spore module (sp build | sp run | sp test | sp fmt)\n");
    try stdout_writer.writeAll("  fmt     Check formatting of spore and config files; -w rewrites them\n");
    try stdout_writer.writeAll("  build-git [ref] [path...] [--publish] [--secret NAME:PATH] [--secrets NAME:PATH]  Build a WANT module loaded from Git (default ref: HEAD, all targets)\n");
    try stdout_writer.writeAll("  config  Print the resolved state directory (WANT_STATE_DIR)\n");
    try stdout_writer.writeAll("  help    Show this help message\n");
    try stdout_writer.writeAll("\nOn a tty, build/ls/cat/build-git render a live job tree on stdout.\n");
    try stdout_writer.writeAll("--publish runs the unit wantfiles' .sink procs once the build is green.\n");
    try stdout_writer.writeAll("--secret NAME:PATH supplies a raw secret; --secrets NAME:PATH a spore map of named values.\n");
    try stdout_writer.writeAll("Secrets are matched against the WANT's .secrets grants and used by --publish builds.\n");
    try stdout_writer.flush();
}

const stores = @import("stores");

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

/// runGit runs `args` with `dir` as the working directory and fails the test
/// if the process exits non-zero.
fn runGit(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, args: []const []const u8) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try std.Io.Dir.realPath(dir, io, &path_buf);
    const res = try std.process.run(alloc, io, .{
        .argv = args,
        .cwd = .{ .path = path_buf[0..path_len] },
    });
    defer {
        alloc.free(res.stdout);
        alloc.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("git command failed:\n{s}\n", .{res.stderr});
        return error.GitCommandFailed;
    }
}

// gitUnitSnippet is a minimal unit wantfile whose do proc copies its single
// input file to the derived output path, so a git-imported module builds end
// to end through the pick op.
const gitUnitSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.unit = "./input.txt"}]
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.pick jc ctx.input "input.txt") }
    \\
;

test "build-git imports a revision's tree and builds it" {
    const io = std.testing.io;

    var repo_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer repo_tmp.cleanup();

    try runGit(io, std.testing.allocator, repo_tmp.dir, &.{ "git", "init", "-q" });
    try repo_tmp.dir.writeFile(io, .{ .sub_path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}\n" });
    try repo_tmp.dir.writeFile(io, .{ .sub_path = "input.txt", .data = "hi from git\n" });
    try repo_tmp.dir.writeFile(io, .{ .sub_path = "hello.txt.want", .data = gitUnitSnippet });
    try runGit(io, std.testing.allocator, repo_tmp.dir, &.{ "git", "add", "." });
    try runGit(io, std.testing.allocator, repo_tmp.dir, &.{
        "git",            "-c",     "user.email=test@example.com", "-c",
        "user.name=Test", "commit", "-q",                          "-m",
        "init",
    });
    // A branch and a tag both point at the commit, so the GitInfo must list
    // them.
    try runGit(io, std.testing.allocator, repo_tmp.dir, &.{ "git", "branch", "meta-test" });
    try runGit(io, std.testing.allocator, repo_tmp.dir, &.{ "git", "tag", "meta-v1" });

    // The imported tree, the System, and its jobs live in an arena: the build
    // machinery is still growing its deinit story, so its allocations must not
    // read as the testing allocator's leaks.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var state_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer state_tmp.cleanup();
    var system = try sys.System.initTest(state_tmp.dir, try exec.Executor.create(io, alloc));
    defer system.deinit();

    // The git-imported tree is the build source, and the resolved GitInfo is
    // the build's metadata. The build runs as a root want.build job, driven
    // directly here so failures surface as errors (rather than runBuild's CLI
    // exit).
    const git_src = try gitSource(io, alloc, repo_tmp.dir, &system, "HEAD");
    const rw = system.fsstore.rw();
    try std.testing.expect(git_src.info.commit_id != 0);
    // initial_ref is exactly the requested revision; "HEAD" here because that
    // is the argument the test passed.
    try std.testing.expectEqualStrings("HEAD", git_src.info.initial_ref);
    var found_branch = false;
    for (git_src.info.refs) |name| {
        if (std.mem.eql(u8, name, "refs/heads/meta-test")) found_branch = true;
    }
    try std.testing.expect(found_branch);
    var found_tag = false;
    for (git_src.info.tags) |name| {
        if (std.mem.eql(u8, name, "meta-v1")) found_tag = true;
    }
    try std.testing.expect(found_tag);
    const metadata = try want.gitMetadata(io, rw.wo(), git_src.info);
    const spawned = try want_exec.spawnBuild(io, &system, rw.ro(), rw.wo(), git_src.source.segment, &.{}, false, &.{}, metadata);
    const res = try spawned[1].await();
    const val = switch (res) {
        .ok => |v| v.value,
        .err => return error.BuildFailed,
    };
    const out = try system.unwrapAnyValue(want.Output, io, alloc, val);

    // The build reports its targets' results, and composes them into outfs:
    // the derived output path hello.txt holds the file the do proc picked.
    try std.testing.expect(out.all_ok);
    try std.testing.expectEqual(@as(usize, 1), out.results.len);
    const data = try wantfs.readFileAlloc(io, alloc, rw.ro(), out.outfs, "hello.txt");
    try std.testing.expectEqualStrings("hi from git\n", data);
}

test "gitSource rejects a directory that is not a git repository" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var plain_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer plain_tmp.cleanup();

    var state_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer state_tmp.cleanup();
    var system = try sys.System.initTest(state_tmp.dir, try exec.Executor.create(io, alloc));
    defer system.deinit();

    try std.testing.expectError(error.NotAGitRepository, gitSource(io, alloc, plain_tmp.dir, &system, "HEAD"));
}

test "parseQuery parses positional patterns and defaults to all" {
    const alloc = std.testing.allocator;
    const Tag = std.meta.Tag(want.PathSet);

    const empty = try parseQuery(alloc, &.{});
    defer {
        for (empty) |*spec| spec.destroy(alloc);
        alloc.free(empty);
    }
    try std.testing.expectEqual(@as(usize, 1), empty.len);
    try std.testing.expectEqual(Tag.all, std.meta.activeTag(empty[0]));

    const query = try parseQuery(alloc, &.{ "build/execs", "build/*", "*.pb.go" });
    defer {
        for (query) |*spec| spec.destroy(alloc);
        alloc.free(query);
    }
    try std.testing.expectEqual(@as(usize, 3), query.len);
    try std.testing.expectEqual(Tag.unit, std.meta.activeTag(query[0]));
    try std.testing.expectEqualStrings("build/execs", query[0].unit);
    try std.testing.expectEqual(Tag.prefix, std.meta.activeTag(query[1]));
    try std.testing.expectEqualStrings("build/", query[1].prefix);
    try std.testing.expectEqual(Tag.suffix, std.meta.activeTag(query[2]));
    try std.testing.expectEqualStrings(".pb.go", query[2].suffix);
}

test "formatImportMs renders seconds with millisecond precision" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("1.234", formatImportMs(&buf, 1234));
    try std.testing.expectEqualStrings("0.041", formatImportMs(&buf, 41));
    try std.testing.expectEqualStrings("61.000", formatImportMs(&buf, 61_000));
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

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(std.testing.io, alloc));
    defer system.deinit();

    const rw = system.fsstore.rw();
    var stdin_buf: [64]u8 = undefined;
    var stdin_reader = std.Io.File.Reader.init(std.Io.File.stdin(), std.testing.io, &stdin_buf);
    var stdout_buf: [64]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(std.Io.File.stdout(), std.testing.io, &stdout_buf);
    var stderr_buf: [64]u8 = undefined;
    var stderr_writer = std.Io.File.Writer.init(std.Io.File.stderr(), std.testing.io, &stderr_buf);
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
        .{ .key = "stdin", .tag = .stdin },
        .{ .key = "stdout", .tag = .stdout },
        .{ .key = "stderr", .tag = .stderr },
        .{ .key = "cwd", .tag = .host_rw },
        .{ .key = "devnull", .tag = .host_rw },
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

        // The cwd port binds the absolute path of the test's working directory.
        if (exp[i].tag == .host_rw) {
            try std.testing.expect(std.fs.path.isAbsolute(got.host_rw));
        }
    }
}

test "dumpFailedLogs prints a failed job's log streams" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(io, alloc));
    defer system.deinit();

    // An unknown op finishes the job as a system-error failure; no executor
    // runs, so the test stays hermetic.
    const rw = system.fsstore.rw();
    const op_name = try myccanon.SmallString.init("no.such.op");
    const input = try zigcelium.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "in"));
    const spawned = try system.spawn(rw.ro(), .{ .op_name = op_name, .input = input });
    const job = spawned[1];
    _ = job.await() catch {};

    // Write a log stream, as a failing op (a container's stderr) would.
    const lw = job.openLog("stderr");
    try lw.file_writer.interface.writeAll("boom\n");

    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    try dumpFailedLogs(io, alloc, job, &out.writer);

    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "--- logs for no.such.op (job ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "stderr:\nboom\n") != null);
}

test "dumpFailedLogs prints a failed job's successful child's logs" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(io, alloc));
    defer system.deinit();

    // The parent fails while its child succeeds -- the shape of a failed
    // target whose container exited non-zero: the compiler output is in the
    // child's logs, not the failed job's.
    const rw = system.fsstore.rw();
    const bad_op = try myccanon.SmallString.init("no.such.op");
    const input = try zigcelium.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "in"));
    const spawned = try system.spawn(rw.ro(), .{ .op_name = bad_op, .input = input });
    const parent = spawned[1];
    _ = parent.await() catch {};

    const ok_op = try myccanon.SmallString.init("mvm.identity");
    const child_id = try parent.spawn(.{ .op_name = ok_op, .input = input }, try sys.systemLimit());
    const child = try parent.getChild(child_id);
    try child.start();
    _ = try child.await();

    const lw = child.openLog("stderr");
    try lw.file_writer.interface.writeAll("compiler error\n");

    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    try dumpFailedLogs(io, alloc, parent, &out.writer);

    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "mvm.identity") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "compiler error\n") != null);
    // The failed parent holds no logs of its own, so its name is not a header.
    try std.testing.expect(std.mem.indexOf(u8, text, "logs for no.such.op") == null);
}

test "dumpFailedLogs skips successful jobs and empty streams" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(io, alloc));
    defer system.deinit();

    const rw = system.fsstore.rw();
    const op_name = try myccanon.SmallString.init("mvm.identity");
    const input = try zigcelium.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "in"));
    const spawned = try system.spawn(rw.ro(), .{ .op_name = op_name, .input = input });
    const job = spawned[1];
    _ = try job.await();

    // A successful job's logs are not failure output.
    const lw = job.openLog("stderr");
    try lw.file_writer.interface.writeAll("not a failure\n");

    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    try dumpFailedLogs(io, alloc, job, &out.writer);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "parseBuildArgs parses flags, secrets, and positionals" {
    const alloc = std.testing.allocator;
    const args = [_][:0]const u8{
        "build/*",
        "--publish",
        "--no-tty",
        "--secret",
        "CLOUDFLARE_API_TOKEN:~/.cf/token",
        "--secrets=cloudflare:/secrets/cloudflare.sp",
        "*.pb.go",
    };
    const parsed = try parseBuildArgs(alloc, &args);
    defer alloc.free(parsed.secret_specs);
    defer alloc.free(parsed.positionals);

    try std.testing.expect(parsed.publish);
    try std.testing.expectEqual(@as(usize, 2), parsed.positionals.len);
    try std.testing.expectEqualStrings("build/*", parsed.positionals[0]);
    try std.testing.expectEqualStrings("*.pb.go", parsed.positionals[1]);

    try std.testing.expectEqual(@as(usize, 2), parsed.secret_specs.len);
    try std.testing.expectEqualStrings("CLOUDFLARE_API_TOKEN", parsed.secret_specs[0].name);
    try std.testing.expectEqualStrings("~/.cf/token", parsed.secret_specs[0].path);
    try std.testing.expect(!parsed.secret_specs[0].map);
    try std.testing.expectEqualStrings("cloudflare", parsed.secret_specs[1].name);
    try std.testing.expectEqualStrings("/secrets/cloudflare.sp", parsed.secret_specs[1].path);
    try std.testing.expect(parsed.secret_specs[1].map);
}

test "parseBuildArgs rejects a secret flag without a value" {
    const alloc = std.testing.allocator;
    const args = [_][:0]const u8{"--secret"};
    try std.testing.expectError(error.MissingSecretValue, parseBuildArgs(alloc, &args));
}

test "secrets.parseSpec splits name and path at the first colon" {
    const spec = try secrets_cmd.parseSpec("cloudflare:/a:b/c.sp", true);
    try std.testing.expectEqualStrings("cloudflare", spec.name);
    try std.testing.expectEqualStrings("/a:b/c.sp", spec.path);
    try std.testing.expect(spec.map);

    try std.testing.expectError(error.SecretSpecMissingColon, secrets_cmd.parseSpec("nocolon", false));
    try std.testing.expectError(error.SecretNameEmpty, secrets_cmd.parseSpec(":path", false));
    try std.testing.expectError(error.SecretPathEmpty, secrets_cmd.parseSpec("name:", false));
}

test "secrets.load reads a raw secret and rejects duplicate names" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "token.txt", .data = "hunter2" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const token_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, "token.txt", &path_buf)];

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(io, alloc));
    defer system.deinit();

    const specs = [_]secrets_cmd.Spec{.{ .name = "TOKEN", .path = token_path, .map = false }};
    const named = try secrets_cmd.load(&system, alloc, &specs);
    defer secrets_cmd.unload(&system, named);
    defer alloc.free(named);

    try std.testing.expectEqual(@as(usize, 1), named.len);
    const cap = system.get_port(named[0].port).?;
    try std.testing.expectEqualStrings("hunter2", cap.secret);
}

test "parseBuildArgs rejects a duplicate secret name" {
    const alloc = std.testing.allocator;
    const args = [_][:0]const u8{
        "--secret", "TOKEN:/a", "--secrets", "TOKEN:/b",
    };
    try std.testing.expectError(error.DuplicateSecretName, parseBuildArgs(alloc, &args));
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

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(io, alloc));
    defer system.deinit();

    const specs = [_]secrets_cmd.Spec{.{ .name = "cloudflare", .path = map_path, .map = true }};
    const named = try secrets_cmd.load(&system, alloc, &specs);
    defer secrets_cmd.unload(&system, named);
    defer alloc.free(named);

    try std.testing.expectEqual(@as(usize, 1), named.len);
    const cap = system.get_port(named[0].port).?;
    try std.testing.expectEqualStrings("token-value", cap.secrets.get("CLOUDFLARE_API_TOKEN").?);
    try std.testing.expectEqualStrings("acct-value", cap.secrets.get("CLOUDFLARE_ACCOUNT_ID").?);
}
