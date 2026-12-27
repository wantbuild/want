//! build.zig implements the CLI's build commands: `want build` and
//! `want build-git` import a source (the current workspace, or the tree of a
//! git revision) and drive the root `want.build` job over a query, while
//! `want ls`/`want cat` read the built output tree. On a tty the commands
//! render the live job tree on stdout. Each command runs in a per-invocation
//! arena, which holds the host copies of the build's outputs and query trees;
//! the build's own state is store-backed or job-scoped.
const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys");
const exec = @import("exec");
const spore = @import("spore");
const git = @import("git");
const want = @import("want");
const stores = @import("stores");
const wantfs = @import("wantfs");
const worktree = @import("worktree");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");
const tui = @import("tui");

const run_cmd = @import("run.zig");
const secrets_cmd = @import("secrets.zig");
const http_cmd = @import("http.zig");
const serve_http_cmd = @import("serve_http.zig");
const jsonout = @import("jsonout.zig");
const sqliteout = @import("sqliteout.zig");
const joblogs = @import("joblogs.zig");
const cache_ports = @import("cache_ports.zig");

/// active_reporter is the live tty job-tree renderer, when one is running. The
/// logger (main.zig's timedLogFn) and the signal handler consult it; it is
/// null whenever no build is being rendered on a tty.
pub var active_reporter: std.atomic.Value(?*tui.Reporter) = .init(null);

/// import_lines counts the import progress lines written to a tty by
/// startImport/finishImport. A successful build erases the live job tree and
/// then erases these lines too, so the terminal ends as clean as it started.
var import_lines: usize = 0;

/// build implements `want build`: parse the flags, mount `dir` as a worktree,
/// and run the root build job over the positional query. Outputs stay in the
/// store; nothing is materialized on disk.
pub fn build(io: std.Io, dir: std.Io.Dir, system: *sys.System, alloc: std.mem.Allocator, args: []const [:0]const u8, environ_map: anytype, program_name: []const u8, config_path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var output = outputOptions(io, environ_map, args);
    const bargs = parseBuildArgs(aalloc, args) catch |err| {
        try printBuildUsage(io, program_name, err);
        std.process.exit(2);
    };
    applyJson(&output, bargs.json);
    output.job_ids = bargs.no_tty;
    const sqlite_out = openSqliteExport(io, aalloc, bargs.sqlite_dsn) catch {
        std.process.exit(1);
    };
    defer if (sqlite_out) |exporter| exporter.deinit();
    const query = try parseQuery(aalloc, bargs.positionals);
    var ws = try openWorkspace(io, dir, system);
    defer ws.deinit(io, system.alloc);
    const env = loadEnv(system, aalloc, bargs.publish, bargs.env_specs, config_path) catch std.process.exit(1);
    defer unloadEnv(system, aalloc, env);
    var out = try runBuild(system, aalloc, ws.source(), query, bargs.publish, env, output, null, sqlite_out);
    out.modcfg.deinit(aalloc);
}

/// buildGit implements `want build-git`: it imports the tree of `ref` (the
/// first positional, defaulting to HEAD) from the git repository at `dir` into
/// the system store, then builds it exactly as `build` builds the workspace.
/// The revision's GitInfo is the build's metadata. Outputs stay in the store;
/// nothing is materialized on disk.
pub fn buildGit(io: std.Io, dir: std.Io.Dir, system: *sys.System, alloc: std.mem.Allocator, args: []const [:0]const u8, environ_map: anytype, program_name: []const u8, config_path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var output = outputOptions(io, environ_map, args);
    const bargs = parseBuildArgs(aalloc, args) catch |err| {
        try printBuildUsage(io, program_name, err);
        std.process.exit(2);
    };
    applyJson(&output, bargs.json);
    output.job_ids = bargs.no_tty;
    const sqlite_out = openSqliteExport(io, aalloc, bargs.sqlite_dsn) catch {
        std.process.exit(1);
    };
    defer if (sqlite_out) |exporter| exporter.deinit();
    const positionals = bargs.positionals;
    const ref: []const u8 = if (positionals.len > 0) positionals[0] else "HEAD";
    const rest: []const []const u8 = if (positionals.len > 0) positionals[1..] else positionals;
    const query = try parseQuery(aalloc, rest);
    const env = loadEnv(system, aalloc, bargs.publish, bargs.env_specs, config_path) catch std.process.exit(1);
    defer unloadEnv(system, aalloc, env);

    const git_src = try gitSourceOrExit(io, aalloc, dir, system, ref, "build-git");
    // The revision's GitInfo is the build's metadata: a target's do proc
    // reads it from ctx.metadata under the key "git".
    const rw = system.store.rw();
    const metadata = try want.gitMetadata(io, rw.wo(), git_src.info);
    var out = try runBuild(system, aalloc, git_src.source, query, bargs.publish, env, output, metadata, sqlite_out);
    out.modcfg.deinit(aalloc);
}

/// ls implements `want ls`: build what can add entries at or under `path` (the
/// whole workspace when no path is given) and list that filesystem, or `path`
/// within it.
pub fn ls(io: std.Io, dir: std.Io.Dir, system: *sys.System, alloc: std.mem.Allocator, args: []const [:0]const u8, environ_map: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    const output = outputOptions(io, environ_map, args);
    const iargs = inspectArgsOrExit(args, "ls");
    const path = std.mem.trim(u8, iargs.path orelse "", "/");
    const query = try listQuery(aalloc, path);
    const out = try buildForQuery(io, dir, aalloc, system, output, query, iargs.git_ref, null);
    try want.listOutput(system, out, path);
}

/// cat implements `want cat`: build the file at `path` (only the targets that
/// could produce it run) and write it to stdout.
pub fn cat(io: std.Io, dir: std.Io.Dir, system: *sys.System, alloc: std.mem.Allocator, args: []const [:0]const u8, environ_map: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    const output = outputOptions(io, environ_map, args);
    const iargs = inspectArgsOrExit(args, "cat");
    const path = iargs.path orelse return error.MissingArgument;
    const query = try fileQuery(aalloc, path);
    const out = try buildForQuery(io, dir, aalloc, system, output, query, iargs.git_ref, null);
    want.catOutput(system, out, path) catch |err| {
        std.log.err("cat: no output file '{s}' ({s})", .{ path, @errorName(err) });
        std.process.exit(1);
    };
}

/// InspectArgs is parseInspectArgs's result for the read-only inspect commands:
/// the Git revision to build instead of the workspace (null for a workspace
/// build), and the command's optional positional path.
const InspectArgs = struct {
    git_ref: ?[]const u8 = null,
    path: ?[]const u8 = null,
};

/// parseInspectArgs parses `ls`/`cat`'s arguments: `--git REF` (or
/// `--git=REF`), `--no-tty`, and the first remaining argument as the path. The
/// returned slices borrow the argument slice.
fn parseInspectArgs(args: []const [:0]const u8) !InspectArgs {
    var out = InspectArgs{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--git")) {
            if (out.git_ref != null) return error.DuplicateGitRef;
            i += 1;
            if (i >= args.len or args[i].len == 0) return error.MissingGitRef;
            out.git_ref = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--git=")) {
            if (out.git_ref != null) return error.DuplicateGitRef;
            const ref = arg["--git=".len..];
            if (ref.len == 0) return error.MissingGitRef;
            out.git_ref = ref;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-tty")) continue;
        if (out.path == null) out.path = arg;
    }
    return out;
}

/// inspectArgsOrExit reports an ls/cat argument error and exits with usage
/// status 2.
fn inspectArgsOrExit(args: []const [:0]const u8, command: []const u8) InspectArgs {
    return parseInspectArgs(args) catch |err| {
        const reason = switch (err) {
            error.MissingGitRef => "--git needs a Git revision: REF",
            error.DuplicateGitRef => "--git may only be supplied once",
        };
        std.log.err("{s}: {s}", .{ command, reason });
        std.process.exit(2);
    };
}

/// generate implements `want generate <path...>`: it builds the local
/// workspace over the query exactly as `want build` does, then writes every
/// derived file the query covers into the worktree. A matching file that is
/// included in the source snapshot is refused, because writing it would
/// overwrite a source file: the snapshot is the worktree with the root
/// `.wantignore` applied, so ignoring a generated path (e.g. `*.pb.go`) is
/// what allows generate to clobber it.
pub fn generate(io: std.Io, dir: std.Io.Dir, system: *sys.System, alloc: std.mem.Allocator, args: []const [:0]const u8, environ_map: anytype, program_name: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var output = outputOptions(io, environ_map, args);
    const gargs = parseGenerateArgs(aalloc, args) catch |err| {
        try printGenerateUsage(io, program_name, err);
        std.process.exit(2);
    };
    applyJson(&output, gargs.json);
    output.job_ids = gargs.no_tty;
    const query = parseQuery(aalloc, gargs.positionals) catch |err| {
        try printGenerateUsage(io, program_name, err);
        std.process.exit(2);
    };

    var ws = try openWorkspace(io, dir, system);
    defer ws.deinit(io, system.alloc);
    var out = try runBuild(system, aalloc, ws.source(), query, false, &.{}, output, null, null);
    defer out.modcfg.deinit(aalloc);

    const rw = system.store.rw();
    const ro = rw.ro();
    var files = std.array_list.Managed(GeneratedFile).init(aalloc);
    const tree = try writeSet(io, aalloc, rw, out.outfs, query, &files);
    if (files.items.len == 0) {
        std.log.err("generate: query matched no derived files", .{});
        std.process.exit(1);
    }
    // The build's derived paths are module-frame and normally clean, but a
    // unit target's whole do result is placed beneath its output without
    // output filtering, so generate must not blindly trust them.
    for (files.items) |f| {
        if (generatedPathUnsafe(f.path)) {
            std.log.err("generate: refusing to write unsafe path \"{s}\" from the build", .{f.path});
            std.process.exit(1);
        }
    }
    // Refuse before writing anything: report every conflict, write nothing.
    const conflicts = try sourceConflicts(io, aalloc, ro, out.srcfs, files.items);
    if (conflicts.len > 0) {
        for (conflicts) |path| {
            std.log.err("generate: refusing to overwrite \"{s}\": it is included in the source (add it to .wantignore to allow)", .{path});
        }
        std.process.exit(1);
    }
    try wantfs.materialize(io, aalloc, ro, tree, dir);
    printGenerated(io, files.items);
}

/// GenerateArgs is parseGenerateArgs's result: generate's flags and its
/// positional build-query patterns (one or more). The slices are owned by the
/// allocator passed to parseGenerateArgs.
const GenerateArgs = struct {
    json: bool = false,
    no_tty: bool = false,
    positionals: []const []const u8 = &.{},
};

/// parseGenerateArgs parses `generate`'s arguments: the `--json` and
/// `--no-tty` flags and every other argument as a positional query pattern, in
/// order. An unknown flag, or an invocation with no pattern, is an error:
/// generate must be told what to write.
fn parseGenerateArgs(alloc: std.mem.Allocator, args: []const [:0]const u8) !GenerateArgs {
    var out = GenerateArgs{};
    var positionals = std.array_list.Managed([]const u8).init(alloc);
    errdefer positionals.deinit();
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            out.json = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-tty")) {
            out.no_tty = true;
            continue;
        }
        if (arg.len > 1 and arg[0] == '-') return error.UnknownFlag;
        try positionals.append(arg);
    }
    if (out.json and out.no_tty) return error.ConflictingOutputFlags;
    if (positionals.items.len == 0) return error.MissingQuery;
    out.positionals = try positionals.toOwnedSlice();
    return out;
}

/// printGenerateUsage reports a generate argument error with usage.
fn printGenerateUsage(io: std.Io, program_name: []const u8, err: anyerror) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.init(.stderr(), io, &buf);
    const w = &fw.interface;
    const reason = switch (err) {
        error.ConflictingOutputFlags => "--json and --no-tty are mutually exclusive",
        error.MissingQuery => "generate needs at least one query pattern naming the files to write",
        error.UnknownFlag => "unknown flag; generate accepts --json and --no-tty",
        error.EmptyPattern => "empty query pattern",
        error.UnsupportedPattern => "a pattern may only have a wildcard at its start or its end",
        error.TooManyWildcards => "a pattern may contain at most one wildcard",
        else => "invalid arguments",
    };
    try w.print("error: {s}\n\n", .{reason});
    try w.print("usage: {s} generate <path...> [--json] [--no-tty]\n", .{program_name});
    try w.print("example: {s} generate '*.pb.go'\n", .{program_name});
    try fw.interface.flush();
}

/// GeneratedFile is one derived file a generate will write: its module-frame
/// path, owned by the allocator writeSet was called with.
const GeneratedFile = struct {
    path: []const u8,
};

/// writeSet builds the tree generate materializes: every entry of `outfs`
/// whose path one of `query`'s specs contains, minus directory entries (and
/// the empty root path) — materialize creates parent directories on demand.
/// Each kept file's path is appended to `files` in path order, one entry per
/// regular file or symlink; the file's extents are kept with it. The returned
/// Segment's blobs live in the store.
fn writeSet(io: std.Io, alloc: std.mem.Allocator, rw: stores.RW, outfs: wantfs.Segment, query: []const want.PathSet, files: *std.array_list.Managed(GeneratedFile)) !wantfs.Segment {
    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    var it = try wantfs.Iter.init(io, alloc, rw.ro(), outfs, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        const path = entry.key.path;
        if (path.len == 0 or !queryContains(query, path)) continue;
        switch (entry.value) {
            .info => |info| {
                const type_bits = info.mode & 0o170000;
                // Directories are recreated as parents of the files they hold.
                if (type_bits == 0o040000 or std.mem.endsWith(u8, path, "/")) continue;
                try files.append(.{ .path = try alloc.dupe(u8, path) });
            },
            // An extent follows the info entry of the file it holds data for;
            // the file was kept, so its data is kept too.
            .extent => {},
        }
        try w.push(io, entry);
    }
    return (try w.flush(io)).clone(alloc);
}

/// queryContains reports whether any of the query's specs contains `path`
/// (the specs are implicitly OR'd, exactly as for the build query).
fn queryContains(query: []const want.PathSet, path: []const u8) bool {
    for (query) |spec| {
        if (spec.contains(path)) return true;
    }
    return false;
}

/// sourceConflicts returns every path in `files` that materializing would
/// collide with the source snapshot `srcfs`: the tree already holds an entry
/// at the path, an entry strictly beneath it (a directory holding source
/// entries), or a file at a strict ancestor (which would have to become a
/// directory). The paths, and the slice itself, are owned by `alloc`.
fn sourceConflicts(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, srcfs: wantfs.Segment, files: []const GeneratedFile) ![]const []const u8 {
    if (files.len == 0) return &.{};

    const Refused = struct { path: []const u8, hit: bool = false };
    const refused = try alloc.alloc(Refused, files.len);
    defer alloc.free(refused);
    for (files, 0..) |f, i| refused[i] = .{ .path = f.path };

    var remaining = refused.len;
    var it = try wantfs.Iter.init(io, alloc, ro, srcfs, .{});
    defer it.deinit();
    while (remaining > 0) {
        const entry = (try it.next(io)) orelse break;
        // Only info entries name a path; extents share their file's path.
        if (entry.key.end_at != 0) continue;
        const path = std.mem.trimEnd(u8, entry.key.path, "/");
        if (path.len == 0) continue;
        const is_dir = switch (entry.value) {
            .info => |info| (info.mode & 0o170000) == 0o040000 or std.mem.endsWith(u8, entry.key.path, "/"),
            .extent => false,
        };
        for (refused) |*r| {
            if (r.hit or !pathConflicts(r.path, path, is_dir)) continue;
            r.hit = true;
            remaining -= 1;
        }
    }

    var out = std.array_list.Managed([]const u8).init(alloc);
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit();
    }
    for (refused) |r| {
        if (r.hit) try out.append(try alloc.dupe(u8, r.path));
    }
    return out.toOwnedSlice();
}

/// pathConflicts reports whether writing the generated file `want_path` would
/// collide with the source entry `src_path` (trailing slashes trimmed):
/// the same path, a source entry beneath it, or a source file above it.
fn pathConflicts(want_path: []const u8, src_path: []const u8, src_is_dir: bool) bool {
    if (std.mem.eql(u8, want_path, src_path)) return true;
    if (src_path.len > want_path.len and std.mem.startsWith(u8, src_path, want_path) and src_path[want_path.len] == '/') return true;
    if (!src_is_dir and want_path.len > src_path.len and std.mem.startsWith(u8, want_path, src_path) and want_path[src_path.len] == '/') return true;
    return false;
}

/// generatedPathUnsafe reports whether a built path may not be written into
/// the worktree: an absolute path or one with a ".." segment could escape the
/// module root. (The planner normalizes spec paths, but a unit target's whole
/// do result lands beneath its output without output filtering.)
fn generatedPathUnsafe(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return true;
    var segs = std.mem.splitScalar(u8, path, '/');
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

/// printGenerated lists the files generate wrote, one per line on stderr. The
/// listing is command output (it must show at the default log level), so it is
/// written directly rather than through std.log.
fn printGenerated(io: std.Io, files: []const GeneratedFile) void {
    if (comptime builtin.is_test) return;
    var buf: [512]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(.stderr(), io, &buf);
    for (files) |f| fw.interface.print("generate: wrote {s}\n", .{f.path}) catch {};
    fw.interface.flush() catch {};
}

/// PathPair is one `DEST:SRC` argument to `want export`: `dest` is a local
/// filesystem path to write, `src` a module-root-relative build path whose
/// file or subtree is written there. Both slices borrow the command arguments.
const PathPair = struct {
    dest: []const u8,
    src: []const u8,
};

/// ExportArgs is parseExportArgs's result: export's flags and its path pairs.
/// `pairs` is owned by the allocator passed to parseExportArgs; each pair's
/// slices borrow the arguments.
const ExportArgs = struct {
    force: bool = false,
    git_ref: ?[]const u8 = null,
    json: bool = false,
    no_tty: bool = false,
    sqlite_dsn: ?[]const u8 = null,
    pairs: []const PathPair = &.{},
};

/// parseExportArgs parses `export`'s arguments: `-f`/`--force`, `--git REF`,
/// the output flags `build` accepts (`--json`, `--no-tty`, `--sqlite DSN`),
/// and one or more `DEST:SRC` path pairs. A pair splits at its first colon, so a local
/// destination may not contain one; the source is trimmed of leading and
/// trailing slashes. `--publish` and the secret flags are rejected: export
/// never publishes.
fn parseExportArgs(alloc: std.mem.Allocator, args: []const [:0]const u8) !ExportArgs {
    var out = ExportArgs{};
    var pairs = std.array_list.Managed(PathPair).init(alloc);
    errdefer pairs.deinit();

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--force")) {
            out.force = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--json")) {
            out.json = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-tty")) {
            out.no_tty = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--git")) {
            if (out.git_ref != null) return error.DuplicateGitRef;
            i += 1;
            if (i >= args.len or args[i].len == 0) return error.MissingGitRef;
            out.git_ref = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--git=")) {
            if (out.git_ref != null) return error.DuplicateGitRef;
            const ref = arg["--git=".len..];
            if (ref.len == 0) return error.MissingGitRef;
            out.git_ref = ref;
            continue;
        }
        if (std.mem.eql(u8, arg, "--publish")) return error.PublishNotAllowed;
        if (std.mem.eql(u8, arg, "--sqlite")) {
            i += 1;
            if (i >= args.len) return error.MissingSqliteDsn;
            if (args[i].len == 0) return error.EmptySqliteDsn;
            if (out.sqlite_dsn != null) return error.DuplicateSqliteDsn;
            out.sqlite_dsn = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--sqlite=")) {
            const dsn = arg["--sqlite=".len..];
            if (dsn.len == 0) return error.EmptySqliteDsn;
            if (out.sqlite_dsn != null) return error.DuplicateSqliteDsn;
            out.sqlite_dsn = dsn;
            continue;
        }
        if (arg.len > 1 and arg[0] == '-') return error.UnknownFlag;
        const colon = std.mem.indexOfScalar(u8, arg, ':') orelse return error.PathPairMissingColon;
        const dest = arg[0..colon];
        const src = std.mem.trim(u8, arg[colon + 1 ..], "/");
        if (dest.len == 0) return error.EmptyDestPath;
        if (src.len == 0) return error.EmptySourcePath;
        try pairs.append(.{ .dest = dest, .src = src });
    }
    if (out.json and out.no_tty) return error.ConflictingOutputFlags;
    if (pairs.items.len == 0) return error.MissingPathPair;
    out.pairs = try pairs.toOwnedSlice();
    return out;
}

/// printExportUsage reports an export argument error with usage.
fn printExportUsage(io: std.Io, program_name: []const u8, err: anyerror) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.init(.stderr(), io, &buf);
    const w = &fw.interface;
    const reason = switch (err) {
        error.PublishNotAllowed => "export never publishes; --publish is not allowed",
        error.ConflictingOutputFlags => "--json and --no-tty are mutually exclusive",
        error.MissingSqliteDsn => "--sqlite needs a DSN: a database path, file: URI, or :memory:",
        error.EmptySqliteDsn => "--sqlite DSN must not be empty",
        error.DuplicateSqliteDsn => "--sqlite may only be supplied once",
        error.MissingGitRef => "--git needs a Git revision: REF",
        error.DuplicateGitRef => "--git may only be supplied once",
        error.UnknownFlag => "unknown flag; export accepts -f, --git REF, --json, --no-tty, and --sqlite DSN",
        error.PathPairMissingColon => "each export argument must be DEST:SRC: a local destination and a module-relative source",
        error.EmptyDestPath => "the destination before ':' must not be empty",
        error.EmptySourcePath => "the source after ':' must not be empty",
        error.MissingPathPair => "export needs at least one DEST:SRC pair",
        else => "invalid arguments",
    };
    try w.print("error: {s}\n\n", .{reason});
    try w.print("usage: {s} export [-f] [--git REF] <dest>:<path>... [--json|--no-tty] [--sqlite DSN]\n", .{program_name});
    try w.print("example: {s} export /usr/local/bin/want:build/exec/want-amd64-linux\n", .{program_name});
    try fw.interface.flush();
}

/// exportFiles implements `want export [-f] <dest>:<src>...`: it builds the
/// workspace over a query scoped to the requested source paths (exactly as
/// `cat`/`ls` build), then writes each requested file or subtree to its local
/// destination, preserving modes and symlinks. Every source must exist and
/// every destination must be free (or `-f` given) before anything is written,
/// so a failed build, a missing output, or a colliding destination copies
/// nothing.
///
/// The query asks for both the exact source path and its subtree, because a
/// source may name either a file or a directory and the type is not known
/// until the build has produced it.
pub fn exportFiles(io: std.Io, dir: std.Io.Dir, system: *sys.System, alloc: std.mem.Allocator, args: []const [:0]const u8, environ_map: anytype, program_name: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var output = outputOptions(io, environ_map, args);
    const eargs = parseExportArgs(aalloc, args) catch |err| {
        try printExportUsage(io, program_name, err);
        std.process.exit(2);
    };
    applyJson(&output, eargs.json);
    output.job_ids = eargs.no_tty;
    const sqlite_out = openSqliteExport(io, aalloc, eargs.sqlite_dsn) catch {
        std.process.exit(1);
    };
    defer if (sqlite_out) |exporter| exporter.deinit();

    // A destination named twice is ambiguous about which source wins, and the
    // second write would clobber the first even without -f, so refuse it.
    for (eargs.pairs, 0..) |pair, pi| {
        for (eargs.pairs[0..pi]) |prior| {
            if (std.mem.eql(u8, prior.dest, pair.dest)) {
                std.log.err("export: destination '{s}' is named twice", .{pair.dest});
                std.process.exit(1);
            }
        }
    }

    const query = try exportQuery(aalloc, eargs.pairs);
    const out = try buildForQuery(io, dir, aalloc, system, output, query, eargs.git_ref, sqlite_out);

    // Build every destination tree and validate every destination first:
    // nothing is written until all sources exist and all destinations are
    // free (or forced).
    const plans = try aalloc.alloc(ExportPlan, eargs.pairs.len);
    var failed = false;
    for (eargs.pairs, 0..) |pair, pi| {
        plans[pi] = planExport(io, aalloc, system, out, pair, eargs.force) catch |err| {
            std.log.err("export: cannot export {s} -> {s}: {s}", .{ pair.src, pair.dest, exportErrorReason(err) });
            failed = true;
            continue;
        };
    }
    if (failed) std.process.exit(1);

    // Open every parent directory before writing any file, so a bad parent
    // (e.g. a file where a directory is needed) still leaves the filesystem
    // without exported files.
    const bases = try aalloc.alloc(std.Io.Dir, plans.len);
    var opened: usize = 0;
    defer {
        for (bases[0..opened]) |base| base.close(io);
    }
    for (plans, 0..) |plan, pi| {
        bases[pi] = try std.Io.Dir.cwd().createDirPathOpen(io, plan.parent, .{});
        opened += 1;
    }
    const ro = system.store.rw().ro();
    for (plans, bases[0..opened]) |plan, base| {
        try wantfs.materialize(io, aalloc, ro, plan.tree, base);
    }
    printExported(io, eargs.pairs);
}

/// exportQuery returns the build query for the pairs' source paths: each
/// source contributes a unit spec (the file itself) and a prefix spec (its
/// subtree), so the build runs the targets that can produce it whether it is
/// a file or a directory. The list and its strings are owned by `alloc`.
fn exportQuery(alloc: std.mem.Allocator, pairs: []const PathPair) ![]want.PathSet {
    const query = try alloc.alloc(want.PathSet, pairs.len * 2);
    for (pairs, 0..) |pair, pi| {
        const src = try alloc.dupe(u8, pair.src);
        query[pi * 2] = .{ .unit = src };
        query[pi * 2 + 1] = .{ .prefix = try std.fmt.allocPrint(alloc, "{s}/", .{src}) };
    }
    return query;
}

/// ExportPlan is one validated export: the rewritten tree to write and the
/// local parent directory it materializes into. The tree and `parent` are
/// owned by the allocator planExport was called with; `parent` is borrowed
/// from the pair's destination unless a dirname was absent (then it is ".").
const ExportPlan = struct {
    tree: wantfs.Segment,
    parent: []const u8,
};

/// planExport validates one pair and builds the destination-rooted tree it
/// would write. It fails (writing nothing) when the source is unsafe or
/// absent, the destination is malformed or already occupied, or (with force)
/// the destination's kind differs from the source's. The destination is never
/// created here; materialization does that once every pair has validated.
fn planExport(io: std.Io, alloc: std.mem.Allocator, system: *sys.System, out: wantfs.Segment, pair: PathPair, force: bool) !ExportPlan {
    if (generatedPathUnsafe(pair.src)) return error.UnsafeSourcePath;
    const dest = pair.dest;
    if (dest.len == 0 or std.fs.path.isSep(dest[dest.len - 1])) return error.BadDestPath;
    const top = std.fs.path.basename(dest);
    if (top.len == 0 or std.mem.eql(u8, top, ".") or std.mem.eql(u8, top, "..")) return error.BadDestPath;
    const parent = std.fs.path.dirname(dest) orelse ".";

    const rw = system.store.rw();
    var tree = try exportTree(io, alloc, rw, out, pair.src, top);
    errdefer tree.seg.deinit(alloc);
    if (!tree.found) return error.SourceNotFound;

    const existing: ?std.Io.File.Kind = blk: {
        const st = std.Io.Dir.cwd().statFile(io, dest, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk null,
            else => return err,
        };
        break :blk st.kind;
    };
    if (existing) |kind| {
        if (!force) return error.DestExists;
        if ((kind == .directory) != tree.is_dir) return error.DestTypeMismatch;
    }
    return .{ .tree = tree.seg, .parent = parent };
}

/// ExportTree is exportTree's result: the destination-rooted segment and what
/// the source path turned out to be.
const ExportTree = struct {
    seg: wantfs.Segment,
    found: bool,
    is_dir: bool,
};

/// exportTree selects the entries at or under `src` from `out` and rewrites
/// each so the source subtree's root is named `top`, ready to materialize
/// into the destination's parent directory. `found` reports whether any entry
/// matched; `is_dir` whether the source is a directory (any descendant, or a
/// root entry carrying directory type bits). The returned Segment's paths are
/// owned by `alloc`; the blobs live in the store.
fn exportTree(io: std.Io, alloc: std.mem.Allocator, rw: stores.RW, out: wantfs.Segment, src: []const u8, top: []const u8) !ExportTree {
    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    var it = try wantfs.Iter.init(io, alloc, rw.ro(), out, .{});
    defer it.deinit();

    // The rewritten path is scratch: Writer.push encodes it immediately and
    // retains nothing, so one buffer is reused for every entry.
    var scratch = std.array_list.Managed(u8).init(alloc);
    defer scratch.deinit();

    var found = false;
    var is_dir = false;
    while (try it.next(io)) |entry| {
        const path = entry.key.path;
        const rel = subtreeSuffix(src, path) orelse continue;
        found = true;
        if (rel.len > 0) {
            // A descendant (or the source directory's own `src/` entry).
            is_dir = true;
        } else if (entry.key.end_at == 0) {
            // A source stored without a trailing slash still carries
            // directory type bits when it is one.
            is_dir = (entry.value.info.mode & 0o170000) == 0o040000 or std.mem.endsWith(u8, path, "/");
        }
        scratch.clearRetainingCapacity();
        try scratch.appendSlice(top);
        try scratch.appendSlice(rel);
        try w.push(io, .{ .key = .{ .path = scratch.items, .end_at = entry.key.end_at }, .value = entry.value });
    }
    return .{
        .seg = try (try w.flush(io)).clone(alloc),
        .found = found,
        .is_dir = is_dir,
    };
}

/// subtreeSuffix returns the part of `path` at or under the source path
/// `src`: the empty slice for `src` itself, the trailing `/...` for a
/// descendant (including the source directory's own `src/` entry), or null
/// when `path` is not in the subtree. `path` and `src` must have no trailing
/// slash on `src`; the checks are boundary-aware so `src` does not match
/// `srcfoo`.
fn subtreeSuffix(src: []const u8, path: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, path, src)) return "";
    if (path.len > src.len and std.mem.startsWith(u8, path, src) and path[src.len] == '/') return path[src.len..];
    return null;
}

/// exportErrorReason renders a planExport failure for the user.
fn exportErrorReason(err: anyerror) []const u8 {
    return switch (err) {
        error.BadDestPath => "destination must name a file or directory and not end in '/' or name '.'/'..'",
        error.UnsafeSourcePath => "source path must be relative and must not contain '..'",
        error.SourceNotFound => "no build output at that path",
        error.DestExists => "destination already exists (use -f to overwrite)",
        error.DestTypeMismatch => "destination exists with a different type than the source",
        error.FileNotFound => "no such file or directory",
        error.NotDir => "a component of the destination path is not a directory",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        else => @errorName(err),
    };
}

/// printExported lists each written pair, one per line on stderr. The listing
/// is command output (it must show at the default log level), so it is written
/// directly rather than through std.log.
fn printExported(io: std.Io, pairs: []const PathPair) void {
    if (comptime builtin.is_test) return;
    var buf: [1024]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(.stderr(), io, &buf);
    for (pairs) |pair| fw.interface.print("export: wrote {s} <- {s}\n", .{ pair.dest, pair.src }) catch {};
    fw.interface.flush() catch {};
}

/// serveHttp implements `want serve-http <listen-addr>`: build the whole
/// workspace, then serve the built output filesystem over HTTP on the parsed
/// address until the process is interrupted. The build runs exactly as ls/cat's
/// does (on a tty the live job tree renders first and is erased when the build
/// is green), and the server serves a snapshot: later working-tree edits are
/// not picked up. The listen address is parsed before the build so a typo
/// fails fast.
pub fn serveHttp(io: std.Io, dir: std.Io.Dir, system: *sys.System, alloc: std.mem.Allocator, args: []const [:0]const u8, environ_map: anytype, program_name: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    const output = outputOptions(io, environ_map, args);
    const listen_addr = commandArg(args) orelse {
        try printServeHttpUsage(io, program_name);
        std.process.exit(2);
    };
    const address = serve_http_cmd.parseListenAddress(listen_addr) catch |err| {
        const reason = switch (err) {
            error.MissingPort => "the listen address needs a port (e.g. 127.0.0.1:8080)",
            error.InvalidAddress => "the listen host is not an IP literal",
            error.InvalidPort => "the listen address has an invalid port",
        };
        std.log.err("serve-http: {s}: '{s}'", .{ reason, listen_addr });
        std.process.exit(2);
    };

    const all_query = [_]want.PathSet{.all};
    const out = try buildForQuery(io, dir, aalloc, system, output, &all_query, null, null);
    // Serving allocations use the system allocator (and are freed per
    // request), not the build arena, which only grows.
    return serve_http_cmd.serve(io, system.alloc, address, out, system.store.rw().ro());
}

/// printServeHttpUsage reports the missing listen address for `serve-http`.
fn printServeHttpUsage(io: std.Io, program_name: []const u8) !void {
    var buf: [1024]u8 = undefined;
    var fw = std.Io.File.Writer.init(.stderr(), io, &buf);
    const w = &fw.interface;
    try w.print("error: serve-http needs a listen address\n\n", .{});
    try w.print("usage: {s} serve-http <listen-addr>\n", .{program_name});
    try w.print("example: {s} serve-http 127.0.0.1:8080\n", .{program_name});
    try fw.interface.flush();
}

/// Workspace owns a mounted worktree for one CLI invocation (the CLI is
/// single-shot). It exposes the source snapshot `want` builds from without
/// `want` needing to know about the worktree module. The `dir` it was mounted
/// from is borrowed: the caller must keep it open for the workspace's
/// lifetime.
pub const Workspace = struct {
    wt: *worktree.WorkTree,
    segment: wantfs.Segment,
    ro: stores.RO,

    pub fn deinit(self: *Workspace, io: std.Io, alloc: std.mem.Allocator) void {
        self.segment.deinit(alloc);
        self.wt.deinit(io);
        alloc.destroy(self.wt);
    }

    pub fn source(self: Workspace) run_cmd.Source {
        return .{ .ro = self.ro, .segment = self.segment };
    }
};

/// openWorkspace mounts `dir` as a worktree and imports it into a source
/// snapshot. The host-tree import is reported on stderr: it runs before any
/// job tree exists (and off a tty there is no tree at all), so the wait would
/// otherwise be silent. `dir` is borrowed: the caller keeps it open for the
/// workspace's lifetime.
pub fn openWorkspace(io: std.Io, dir: std.Io.Dir, bsys: *sys.System) !Workspace {
    const import_started = startImport(io);
    const wt = try bsys.alloc.create(worktree.WorkTree);
    errdefer bsys.alloc.destroy(wt);
    wt.init(dir);
    errdefer wt.deinit(io);
    const segment = try wt.loadfs(bsys);
    finishImport(io, import_started);
    return .{ .wt = wt, .segment = segment, .ro = bsys.import().ro() };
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
    // Import progress is CLI output. Tests drive this path (gitSource takes
    // the same code), and stderr written by a passing test is captured by the
    // build runner and reported as a phantom failure (see DEV.md).
    if (comptime builtin.is_test) return;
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

/// OutputOpts is the per-command decision on how a build reports itself: the
/// live tty job tree (stdout must be a tty, the terminal must not be dumb, and
/// `--no-tty` must be absent; colors additionally require NO_COLOR to be
/// unset), JSON Lines events on stdout (`--json`, which suppresses the tree),
/// or one changed job id per line (`job_ids`, set by commands that accept
/// `--no-tty`).
const OutputOpts = struct {
    enabled: bool,
    color: bool,
    json: bool = false,
    job_ids: bool = false,
};

/// outputOptions decides whether a command should render the live job tree.
fn outputOptions(io: std.Io, environ_map: anytype, args: []const [:0]const u8) OutputOpts {
    if (hasFlag(args, "--no-tty")) return .{ .enabled = false, .color = false };
    if (environ_map.get("TERM")) |term| {
        if (std.mem.eql(u8, term, "dumb")) return .{ .enabled = false, .color = false };
    }
    const is_tty = std.Io.File.stdout().isTty(io) catch false;
    const no_color = if (environ_map.get("NO_COLOR")) |v| v.len > 0 else false;
    return .{ .enabled = is_tty, .color = is_tty and !no_color };
}

/// applyJson switches a command's output to JSON Lines: the tty tree is
/// suppressed and the JSON reporter takes stdout.
fn applyJson(output: *OutputOpts, json: bool) void {
    output.json = json;
    if (json) output.enabled = false;
}

/// openSqliteExport opens and initializes the `--sqlite` export database, if
/// one was requested. A requested export that cannot be opened or initialized
/// is fatal: silently skipping it would leave the user with a build but no
/// export.
fn openSqliteExport(io: std.Io, alloc: std.mem.Allocator, dsn: ?[]const u8) !?*sqliteout.Exporter {
    const value = dsn orelse return null;
    return sqliteout.Exporter.init(alloc, io, value) catch |err| {
        std.log.err("--sqlite: cannot open or initialize \"{s}\": {s}", .{ value, @errorName(err) });
        return err;
    };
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

/// ParamSpec is one parsed parameter flag in the combined command-line env:
/// a secret spec (`--secret`/`--secrets`) or an HTTP client spec (`--http`).
const ParamSpec = union(enum) {
    secret: secrets_cmd.Spec,
    http: http_cmd.Spec,

    fn name(self: ParamSpec) []const u8 {
        return switch (self) {
            .secret => |spec| spec.name,
            .http => |spec| spec.name,
        };
    }
};

/// appendParamSpec appends one parsed parameter flag, rejecting a name that
/// was already supplied by an earlier secret or HTTP flag. This is the
/// earliest collision check: it runs while parsing argv, before any spec file
/// is read or compiled.
fn appendParamSpec(specs: *std.array_list.Managed(ParamSpec), spec: ParamSpec) !void {
    for (specs.items) |prior| {
        if (!std.mem.eql(u8, prior.name(), spec.name())) continue;
        return switch (prior) {
            .secret => switch (spec) {
                .secret => error.DuplicateSecretName,
                .http => error.DuplicateParamName,
            },
            .http => switch (spec) {
                .http => error.DuplicateHttpName,
                .secret => error.DuplicateParamName,
            },
        };
    }
    try specs.append(spec);
}

/// BuildArgs is parseBuildArgs's result: `build` and `build-git`'s flags and
/// their positional arguments (build-query patterns; for `build-git`, the
/// first positional is the ref). The slices are owned by the allocator passed
/// to parseBuildArgs.
const BuildArgs = struct {
    publish: bool = false,
    json: bool = false,
    no_tty: bool = false,
    sqlite_dsn: ?[]const u8 = null,
    env_specs: []const ParamSpec = &.{},
    positionals: []const []const u8 = &.{},
};

/// parseBuildArgs parses `build`/`build-git`'s arguments: the flags
/// (`--publish`, `--json`, `--sqlite DSN`, `--no-tty`, `--secret NAME:PATH`,
/// `--secrets NAME:PATH`, `--http NAME:PATH`) and every other argument as a
/// positional, in order. `--flag=value` is accepted too. Secret and http flags
/// may be repeated and mixed into one combined env; a duplicate within a kind
/// is error.DuplicateSecretName / error.DuplicateHttpName, and a secret/HTTP
/// name collision is error.DuplicateParamName. `--sqlite` takes exactly one
/// DSN.
fn parseBuildArgs(alloc: std.mem.Allocator, args: []const [:0]const u8) !BuildArgs {
    var out = BuildArgs{};
    var env_specs = std.array_list.Managed(ParamSpec).init(alloc);
    errdefer env_specs.deinit();
    var positionals = std.array_list.Managed([]const u8).init(alloc);
    errdefer positionals.deinit();

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--publish")) {
            out.publish = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--json")) {
            out.json = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--sqlite")) {
            i += 1;
            if (i >= args.len) return error.MissingSqliteDsn;
            if (args[i].len == 0) return error.EmptySqliteDsn;
            if (out.sqlite_dsn != null) return error.DuplicateSqliteDsn;
            out.sqlite_dsn = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--sqlite=")) {
            const dsn = arg["--sqlite=".len..];
            if (dsn.len == 0) return error.EmptySqliteDsn;
            if (out.sqlite_dsn != null) return error.DuplicateSqliteDsn;
            out.sqlite_dsn = dsn;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-tty")) {
            out.no_tty = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--secret") or std.mem.eql(u8, arg, "--secrets")) {
            const map = std.mem.eql(u8, arg, "--secrets");
            i += 1;
            if (i >= args.len) return error.MissingSecretValue;
            try appendParamSpec(&env_specs, .{ .secret = try secrets_cmd.parseSpec(args[i], map) });
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--secrets=")) {
            try appendParamSpec(&env_specs, .{ .secret = try secrets_cmd.parseSpec(arg["--secrets=".len..], true) });
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--secret=")) {
            try appendParamSpec(&env_specs, .{ .secret = try secrets_cmd.parseSpec(arg["--secret=".len..], false) });
            continue;
        }
        if (std.mem.eql(u8, arg, "--http")) {
            i += 1;
            if (i >= args.len) return error.MissingHttpValue;
            try appendParamSpec(&env_specs, .{ .http = try http_cmd.parseSpec(args[i]) });
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--http=")) {
            try appendParamSpec(&env_specs, .{ .http = try http_cmd.parseSpec(arg["--http=".len..]) });
            continue;
        }
        try positionals.append(arg);
    }
    if (out.json and out.no_tty) return error.ConflictingOutputFlags;
    out.env_specs = try env_specs.toOwnedSlice();
    out.positionals = try positionals.toOwnedSlice();
    return out;
}

/// loadEnv loads the combined command-line parameter env for a build: one
/// Param per secret or HTTP flag, in argv order. Only a publish build consumes
/// them, so a plain build warns and ignores them (keeping its build task, and
/// so the whole-build cache key, free of port tokens and specs). Names must be
/// unique across both kinds; parseBuildArgs rejects collisions while parsing,
/// and this checks again before loading anything. `config_path` is the config
/// directory `@` specs resolve against. Loader failures are already reported;
/// the caller exits non-zero.
fn loadEnv(system: *sys.System, alloc: std.mem.Allocator, publish: bool, specs: []const ParamSpec, config_path: []const u8) ![]const exec.want_exec.Param {
    if (specs.len == 0) return &.{};
    if (!publish) {
        var has_secret = false;
        var has_http = false;
        for (specs) |spec| switch (spec) {
            .secret => has_secret = true,
            .http => has_http = true,
        };
        if (has_secret) std.log.warn("build: --secret/--secrets are only used with --publish; ignoring", .{});
        if (has_http) std.log.warn("build: --http is only used with --publish; ignoring", .{});
        return &.{};
    }
    for (specs, 0..) |spec, i| {
        for (specs[0..i]) |prior| {
            if (std.mem.eql(u8, prior.name(), spec.name())) return error.DuplicateParamName;
        }
    }
    var out = std.array_list.Managed(exec.want_exec.Param).init(alloc);
    errdefer {
        for (out.items) |param| switch (param.value) {
            .secret => |port| system.drop_port(port),
            .http => |client_spec| http_cmd.unload(alloc, client_spec),
        };
        out.deinit();
    }
    for (specs) |spec| switch (spec) {
        .secret => |secret_spec| {
            const port = try secrets_cmd.load(system, alloc, secret_spec, config_path);
            errdefer system.drop_port(port);
            try out.append(.{ .name = secret_spec.name, .value = .{ .secret = port } });
        },
        .http => |http_spec| {
            const client_spec = try http_cmd.load(system, alloc, http_spec, config_path);
            errdefer http_cmd.unload(alloc, client_spec);
            try out.append(.{ .name = http_spec.name, .value = .{ .http = client_spec } });
        },
    };
    return try out.toOwnedSlice();
}

/// unloadEnv drops every loaded capability in the combined env.
fn unloadEnv(system: *sys.System, alloc: std.mem.Allocator, params: []const exec.want_exec.Param) void {
    for (params) |param| switch (param.value) {
        .secret => |port| system.drop_port(port),
        .http => |client_spec| http_cmd.unload(alloc, client_spec),
    };
}

/// printBuildUsage reports a build/build-git argument error with usage.
fn printBuildUsage(io: std.Io, program_name: []const u8, err: anyerror) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.init(.stderr(), io, &buf);
    const w = &fw.interface;
    const reason = switch (err) {
        error.ConflictingOutputFlags => "--json and --no-tty are mutually exclusive",
        error.MissingSqliteDsn => "--sqlite needs a DSN: a database path, file: URI, or :memory:",
        error.EmptySqliteDsn => "--sqlite DSN must not be empty",
        error.DuplicateSqliteDsn => "--sqlite may only be supplied once",
        error.MissingSecretValue => "--secret/--secrets need a value: NAME:PATH",
        error.SecretSpecMissingColon => "secret flags take NAME:PATH",
        error.SecretNameEmpty => "the secret name before ':' must not be empty",
        error.SecretPathEmpty => "the secret path after ':' must not be empty",
        error.DuplicateSecretName => "a secret name was supplied twice",
        error.MissingHttpValue => "--http needs a value: NAME:PATH",
        error.HttpSpecMissingColon => "--http takes NAME:PATH",
        error.HttpNameEmpty => "the http session name before ':' must not be empty",
        error.HttpPathEmpty => "the http session path after ':' must not be empty",
        error.DuplicateHttpName => "an http session name was supplied twice",
        error.DuplicateParamName => "a parameter name was supplied more than once (across --secret/--secrets/--http)",
        else => "invalid arguments",
    };
    try w.print("error: {s}\n\n", .{reason});
    try w.print("usage: {s} build [path...] [--publish] [--json|--no-tty] [--sqlite DSN] [--secret NAME:PATH] [--secrets NAME:PATH] [--http NAME:PATH]\n", .{program_name});
    try w.print("       {s} build-git [ref] [path...] [--publish] [--json|--no-tty] [--sqlite DSN] [--secret NAME:PATH] [--secrets NAME:PATH] [--http NAME:PATH]\n", .{program_name});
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
fn startReporter(bys: *sys.System, root: *sys.Job, started_ms: i128, opts: OutputOpts) ?*tui.Reporter {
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

/// buildForQuery runs the workspace (or, when `git_ref` is set, the Git tree of
/// that revision with its GitInfo metadata) build over `query` and returns its
/// output tree, for the read-only `ls`/`cat`/`export` commands. Build failures
/// exit non-zero, matching `want build`. A tty build renders the live job tree
/// on stdout and erases it before the caller writes the query's output. The
/// read-only commands never publish, so sinks do not run. When `sqlite` is
/// set, job transitions are also recorded in its database.
fn buildForQuery(io: std.Io, dir: std.Io.Dir, alloc: std.mem.Allocator, bys: *sys.System, output: OutputOpts, query: []const want.PathSet, git_ref: ?[]const u8, sqlite: ?*sqliteout.Exporter) !want.wantfs.Segment {
    const rw = bys.store.rw();
    if (git_ref) |ref| {
        const git_src = try gitSourceOrExit(io, alloc, dir, bys, ref, "--git");
        const metadata = try want.gitMetadata(io, rw.wo(), git_src.info);
        var out = try runBuild(bys, alloc, git_src.source, query, false, &.{}, output, metadata, sqlite);
        defer out.modcfg.deinit(alloc);
        return want.wantfs.merge(io, alloc, rw, &.{ out.srcfs, out.outfs });
    }

    var ws = try openWorkspace(io, dir, bys);
    defer ws.deinit(io, bys.alloc);

    var out = try runBuild(bys, alloc, ws.source(), query, false, &.{}, output, null, sqlite);
    defer out.modcfg.deinit(alloc);
    // A query sees the whole built module: the original files overlaid with
    // the files the build produced (the two are disjoint).
    return want.wantfs.merge(io, alloc, rw, &.{ out.srcfs, out.outfs });
}

/// fileQuery returns the build query that produces the file at `path`: a unit
/// spec, so only the targets whose output could be that file run. The
/// original files stay readable whatever the query is: the build overlays
/// them.
fn fileQuery(alloc: std.mem.Allocator, path: []const u8) ![]want.PathSet {
    const out = try alloc.alloc(want.PathSet, 1);
    errdefer alloc.free(out);
    out[0] = .{ .unit = try alloc.dupe(u8, path) };
    return out;
}

/// listQuery returns the build query for listing `path`'s children: a prefix
/// spec over the path's subtree, so only the targets that could add entries
/// under it run. An empty path lists the whole tree, which every target can
/// add to.
fn listQuery(alloc: std.mem.Allocator, path: []const u8) ![]want.PathSet {
    const out = try alloc.alloc(want.PathSet, 1);
    errdefer alloc.free(out);
    if (path.len == 0) {
        out[0] = .all;
        return out;
    }
    const prefix = if (std.mem.endsWith(u8, path, "/"))
        try alloc.dupe(u8, path)
    else
        try std.fmt.allocPrint(alloc, "{s}/", .{path});
    out[0] = .{ .prefix = prefix };
    return out;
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
        err == error.MissingAllow;
}

/// runBuild spawns the workspace build for `source` as a root want.build job
/// via want.launch (so the WANT's `.budget`, clamped to the root budget, sets
/// the job's ceiling), reports it while it runs (the live tty job tree, or the
/// JSON Lines event stream when `output.json` is set), and returns the build's
/// Output.
/// `query` selects the targets to build (empty selects the whole plan);
/// `publish` makes the build run the plan's sinks once it is green; `params`
/// are the combined named capabilities a publish build may grant to the files
/// a WANT `.allow` grant matches; `metadata` is the build's metadata namespace
/// (null for a workspace build's empty namespace; `build-git` passes the
/// source revision's GitInfo). Build failures the builder has already reported
/// exit non-zero with the frozen tree left on screen; any other error
/// propagates to the caller. Outputs stay in the store; nothing is
/// materialized on disk. When `sqlite` is set, job transitions are also
/// recorded in its database.
fn runBuild(system: *sys.System, alloc: std.mem.Allocator, source: run_cmd.Source, query: []const want.PathSet, publish: bool, params: []const exec.want_exec.Param, output: OutputOpts, metadata: ?myccanon.NS, sqlite: ?*sqliteout.Exporter) !want.Output {
    const io = system.io;
    const rw = system.store.rw();
    const started_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();

    const md = metadata orelse try myccanon.makeNS(io, rw.wo(), &.{});
    try cache_ports.registerStdlibCachePorts(system);
    const spawned = try want.launch(system, source.segment, query, publish, params, md);
    const job = spawned[1];

    const rep = if (output.json) null else startReporter(system, job, started_ms, output);
    defer deinitReporter(rep);
    const jrep: ?*jsonout.Reporter = if (output.json) jsonout.Reporter.start(system.alloc, io, system, job, .stdout()) catch |err| {
        std.log.err("build: json output unavailable: {s}", .{@errorName(err)});
        std.process.exit(1);
    } else null;
    defer deinitJsonReporter(jrep);
    const sqlite_writer: ?*sqliteout.Writer = if (sqlite) |exporter| &exporter.writer else null;
    const id_file: ?std.Io.File = if (output.job_ids) .stdout() else null;
    const srep: ?*sqliteout.Reporter = if (sqlite_writer != null or id_file != null) sqliteout.Reporter.start(system.alloc, io, sqlite_writer, id_file, job) catch |err| {
        std.log.err("build: progress output unavailable: {s}", .{@errorName(err)});
        std.process.exit(1);
    } else null;
    defer deinitSqliteReporter(srep);

    const res = job.await() catch |err| {
        finishReporter(rep, .failed);
        finishJsonReporter(jrep);
        finishSqliteReporter(srep);
        printFailedLogs(system, job, logFile(output));
        if (isBuildFailure(err)) std.process.exit(1);
        return err;
    };
    switch (res) {
        .ok => |ok| {
            finishReporter(rep, .ok);
            // The reporter's final sweep is what replays a build the polls
            // never saw (e.g. a whole-tree cache hit): it must run before the
            // command returns, and before stdout is used for anything else.
            finishJsonReporter(jrep);
            finishSqliteReporter(srep);
            // The live region is erased on success; its import lines sit
            // directly above the erased region, so take them with it.
            if (rep != null) eraseImportLines(io);
            return try system.unwrapAnyValue(want.Output, io, alloc, ok.value);
        },
        .err => |val| {
            // Erase the live region first, then emit the failure summary and
            // each failed job's logs above it, so they stay in scrollback.
            finishReporter(rep, .failed);
            finishJsonReporter(jrep);
            finishSqliteReporter(srep);
            logJobFailure(system, val);
            printFailedLogs(system, job, logFile(output));
            std.process.exit(1);
        },
    }
}

/// logFile is where a failed build's log dump goes: stdout below the erased
/// tty region, or stderr when stdout carries JSONL (which must stay parseable).
fn logFile(output: OutputOpts) std.Io.File {
    return if (output.json) .stderr() else .stdout();
}

/// finishJsonReporter ends the JSON reporter (final replay sweep + flush)
/// without freeing it; deinitJsonReporter does that later.
fn finishJsonReporter(jrep: ?*jsonout.Reporter) void {
    if (jrep) |r| r.finish();
}

fn deinitJsonReporter(jrep: ?*jsonout.Reporter) void {
    if (jrep) |r| r.deinit();
}

fn finishSqliteReporter(rep: ?*sqliteout.Reporter) void {
    if (rep) |r| r.finish();
}

fn deinitSqliteReporter(rep: ?*sqliteout.Reporter) void {
    if (rep) |r| r.deinit();
}

/// logJobFailure logs a failed build's err payload in human-readable form.
/// Known payloads (spore compile diagnostics, plain Failure, string) are
/// rendered; anything else is reported generically rather than dumped.
fn logJobFailure(system: *sys.System, val: myc.AnyValue) void {
    const ro = system.store.rw().ro();
    var out: std.Io.Writer.Allocating = .init(system.alloc);
    defer out.deinit();
    if (spore.renderTaskFailure(system.io, system.alloc, ro, val, &out.writer, .{}) catch false) {
        const text = std.mem.trim(u8, out.written(), " \t\r\n");
        if (text.len == 0) {
            std.log.err("build failed", .{});
        } else {
            std.log.err("build failed:\n{s}", .{text});
        }
        return;
    }
    std.log.err("build failed", .{});
}

/// printFailedLogs prints the logs of every failing branch of the build tree
/// rooted at `root`, after the live region has been erased (or to `file`:
/// stderr under `--json`, so the JSONL on stdout stays parseable). A branch is
/// dumped from its deepest failed job down: the job whose error surfaced (a target's
/// mvm.apply job) usually holds no logs, while the child that ran the failing
/// container does -- and a non-zero container exit is an ok Result, so the logs
/// belong to a job that did not fail itself. Successful branches are not
/// printed, and a job with no logs prints nothing. Best-effort: a log that
/// cannot be read is skipped.
fn printFailedLogs(system: *sys.System, root: *sys.Job, file: std.Io.File) void {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.Writer.init(file, system.io, &buffer);
    dumpFailedLogs(system.io, system.alloc, root, &writer.interface) catch {};
    writer.interface.flush() catch {};
}

/// dumpFailedLogs is printFailedLogs against an explicit writer: it collects
/// each failing branch's deepest failed job and prints that job's subtree logs.
fn dumpFailedLogs(io: std.Io, alloc: std.mem.Allocator, root: *sys.Job, w: *std.Io.Writer) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var origins: std.ArrayListUnmanaged(*sys.Job) = .empty;
    _ = try collectFailureOrigins(io, a, root, &origins);

    const ro = root.system.store.rw().ro();
    for (origins.items) |job| {
        try joblogs.printSubtree(io, a, job, null, w);
        try printJobFailure(io, a, ro, job, w);
    }
    if (origins.items.len > 0) {
        try w.print("--- end of failure logs ({d} job(s)) ---\n", .{origins.items.len});
    }
}

/// printJobFailure writes a failed job's error payload in human-readable form
/// when it has one, so a failure carried in the result (not a log stream) is
/// still visible. A spore CompileFailure renders as source diagnostics; other
/// known Failure/string payloads render as their message. Unrecognized
/// structured values are not pretty-printed.
///
/// A compile child job can carry an unqualified file name (an anonymous
/// script, or a package member without its package prefix). Walk up the failed
/// chain to prefer an ancestor's fully qualified failure when there is one.
fn printJobFailure(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, job: *sys.Job, w: *std.Io.Writer) !void {
    var cur: ?*sys.Job = job;
    var best_compile: ?myc.AnyValue = null;
    var fallback: ?myc.AnyValue = null;
    var steps: usize = 0;
    while (cur) |j| : (cur = j.parent) {
        if (steps >= 8) break;
        steps += 1;
        const info = j.info();
        const d = switch (info.state) {
            .done => |d| d,
            else => break,
        };
        const res = d.result catch |err| {
            try w.print("error: {s}\n", .{@errorName(err)});
            return;
        };
        const val = switch (res) {
            .ok => break,
            .err => |v| v,
        };
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        if (!(try spore.renderTaskFailure(io, alloc, ro, val, &out.writer, .{}))) continue;
        const text = std.mem.trim(u8, out.written(), " \t\r\n");
        if (text.len == 0) continue;
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const is_compile_failure = if (exec.task_marshaller.unwrapAnyValue(spore.CompileFailure, io, arena.allocator(), ro, val)) |_| true else |_| false;
        if (is_compile_failure) {
            // Prefer the outermost compile failure (its session has qualified
            // the source file names) but keep climbing in case a plan failure
            // carries the rendered diagnostics.
            best_compile = val;
            if (std.mem.indexOf(u8, text, "<spore>:") != null) {
                if (fallback == null) fallback = val;
            }
            continue;
        }
        if (std.mem.indexOf(u8, text, "<spore>:") != null) {
            if (fallback == null) fallback = val;
            continue;
        }
        try w.print("error: {s}\n", .{text});
        return;
    }
    if (best_compile orelse fallback) |val| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        if (try spore.renderTaskFailure(io, alloc, ro, val, &out.writer, .{})) {
            const text = std.mem.trim(u8, out.written(), " \t\r\n");
            if (text.len > 0) {
                try w.print("error: {s}\n", .{text});
                return;
            }
        }
    }
    try w.writeAll("error: job failed\n");
}

/// collectFailureOrigins appends every failed job with no failed descendant
/// (the deepest failed job of each failing branch) to `out`, in DFS order, and
/// reports whether `job`'s subtree contains a failure.
fn collectFailureOrigins(io: std.Io, alloc: std.mem.Allocator, job: *sys.Job, out: *std.ArrayListUnmanaged(*sys.Job)) !bool {
    const self_failed = jobFailed(job);

    // Snapshot the children under the lock; the list grows while descendants
    // run, but a failed build is quiescent by the time this walks it.
    job.children_lock.lockUncancelable(io);
    const ch = job.children;
    const n = if (ch) |c| c.jobs.items.len else 0;
    const kids = try alloc.alloc(*sys.Job, n);
    if (ch) |c| @memcpy(kids, c.jobs.items);
    job.children_lock.unlock(io);

    var child_failed = false;
    for (kids) |kid| {
        if (try collectFailureOrigins(io, alloc, kid, out)) child_failed = true;
    }
    if (self_failed and !child_failed) try out.append(alloc, job);
    return self_failed or child_failed;
}

/// jobFailed reports whether a job's outcome is a failure: an err Result (a
/// marshalled application error) or a system error that faulted the job.
fn jobFailed(job: *sys.Job) bool {
    const info = job.info();
    return switch (info.state) {
        .spawned, .running => false,
        .done => |d| {
            const res = d.result catch return true;
            return switch (res) {
                .ok => false,
                .err => true,
            };
        },
    };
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
/// gitSourceOrExit wraps gitSource for the CLI commands: repository/revision
/// errors are reported with the command name and exit non-zero.
fn gitSourceOrExit(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, system: *sys.System, ref: []const u8, label: []const u8) !GitSource {
    return gitSource(io, alloc, dir, system, ref) catch |err| switch (err) {
        error.NotAGitRepository => {
            std.log.err("{s}: current directory is not a git repository", .{label});
            std.process.exit(1);
        },
        error.UnknownRevision => {
            std.log.err("{s}: unknown revision '{s}'", .{ label, ref });
            std.process.exit(1);
        },
        else => return err,
    };
}

fn gitSource(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, system: *sys.System, ref: []const u8) !GitSource {
    const gitimp = try system.gitImporter(dir, worktree.gitFilter());
    const commit_id = try gitimp.repo.resolve(io, alloc, ref);

    var hex_buf: [git.MAX_HEX_LEN]u8 = undefined;
    const hex = commit_id.hex(&hex_buf);
    std.log.info("build-git: importing {s}...", .{hex});
    const import_started = startImport(io);
    const segment = try gitimp.importCommit(io, alloc, commit_id);
    finishImport(io, import_started);
    std.log.info("build-git: imported {d} entries", .{segment.index.cumm_count});

    const refs = try gitimp.repo.refsPointingAt(io, alloc, commit_id);
    const tags = try gitimp.repo.tagsPointingAt(io, alloc, commit_id);

    const rw = system.store.rw();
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

    try git.runCmd(io, std.testing.allocator, repo_tmp.dir, &.{ "git", "init", "-q" });
    try repo_tmp.dir.writeFile(io, .{ .sub_path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}\n" });
    try repo_tmp.dir.writeFile(io, .{ .sub_path = "input.txt", .data = "hi from git\n" });
    try repo_tmp.dir.writeFile(io, .{ .sub_path = "hello.txt.want", .data = gitUnitSnippet });
    try git.runCmd(io, std.testing.allocator, repo_tmp.dir, &.{ "git", "add", "." });
    try git.runCmd(io, std.testing.allocator, repo_tmp.dir, &.{
        "git",            "-c",     "user.email=test@example.com", "-c",
        "user.name=Test", "commit", "-q",                          "-m",
        "init",
    });
    // A branch and a tag both point at the commit, so the GitInfo must list
    // them.
    try git.runCmd(io, std.testing.allocator, repo_tmp.dir, &.{ "git", "branch", "meta-test" });
    try git.runCmd(io, std.testing.allocator, repo_tmp.dir, &.{ "git", "tag", "meta-v1" });
    try git.runCmd(io, std.testing.allocator, repo_tmp.dir, &.{
        "git", "-c", "user.email=test@example.com", "-c", "user.name=Test", "tag", "-a", "meta-annotated", "-m", "annotated",
    });

    // The imported tree, the System, and its jobs live in an arena: the build
    // machinery is still growing its deinit story, so its allocations must not
    // read as the testing allocator's leaks.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var state_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer state_tmp.cleanup();
    var system = try sys.System.initTest(state_tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    // The git-imported tree is the build source, and the resolved GitInfo is
    // the build's metadata. The build runs as a root want.build job, driven
    // directly here so failures surface as errors (rather than runBuild's CLI
    // exit).
    const git_src = try gitSource(io, alloc, repo_tmp.dir, &system, "HEAD");
    const rw = system.store.rw();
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

    // An annotated tag resolves to the commit it tags, not the tag object, so
    // build-git can import the commit's tree.
    const tagged_src = try gitSource(io, alloc, repo_tmp.dir, &system, "meta-annotated");
    try std.testing.expectEqual(git_src.info.commit_id, tagged_src.info.commit_id);
    try std.testing.expectEqualStrings("meta-annotated", tagged_src.info.initial_ref);

    const metadata = try want.gitMetadata(io, rw.wo(), git_src.info);
    const spawned = try want.launch(&system, git_src.source.segment, &.{}, false, &.{}, metadata);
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
    var system = try sys.System.initTest(state_tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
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

test "parseInspectArgs parses --git REF and keeps the positional path" {
    try std.testing.expectEqualStrings("dist", (try parseInspectArgs(&[_][:0]const u8{"dist"})).path.?);

    const git_path = try parseInspectArgs(&[_][:0]const u8{ "--git", "HEAD", "dist" });
    try std.testing.expectEqualStrings("HEAD", git_path.git_ref.?);
    try std.testing.expectEqualStrings("dist", git_path.path.?);

    const joined = try parseInspectArgs(&[_][:0]const u8{ "dist", "--git=release/v1", "--no-tty" });
    try std.testing.expectEqualStrings("release/v1", joined.git_ref.?);
    try std.testing.expectEqualStrings("dist", joined.path.?);

    const no_path = try parseInspectArgs(&[_][:0]const u8{ "--git", "HEAD" });
    try std.testing.expectEqualStrings("HEAD", no_path.git_ref.?);
    try std.testing.expect(no_path.path == null);

    try std.testing.expectError(error.MissingGitRef, parseInspectArgs(&[_][:0]const u8{"--git"}));
    try std.testing.expectError(error.MissingGitRef, parseInspectArgs(&[_][:0]const u8{"--git="}));
    try std.testing.expectError(error.DuplicateGitRef, parseInspectArgs(&[_][:0]const u8{ "--git", "HEAD", "--git", "main" }));
}

test "fileQuery and listQuery scope the read-only builds to the path" {
    const alloc = std.testing.allocator;
    const Tag = std.meta.Tag(want.PathSet);

    // cat reads one file: a unit spec, so only its producer runs.
    const file = try fileQuery(alloc, "build/crosvm");
    defer {
        for (file) |*spec| spec.destroy(alloc);
        alloc.free(file);
    }
    try std.testing.expectEqual(@as(usize, 1), file.len);
    try std.testing.expectEqual(Tag.unit, std.meta.activeTag(file[0]));
    try std.testing.expectEqualStrings("build/crosvm", file[0].unit);
    try std.testing.expect(!file[0].contains("build/crosvm/"));

    // ls lists a directory's children: a prefix spec over its subtree.
    const list = try listQuery(alloc, "build");
    defer {
        for (list) |*spec| spec.destroy(alloc);
        alloc.free(list);
    }
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqual(Tag.prefix, std.meta.activeTag(list[0]));
    try std.testing.expectEqualStrings("build/", list[0].prefix);
    try std.testing.expect(list[0].contains("build/crosvm"));
    try std.testing.expect(!list[0].contains("stdlib"));

    // ls with no path lists the root: every target can add to it.
    const root = try listQuery(alloc, "");
    defer alloc.free(root);
    try std.testing.expectEqual(@as(usize, 1), root.len);
    try std.testing.expectEqual(Tag.all, std.meta.activeTag(root[0]));
}

test "formatImportMs renders seconds with millisecond precision" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("1.234", formatImportMs(&buf, 1234));
    try std.testing.expectEqualStrings("0.041", formatImportMs(&buf, 41));
    try std.testing.expectEqualStrings("61.000", formatImportMs(&buf, 61_000));
}

test "dumpFailedLogs prints a failed job's log streams" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    // An unknown op finishes the job as a system-error failure; no executor
    // runs, so the test stays hermetic.
    const rw = system.store.rw();
    const op_name = try myccanon.SmallString.init("no.such.op");
    const input = try zigcelium.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "in"));
    const spawned = try system.spawn(rw.ro(), .{ .op_name = op_name, .input = input });
    const job = spawned[1];
    _ = job.await() catch {};

    // Write a log stream, as a failing op (a container's stderr) would.
    const lw = job.openLog(sys.logName("stderr"));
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

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    // The parent fails while its child succeeds -- the shape of a failed
    // target whose container exited non-zero: the compiler output is in the
    // child's logs, not the failed job's.
    const rw = system.store.rw();
    const bad_op = try myccanon.SmallString.init("no.such.op");
    const input = try zigcelium.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "in"));

    // The parent is not started until its child is done: a job that has an
    // outcome accepts no children, and the child must succeed before the
    // parent fails.
    const parent = try system.alloc.create(sys.Job);
    parent.* = try sys.Job.init(&system, null, .init(parent, sys.Job.setupDir), rw.ro(), .{ .op_name = bad_op, .input = input }, sys.FQJobID.init(io), try sys.hostCost());
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }

    const ok_op = try myccanon.SmallString.init("mvm.identity");
    const child_id = try parent.spawn(.{ .op_name = ok_op, .input = input }, try sys.hostCost());
    const child = try parent.getChild(child_id);
    try child.start();
    _ = try child.await();

    // Record the parent as failed; a system error (cancellation) faults it the
    // same way an op that never ran would.
    parent.cancel();

    const lw = child.openLog(sys.logName("stderr"));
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

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const op_name = try myccanon.SmallString.init("mvm.identity");
    const input = try zigcelium.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "in"));
    const spawned = try system.spawn(rw.ro(), .{ .op_name = op_name, .input = input });
    const job = spawned[1];
    _ = try job.await();

    // A successful job's logs are not failure output.
    const lw = job.openLog(sys.logName("stderr"));
    try lw.file_writer.interface.writeAll("not a failure\n");

    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    try dumpFailedLogs(io, alloc, job, &out.writer);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "dumpFailedLogs renders spore compile diagnostics instead of raw values" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.putFile(io, "mod/app.sp", 0o100644, ".bad = missing\n");
    const root = try w.flush(io);

    const task = exec.spore.BuildTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "mod" };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(exec.spore.OP_BUILD),
        .input = try exec.task_marshaller.makeAnyValue(exec.spore.BuildTask, io, rw.wo(), task),
    };
    const spawned = try system.spawn(rw.ro(), stask);
    _ = spawned[1].await() catch {};

    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    try dumpFailedLogs(io, alloc, spawned[1], &out.writer);

    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "mod/app.sp:1:") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "undefined symbol") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ".bad = missing") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "0x") == null);
}

test "parseBuildArgs parses flags, secrets, and positionals" {
    const alloc = std.testing.allocator;
    const args = [_][:0]const u8{
        "build/*",
        "--publish",
        "--json",
        "--secret",
        "CLOUDFLARE_API_TOKEN:~/.cf/token",
        "--secrets=cloudflare:/secrets/cloudflare.sp",
        "*.pb.go",
    };
    const parsed = try parseBuildArgs(alloc, &args);
    defer alloc.free(parsed.env_specs);
    defer alloc.free(parsed.positionals);

    try std.testing.expect(parsed.publish);
    try std.testing.expect(parsed.json);
    try std.testing.expectEqual(@as(usize, 2), parsed.positionals.len);
    try std.testing.expectEqualStrings("build/*", parsed.positionals[0]);
    try std.testing.expectEqualStrings("*.pb.go", parsed.positionals[1]);

    try std.testing.expectEqual(@as(usize, 2), parsed.env_specs.len);
    const raw_secret = parsed.env_specs[0].secret;
    try std.testing.expectEqualStrings("CLOUDFLARE_API_TOKEN", raw_secret.name);
    try std.testing.expectEqualStrings("~/.cf/token", raw_secret.path);
    try std.testing.expect(!raw_secret.map);
    const map_secret = parsed.env_specs[1].secret;
    try std.testing.expectEqualStrings("cloudflare", map_secret.name);
    try std.testing.expectEqualStrings("/secrets/cloudflare.sp", map_secret.path);
    try std.testing.expect(map_secret.map);
}

test "parseBuildArgs accepts --sqlite with a DSN in both forms" {
    const alloc = std.testing.allocator;

    const separated = [_][:0]const u8{ "--sqlite", "file:/tmp/export.db", "build/*" };
    const parsed_separated = try parseBuildArgs(alloc, &separated);
    defer alloc.free(parsed_separated.positionals);
    try std.testing.expectEqualStrings("file:/tmp/export.db", parsed_separated.sqlite_dsn.?);
    try std.testing.expectEqual(@as(usize, 1), parsed_separated.positionals.len);

    const joined = [_][:0]const u8{"--sqlite=:memory:"};
    const parsed_joined = try parseBuildArgs(alloc, &joined);
    defer alloc.free(parsed_joined.positionals);
    try std.testing.expectEqualStrings(":memory:", parsed_joined.sqlite_dsn.?);

    try std.testing.expectError(error.MissingSqliteDsn, parseBuildArgs(alloc, &[_][:0]const u8{"--sqlite"}));
    try std.testing.expectError(error.EmptySqliteDsn, parseBuildArgs(alloc, &[_][:0]const u8{"--sqlite="}));
    try std.testing.expectError(error.DuplicateSqliteDsn, parseBuildArgs(alloc, &[_][:0]const u8{ "--sqlite=a", "--sqlite=b" }));
}

test "parseBuildArgs parses --no-tty and rejects it with --json" {
    const alloc = std.testing.allocator;
    const args = [_][:0]const u8{"--no-tty"};
    const parsed = try parseBuildArgs(alloc, &args);
    defer alloc.free(parsed.env_specs);
    defer alloc.free(parsed.positionals);
    try std.testing.expect(parsed.no_tty);
    try std.testing.expect(!parsed.json);

    try std.testing.expectError(
        error.ConflictingOutputFlags,
        parseBuildArgs(alloc, &[_][:0]const u8{ "--json", "--no-tty" }),
    );
}

test "parseBuildArgs rejects a secret flag without a value" {
    const alloc = std.testing.allocator;
    const args = [_][:0]const u8{"--secret"};
    try std.testing.expectError(error.MissingSecretValue, parseBuildArgs(alloc, &args));
}

test "parseBuildArgs rejects a duplicate secret name" {
    const alloc = std.testing.allocator;
    const args = [_][:0]const u8{
        "--secret", "TOKEN:/a", "--secrets", "TOKEN:/b",
    };
    try std.testing.expectError(error.DuplicateSecretName, parseBuildArgs(alloc, &args));
}

test "parseBuildArgs rejects a secret and http name collision" {
    const alloc = std.testing.allocator;
    const args = [_][:0]const u8{
        "--secret", "api:/a", "--http", "api:/b",
    };
    try std.testing.expectError(error.DuplicateParamName, parseBuildArgs(alloc, &args));

    const reverse = [_][:0]const u8{
        "--http", "api:/b", "--secret", "api:/a",
    };
    try std.testing.expectError(error.DuplicateParamName, parseBuildArgs(alloc, &reverse));
}

test "parseBuildArgs keeps secrets and http in one ordered env" {
    const alloc = std.testing.allocator;
    const args = [_][:0]const u8{
        "--secret",              "TOKEN:/a",
        "--http",                "api:/http.sp",
        "--secrets=map:/map.sp",
    };
    const parsed = try parseBuildArgs(alloc, &args);
    defer alloc.free(parsed.env_specs);
    defer alloc.free(parsed.positionals);
    try std.testing.expectEqual(@as(usize, 3), parsed.env_specs.len);
    try std.testing.expectEqualStrings("TOKEN", parsed.env_specs[0].name());
    try std.testing.expectEqualStrings("api", parsed.env_specs[1].name());
    try std.testing.expectEqualStrings("map", parsed.env_specs[2].name());
    try std.testing.expect(parsed.env_specs[1] == .http);
    try std.testing.expect(parsed.env_specs[2] == .secret);
}

test "parseGenerateArgs requires a pattern and parses flags" {
    const alloc = std.testing.allocator;
    const args = [_][:0]const u8{ "*.pb.go", "--json", "build/*" };
    const parsed = try parseGenerateArgs(alloc, &args);
    defer alloc.free(parsed.positionals);

    try std.testing.expect(parsed.json);
    try std.testing.expect(!parsed.no_tty);
    try std.testing.expectEqual(@as(usize, 2), parsed.positionals.len);
    try std.testing.expectEqualStrings("*.pb.go", parsed.positionals[0]);
    try std.testing.expectEqualStrings("build/*", parsed.positionals[1]);

    // Generate must be told what to write, and does not take build's other
    // flags.
    try std.testing.expectError(error.MissingQuery, parseGenerateArgs(alloc, &[_][:0]const u8{}));
    try std.testing.expectError(error.UnknownFlag, parseGenerateArgs(alloc, &[_][:0]const u8{"--publish"}));
    try std.testing.expectError(
        error.ConflictingOutputFlags,
        parseGenerateArgs(alloc, &[_][:0]const u8{ "--json", "--no-tty", "*.pb.go" }),
    );
}

test "generatedPathUnsafe rejects absolute and parent-relative paths" {
    try std.testing.expect(!generatedPathUnsafe("src/a.pb.go"));
    try std.testing.expect(!generatedPathUnsafe("a..b/c"));
    try std.testing.expect(generatedPathUnsafe(""));
    try std.testing.expect(generatedPathUnsafe("/etc/passwd"));
    try std.testing.expect(generatedPathUnsafe("../escape"));
    try std.testing.expect(generatedPathUnsafe("a/../b"));
}

/// treeSegment posts a synthetic wantfs tree into `rw`: each path is a
/// regular file (with the byte "x"), or a directory entry when it ends in
/// "/". Paths must be in strict path order.
fn treeSegment(io: std.Io, alloc: std.mem.Allocator, rw: stores.RW, paths: []const []const u8) !wantfs.Segment {
    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    for (paths) |path| {
        if (std.mem.endsWith(u8, path, "/")) {
            try w.startFile(io, path, 0o040000 | 0o755);
        } else {
            try w.putFile(io, path, 0o100644, "x");
        }
    }
    return (try w.flush(io)).clone(alloc);
}

/// emptySegment posts an empty tree into `rw` and returns its Segment.
fn emptySegment(io: std.Io, alloc: std.mem.Allocator, rw: stores.RW) !wantfs.Segment {
    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    return (try w.flush(io)).clone(alloc);
}

test "writeSet selects query-matched derived files and materializes them" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();
    const rw = system.store.rw();

    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.startFile(io, "src/", 0o040000 | 0o755);
    try w.putFile(io, "src/a.pb.go", 0o100644, "package a\n");
    try w.putFile(io, "src/b.txt", 0o100644, "b\n");
    const outfs = try w.flush(io);

    var query = [_]want.PathSet{try want.PathSet.parse(alloc, "*.pb.go")};
    defer query[0].destroy(alloc);
    var files = std.array_list.Managed(GeneratedFile).init(alloc);
    defer {
        for (files.items) |f| alloc.free(f.path);
        files.deinit();
    }
    const tree = try writeSet(io, alloc, rw, outfs, &query, &files);
    defer tree.deinit(alloc);

    // The directory entry and the non-matching file are not written; the
    // matching file is, with its data.
    try std.testing.expectEqual(@as(usize, 1), files.items.len);
    try std.testing.expectEqualStrings("src/a.pb.go", files.items[0].path);

    const srcfs = try emptySegment(io, alloc, rw);
    defer srcfs.deinit(alloc);
    const conflicts = try sourceConflicts(io, alloc, rw.ro(), srcfs, files.items);
    defer {
        for (conflicts) |p| alloc.free(p);
        alloc.free(conflicts);
    }
    try std.testing.expectEqual(@as(usize, 0), conflicts.len);
    try wantfs.materialize(io, alloc, rw.ro(), tree, tmp.dir);

    const data = try tmp.dir.readFileAlloc(io, "src/a.pb.go", alloc, .unlimited);
    defer alloc.free(data);
    try std.testing.expectEqualStrings("package a\n", data);
    try std.testing.expectError(error.FileNotFound, tmp.dir.readFileAlloc(io, "src/b.txt", alloc, .unlimited));
}

test "sourceConflicts refuses entries at, under, and above a generated path" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();
    const rw = system.store.rw();

    const files = [_]GeneratedFile{.{ .path = "src/a.pb.go" }};
    const Case = struct { src: []const []const u8, conflict: bool };
    const cases = [_]Case{
        // The generated file itself is a source file.
        .{ .src = &.{"src/a.pb.go"}, .conflict = true },
        // The generated file would replace a directory holding source files.
        .{ .src = &.{ "src/", "src/a.pb.go/child" }, .conflict = true },
        // A source file would have to become a directory.
        .{ .src = &.{"src"}, .conflict = true },
        // A source directory holding the generated file is the normal case.
        .{ .src = &.{"src/"}, .conflict = false },
        .{ .src = &.{"other.txt"}, .conflict = false },
    };
    for (cases) |case| {
        const srcfs = try treeSegment(io, alloc, rw, case.src);
        defer srcfs.deinit(alloc);
        const conflicts = try sourceConflicts(io, alloc, rw.ro(), srcfs, &files);
        defer {
            for (conflicts) |p| alloc.free(p);
            alloc.free(conflicts);
        }
        try std.testing.expectEqual(case.conflict, conflicts.len > 0);
    }
}

test "generate writes a built file into the worktree" {
    const io = std.testing.io;
    const sio = sys.testIo();

    var module_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer module_tmp.cleanup();
    try module_tmp.dir.writeFile(io, .{ .sub_path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}\n" });
    try module_tmp.dir.writeFile(io, .{ .sub_path = "input.txt", .data = "hi from disk\n" });
    try module_tmp.dir.writeFile(io, .{ .sub_path = "hello.txt.want", .data = gitUnitSnippet });

    // The build machinery is still growing its deinit story, so its
    // allocations live in an arena; the System frees what it owns.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var state_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer state_tmp.cleanup();
    var system = try sys.System.initTest(state_tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    var ws = try openWorkspace(sio, module_tmp.dir, &system);
    defer ws.deinit(sio, system.alloc);

    const query = try parseQuery(alloc, &.{"hello.txt"});
    var out = try runBuild(&system, alloc, ws.source(), query, false, &.{}, .{ .enabled = false, .color = false }, null, null);
    defer out.modcfg.deinit(alloc);

    const rw = system.store.rw();
    var files = std.array_list.Managed(GeneratedFile).init(alloc);
    const tree = try writeSet(sio, alloc, rw, out.outfs, query, &files);
    try std.testing.expectEqual(@as(usize, 1), files.items.len);
    try std.testing.expectEqualStrings("hello.txt", files.items[0].path);

    // The unit output is derived (absent from the source), so it does not
    // conflict and is written out.
    const conflicts = try sourceConflicts(sio, alloc, rw.ro(), out.srcfs, files.items);
    try std.testing.expectEqual(@as(usize, 0), conflicts.len);
    try wantfs.materialize(sio, alloc, rw.ro(), tree, module_tmp.dir);

    const data = try module_tmp.dir.readFileAlloc(io, "hello.txt", alloc, .unlimited);
    try std.testing.expectEqualStrings("hi from disk\n", data);
}

// buildWantsLsSnippet is a multi wantfile with two concrete outputs under
// "dist/" and a sibling target whose output, "distractor.txt", would match a
// slashless "dist" prefix and which would fail if selected. It exercises
// `want ls dist`: the build must use the "dist/" prefix, running only the dist
// target (including its children), not the sibling.
const buildWantsLsSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\paths = (#import "want:build/paths")
    \\.targets = [
    \\  {.input = [(paths.unit "input.txt")]
    \\   .output = [(paths.unit "dist/a.txt") (paths.unit "dist/sub/b.txt")]
    \\   .do = \(ctx: build.Ctx) build.FS {
    \\     jc = ctx.jobs
    \\     (build.fsAssemble jc [
    \\       (build.ent "dist/a.txt" (build.pick jc ctx.input "input.txt"))
    \\       (build.ent "dist/sub/b.txt" (build.pick jc ctx.input "input.txt"))
    \\     ])
    \\   }},
    \\  {.input = [(paths.unit "missing.txt")]
    \\   .output = [(paths.unit "distractor.txt")]
    \\   .do = \(ctx: build.Ctx) build.FS {
    \\     jc = ctx.jobs
    \\     (build.pick jc ctx.input "missing.txt")
    \\   }}
    \\]
    \\
;

test "ls builds only the queried path and lists a .wants target's output" {
    const io = std.testing.io;
    const sio = sys.testIo();

    var module_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer module_tmp.cleanup();
    try module_tmp.dir.writeFile(io, .{ .sub_path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}\n" });
    try module_tmp.dir.writeFile(io, .{ .sub_path = ".wantignore", .data = "dist/\n" });
    try module_tmp.dir.writeFile(io, .{ .sub_path = "input.txt", .data = "built\n" });
    try module_tmp.dir.writeFile(io, .{ .sub_path = "gen.wants", .data = buildWantsLsSnippet });
    // Generated files already on disk, ignored by .wantignore: they must not
    // be part of the source snapshot, and the build's own outputs replace them.
    try module_tmp.dir.createDirPath(io, "dist/sub");
    try module_tmp.dir.writeFile(io, .{ .sub_path = "dist/a.txt", .data = "stale\n" });
    try module_tmp.dir.writeFile(io, .{ .sub_path = "dist/sub/b.txt", .data = "stale\n" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var state_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer state_tmp.cleanup();
    var system = try sys.System.initTest(state_tmp.dir, try exec.Executor.create(sio, alloc));
    defer system.deinit();

    const path = "dist";
    const query = try listQuery(alloc, path);
    const out = try buildForQuery(sio, module_tmp.dir, alloc, &system, .{ .enabled = false, .color = false }, query, null, null);
    const ro = system.store.rw().ro();

    // The build ran for the path's subtree and produced both declared files.
    const a = try wantfs.readFileAlloc(sio, alloc, ro, out, "dist/a.txt");
    try std.testing.expectEqualStrings("built\n", a);
    const b = try wantfs.readFileAlloc(sio, alloc, ro, out, "dist/sub/b.txt");
    try std.testing.expectEqualStrings("built\n", b);

    // The sibling target ("distractor.txt") was not built, so its (failing)
    // proc never ran: the listQuery prefix ends in "/" and matches only paths
    // under "dist/".
    try std.testing.expectError(error.MissingInfoEntry, wantfs.readFileAlloc(sio, alloc, ro, out, "distractor.txt"));

    // Listing the path finds its immediate children: the file and the
    // subdirectory holding the deeper output.
    var it = try wantfs.Iter.init(sio, alloc, ro, out, .{});
    defer it.deinit();
    var saw_a = false;
    var saw_sub = false;
    while (try it.next(sio)) |entry| {
        const p = entry.key.path;
        if (std.mem.eql(u8, p, "dist/a.txt")) saw_a = true;
        if (std.mem.eql(u8, p, "dist/sub/") or std.mem.eql(u8, p, "dist/sub/b.txt")) saw_sub = true;
    }
    try std.testing.expect(saw_a);
    try std.testing.expect(saw_sub);
}

test "parseExportArgs parses pairs, flags, and splits at the first colon" {
    const alloc = std.testing.allocator;

    const args = [_][:0]const u8{ "-f", "--git", "HEAD", "/tmp/out.txt:build/out.txt", "rel:d/", "--no-tty" };
    const parsed = try parseExportArgs(alloc, &args);
    defer alloc.free(parsed.pairs);
    try std.testing.expect(parsed.force);
    try std.testing.expectEqualStrings("HEAD", parsed.git_ref.?);
    try std.testing.expect(parsed.no_tty);
    try std.testing.expectEqual(@as(usize, 2), parsed.pairs.len);
    try std.testing.expectEqualStrings("/tmp/out.txt", parsed.pairs[0].dest);
    try std.testing.expectEqualStrings("build/out.txt", parsed.pairs[0].src);
    // The source is trimmed of slashes.
    try std.testing.expectEqualStrings("rel", parsed.pairs[1].dest);
    try std.testing.expectEqualStrings("d", parsed.pairs[1].src);

    // The first colon separates destination from source.
    const colons = [_][:0]const u8{"a:b:c"};
    const split = try parseExportArgs(alloc, &colons);
    defer alloc.free(split.pairs);
    try std.testing.expectEqualStrings("a", split.pairs[0].dest);
    try std.testing.expectEqualStrings("b:c", split.pairs[0].src);

    // export never publishes, and it must be told what to write.
    try std.testing.expectError(error.PublishNotAllowed, parseExportArgs(alloc, &[_][:0]const u8{ "--publish", "a:b" }));
    try std.testing.expectError(error.MissingPathPair, parseExportArgs(alloc, &[_][:0]const u8{"-f"}));
    try std.testing.expectError(error.PathPairMissingColon, parseExportArgs(alloc, &[_][:0]const u8{"nocolon"}));
    try std.testing.expectError(error.EmptySourcePath, parseExportArgs(alloc, &[_][:0]const u8{"a:"}));
    try std.testing.expectError(error.ConflictingOutputFlags, parseExportArgs(alloc, &[_][:0]const u8{ "--json", "--no-tty", "a:b" }));
    try std.testing.expectError(error.MissingGitRef, parseExportArgs(alloc, &[_][:0]const u8{"--git"}));
    try std.testing.expectError(error.MissingGitRef, parseExportArgs(alloc, &[_][:0]const u8{ "--git=", "a:b" }));
    const joined = try parseExportArgs(alloc, &[_][:0]const u8{ "--git=HEAD", "a:b" });
    defer alloc.free(joined.pairs);
    try std.testing.expectEqualStrings("HEAD", joined.git_ref.?);
}

test "exportTree selects a subtree and rewrites its root" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();
    const rw = system.store.rw();

    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.startFile(io, "build/", 0o040000 | 0o755);
    try w.putFile(io, "build/tool", 0o100755, "#!/bin/sh\n");
    try w.putFile(io, "build/tool.txt", 0o100644, "doc\n");
    try w.putFile(io, "other", 0o100644, "x\n");
    const outfs = try w.flush(io);

    // A file source exports only that file, renamed to the destination base.
    const file_tree = try exportTree(io, alloc, rw, outfs, "build/tool", "tool");
    defer file_tree.seg.deinit(alloc);
    try std.testing.expect(file_tree.found);
    try std.testing.expect(!file_tree.is_dir);

    var dest = std.testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    try wantfs.materialize(io, alloc, rw.ro(), file_tree.seg, dest.dir);
    const tool = try dest.dir.readFileAlloc(io, "tool", alloc, .unlimited);
    defer alloc.free(tool);
    try std.testing.expectEqualStrings("#!/bin/sh\n", tool);

    // A directory source exports its whole subtree under the destination base.
    const dir_tree = try exportTree(io, alloc, rw, outfs, "build", "bin");
    defer dir_tree.seg.deinit(alloc);
    try std.testing.expect(dir_tree.found);
    try std.testing.expect(dir_tree.is_dir);
    try wantfs.materialize(io, alloc, rw.ro(), dir_tree.seg, dest.dir);
    const nested = try dest.dir.readFileAlloc(io, "bin/tool.txt", alloc, .unlimited);
    defer alloc.free(nested);
    try std.testing.expectEqualStrings("doc\n", nested);
    try std.testing.expectError(error.FileNotFound, dest.dir.readFileAlloc(io, "bin/other", alloc, .unlimited));

    // A path that is not a prefix boundary of the source is not a match.
    const miss = try exportTree(io, alloc, rw, outfs, "buil", "buil");
    defer miss.seg.deinit(alloc);
    try std.testing.expect(!miss.found);
}

test "planExport refuses an existing destination unless forced" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();
    const rw = system.store.rw();

    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.putFile(io, "tool", 0o100644, "new\n");
    const outfs = try w.flush(io);

    var dest = std.testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try dest.dir.realPath(io, &path_buf);
    const dest_path = try std.fmt.allocPrint(alloc, "{s}/tool", .{path_buf[0..len]});
    defer alloc.free(dest_path);
    try dest.dir.writeFile(io, .{ .sub_path = "tool", .data = "old\n" });

    const pair = PathPair{ .dest = dest_path, .src = "tool" };
    try std.testing.expectError(error.DestExists, planExport(io, alloc, &system, outfs, pair, false));

    var plan = try planExport(io, alloc, &system, outfs, pair, true);
    defer plan.tree.deinit(alloc);
    var base = try std.Io.Dir.cwd().createDirPathOpen(io, plan.parent, .{});
    defer base.close(io);
    try wantfs.materialize(io, alloc, rw.ro(), plan.tree, base);
    const data = try dest.dir.readFileAlloc(io, "tool", alloc, .unlimited);
    defer alloc.free(data);
    try std.testing.expectEqualStrings("new\n", data);
}
