//! fmt.zig implements the file-walking half of `want sp fmt` / `want fmt`:
//! collect the Spore sources under a directory, render each canonically, print
//! `OK <path>` for unchanged files, and a colored `git diff` for the rest. With
//! `-w` the changed files are overwritten instead; without it nothing is
//! written.
const std = @import("std");
const spore = @import("spore");

/// Scope selects which file kinds are formatted. `want sp fmt` is Spore-only;
/// `want fmt` also covers the Spore-AST config files.
pub const Scope = enum {
    spore_only,
    all,

    fn matches(self: Scope, path: []const u8) bool {
        if (std.mem.endsWith(u8, path, ".sp")) return true;
        if (self == .spore_only) return false;
        if (std.mem.endsWith(u8, path, ".want")) return true;
        if (std.mem.endsWith(u8, path, ".wants")) return true;
        return std.mem.eql(u8, basename(path), "WANT");
    }
};

/// Outcome reports what a run did, so callers can pick an exit status: `changed`
/// means some file differed from its canonical form (and was either reported or
/// rewritten), `parse_errors` means at least one file could not be parsed, and
/// `write` records whether `-w` was in effect.
pub const Outcome = struct {
    changed: bool = false,
    parse_errors: bool = false,
    write: bool = false,
};

/// Options are the parsed command-line flags for a run.
const Options = struct {
    write: bool = false,
    dir: ?[]const u8 = null,
};

/// parseArgs parses `[-w] [dir]`. Flags may appear before or after the
/// directory. The directory is optional here; the caller supplies a default.
fn parseArgs(args: []const [:0]const u8) !Options {
    var opts = Options{};
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--write")) {
            opts.write = true;
            continue;
        }
        if (arg.len > 1 and arg[0] == '-') return error.UnknownFlag;
        if (opts.dir != null) return error.TooManyArguments;
        opts.dir = arg;
    }
    return opts;
}

/// run parses the command arguments (`[-w] [dir]`), formats every matching file
/// under the directory, and reports the outcome. Without `-w` no files are
/// written.
pub fn run(io: std.Io, alloc: std.mem.Allocator, args: []const [:0]const u8, scope: Scope, default_dir: ?[]const u8) !Outcome {
    const opts = try parseArgs(args);
    const write = opts.write;
    const dir_arg = opts.dir orelse default_dir orelse return error.MissingArgument;

    const files = try collect(io, alloc, dir_arg, scope);
    defer {
        for (files) |p| alloc.free(p);
        alloc.free(files);
    }

    var outcome = Outcome{ .write = write };
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer = std.Io.File.Writer.init(.stderr(), io, &stderr_buffer);
    const ew = &stderr_writer.interface;

    for (files) |path| {
        const source = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer alloc.free(source);

        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
        defer diags.deinit();

        const canonical = spore.format.formatSource(alloc, source, &diags) catch |err| switch (err) {
            error.ParseFailed => {
                outcome.parse_errors = true;
                for (diags.items.items) |d| {
                    try ew.print("{s}: [{d}..{d}] {s}\n", .{ path, d.beg, d.end, d.msg });
                }
                continue;
            },
            else => return err,
        };
        defer alloc.free(canonical);

        if (std.mem.eql(u8, source, canonical)) {
            try w.print("{s: <3} {s}\n", .{ "OK", path });
        } else {
            outcome.changed = true;
            if (write) {
                // -w is destructive: replace the file with its canonical form.
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = canonical });
                try w.print("{s: <3} {s}\n", .{ "FIX", path });
            } else {
                try printDiff(io, alloc, path, source, canonical, w);
            }
        }
    }

    try w.flush();
    try ew.flush();
    return outcome;
}

/// collect returns the sorted paths to format. Inside a git repository it asks
/// git for the tracked and untracked-but-not-ignored files, so `.gitignore` is
/// honored; outside one it falls back to a filesystem walk with the same
/// hardcoded exclusions the worktree scanner uses.
fn collect(io: std.Io, alloc: std.mem.Allocator, dir_arg: []const u8, scope: Scope) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }

    if (gitList(io, alloc, dir_arg, scope, &out)) {
        // handled
    } else {
        try walk(io, alloc, dir_arg, scope, &out);
    }

    std.mem.sort([]u8, out.items, {}, lessThan);
    return out.toOwnedSlice(alloc);
}

/// gitList appends the files git reports under `dir_arg`. It returns false when
/// git is unavailable or the directory is not a repository, so the caller can
/// fall back to a walk.
fn gitList(io: std.Io, alloc: std.mem.Allocator, dir_arg: []const u8, scope: Scope, out: *std.ArrayList([]u8)) bool {
    const page = std.heap.page_allocator;
    const argv = &[_][]const u8{ "git", "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--", dir_arg };
    const res = std.process.run(page, io, .{ .argv = argv }) catch return false;
    defer {
        page.free(res.stdout);
        page.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) return false;

    var it = std.mem.splitScalar(u8, res.stdout, 0);
    while (it.next()) |p| {
        if (p.len == 0) continue;
        if (!scope.matches(p)) continue;
        const owned = alloc.dupe(u8, p) catch return false;
        out.append(alloc, owned) catch {
            alloc.free(owned);
            return false;
        };
    }
    return true;
}

fn walk(io: std.Io, alloc: std.mem.Allocator, dir_arg: []const u8, scope: Scope, out: *std.ArrayList([]u8)) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_arg, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(alloc);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (ignored(entry.path)) continue;
        if (!scope.matches(entry.path)) continue;
        try out.append(alloc, try std.fs.path.join(alloc, &.{ dir_arg, entry.path }));
    }
}

/// ignored mirrors the worktree scanner's hardcoded exclusions. Used only on
/// the non-git fallback path.
fn ignored(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        if (std.mem.eql(u8, part, ".git")) return true;
        if (std.mem.eql(u8, part, "zig-out")) return true;
        if (std.mem.eql(u8, part, "zig-pkg")) return true;
        if (std.mem.eql(u8, part, "zig-cache")) return true;
        if (part[0] == '.') return true;
    }
    return false;
}

/// printDiff writes a colored unified diff between the canonical rendering and
/// the on-disk bytes. Both sides are staged in a throwaway mirror of the file's
/// relative path so git's `--no-prefix` headers show the real path.
fn printDiff(io: std.Io, alloc: std.mem.Allocator, path: []const u8, source: []const u8, canonical: []const u8, w: *std.Io.Writer) !void {
    var random_bytes: [8]u8 = undefined;
    std.Io.random(io, &random_bytes);
    var name_buf: [32]u8 = undefined;
    const suffix = std.base64.url_safe_no_pad.Encoder.encode(&name_buf, &random_bytes);
    const tmp_path = try std.fmt.allocPrint(alloc, "/tmp/want-fmt-{s}", .{suffix});
    defer alloc.free(tmp_path);

    var tmp = std.Io.Dir.cwd().createDirPathOpen(io, tmp_path, .{
        .open_options = .{ .iterate = true },
    }) catch |err| return err;
    defer {
        tmp.close(io);
        std.Io.Dir.cwd().deleteTree(io, tmp_path) catch {};
    }

    const rel = std.mem.trimStart(u8, path, "/");
    const a_path = try std.fmt.allocPrint(alloc, "a/{s}", .{rel});
    defer alloc.free(a_path);
    const b_path = try std.fmt.allocPrint(alloc, "b/{s}", .{rel});
    defer alloc.free(b_path);

    if (std.fs.path.dirname(a_path)) |d| try tmp.createDirPath(io, d);
    try tmp.writeFile(io, .{ .sub_path = a_path, .data = source });
    if (std.fs.path.dirname(b_path)) |d| try tmp.createDirPath(io, d);
    try tmp.writeFile(io, .{ .sub_path = b_path, .data = canonical });

    const page = std.heap.page_allocator;
    const argv = &[_][]const u8{ "git", "diff", "--no-index", "--no-prefix", "--color=always", a_path, b_path };
    const res = try std.process.run(page, io, .{ .argv = argv, .cwd = .{ .path = tmp_path } });
    defer {
        page.free(res.stdout);
        page.free(res.stderr);
    }

    try w.writeAll(res.stdout);
    if (res.term != .exited or (res.term.exited != 0 and res.term.exited != 1)) {
        try w.writeAll(res.stderr);
    }
}

fn basename(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| return path[i + 1 ..];
    return path;
}

fn lessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

test "scope matches spore and config files" {
    try std.testing.expect(Scope.spore_only.matches("a/b.sp"));
    try std.testing.expect(Scope.spore_only.matches("a/b_test.sp"));
    try std.testing.expect(!Scope.spore_only.matches("a/b.want"));
    try std.testing.expect(!Scope.spore_only.matches("WANT"));
    try std.testing.expect(Scope.all.matches("build/example.want"));
    try std.testing.expect(Scope.all.matches("build/x.wants"));
    try std.testing.expect(Scope.all.matches("WANT"));
    try std.testing.expect(!Scope.all.matches("a/b.txt"));
}

test "fallback ignore skips vcs and build directories" {
    try std.testing.expect(ignored(".git/config"));
    try std.testing.expect(ignored("a/.hidden/file.sp"));
    try std.testing.expect(ignored("zig-out/bin/x.sp"));
    try std.testing.expect(ignored("zig-cache/x.sp"));
    try std.testing.expect(!ignored("src/main.sp"));
}

test "arg parsing accepts -w and a directory in any order" {
    const a = try parseArgs(&.{"-w"});
    try std.testing.expect(a.write);
    try std.testing.expect(a.dir == null);

    const b = try parseArgs(&.{ "src", "-w" });
    try std.testing.expect(b.write);
    try std.testing.expectEqualStrings("src", b.dir.?);

    const c = try parseArgs(&.{"build"});
    try std.testing.expect(!c.write);
    try std.testing.expectEqualStrings("build", c.dir.?);

    const d = try parseArgs(&.{});
    try std.testing.expect(!d.write);
    try std.testing.expect(d.dir == null);

    try std.testing.expectError(error.UnknownFlag, parseArgs(&.{"-x"}));
    try std.testing.expectError(error.TooManyArguments, parseArgs(&.{ "a", "b" }));
}
