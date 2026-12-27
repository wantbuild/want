const std = @import("std");
const git = @import("git.zig");

const flate = std.compress.flate;

const Repo = @This();

/// dir is the directory containing .git, or the bare repository itself.
dir: std.Io.Dir,

/// bare reports whether `dir` is a bare repository (HEAD/objects/refs at the
/// top level) rather than a checkout containing .git. It selects the loose
/// object path in readLooseObject.
bare: bool = false,

/// init returns a Repo for `dir`. With `should_create` false, `dir` must
/// already contain .git (error.NotAGitRepository otherwise). With
/// `should_create` true, `git init -q` runs in `dir` first, using the git
/// binary on PATH.
pub fn init(alloc: std.mem.Allocator, dir: std.Io.Dir, io: std.Io, should_create: bool) !Repo {
    if (should_create) {
        try initGit(alloc, dir, io);
    } else {
        _ = dir.statFile(io, ".git", .{}) catch return error.NotAGitRepository;
    }
    return .{ .dir = dir };
}

/// open returns a Repo for the existing repository rooted at `dir`. It
/// returns error.NotAGitRepository when `dir` has no .git.
pub fn open(alloc: std.mem.Allocator, dir: std.Io.Dir, io: std.Io) !Repo {
    return init(alloc, dir, io, false);
}

/// openBare returns a Repo for the bare repository rooted at `dir` (a
/// `git init --bare`/`git clone --bare` layout: HEAD and objects at the top
/// level, no .git subdirectory). It returns error.NotAGitRepository when
/// `dir` is not a bare repository.
pub fn openBare(dir: std.Io.Dir, io: std.Io) !Repo {
    _ = dir.statFile(io, "HEAD", .{}) catch return error.NotAGitRepository;
    return .{ .dir = dir, .bare = true };
}

/// create initializes a new repository in `dir` by shelling out to
/// `git init -q`, and returns a Repo for it.
pub fn create(alloc: std.mem.Allocator, dir: std.Io.Dir, io: std.Io) !Repo {
    return init(alloc, dir, io, true);
}

/// initGit runs `git init -q` with `dir` as the working directory. The
/// command's output is discarded; a nonzero exit is error.GitCommandFailed.
fn initGit(alloc: std.mem.Allocator, dir: std.Io.Dir, io: std.Io) !void {
    const page = alloc;
    const res = try std.process.run(page, io, .{
        .argv = &[_][]const u8{ "git", "init", "-q" },
        .cwd = .{ .dir = dir },
    });
    defer {
        page.free(res.stdout);
        page.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) return error.GitCommandFailed;
}

pub fn getFirstRemoteUrl(self: Repo, alloc: std.mem.Allocator, io: std.Io) !?[]const u8 {
    const page_alloc = alloc;

    // Run in the repository directory, not the process working directory. The
    // repo's own remote list is the input; resolving it against an unrelated
    // cwd can read the wrong repository.
    const argv_remote = &[_][]const u8{ "git", "remote" };
    const res_remote = std.process.run(page_alloc, io, .{ .argv = argv_remote, .cwd = .{ .dir = self.dir } }) catch {
        return null;
    };
    defer {
        page_alloc.free(res_remote.stdout);
        page_alloc.free(res_remote.stderr);
    }

    if (res_remote.term != .exited or res_remote.term.exited != 0) {
        return null;
    }

    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, res_remote.stdout, " \n\r\t"), '\n');
    const first_remote = lines.next() orelse return null;
    const remote_name = std.mem.trim(u8, first_remote, " \n\r\t");

    // A remote named "-..." must not be read as an option; `--` terminates
    // the option list, and the leading-dash check is belt and braces.
    if (remote_name.len == 0) return null;
    if (remote_name[0] == '-') return null;

    const argv_url = &[_][]const u8{ "git", "remote", "get-url", "--", remote_name };
    const res_url = std.process.run(page_alloc, io, .{ .argv = argv_url, .cwd = .{ .dir = self.dir } }) catch {
        return null;
    };
    defer {
        page_alloc.free(res_url.stdout);
        page_alloc.free(res_url.stderr);
    }

    if (res_url.term != .exited or res_url.term.exited != 0) {
        return null;
    }

    const url_trim = std.mem.trim(u8, res_url.stdout, " \n\r\t");
    return try alloc.dupe(u8, url_trim);
}

pub fn listWorktrees(self: Repo, a: std.mem.Allocator, io: std.Io) ![]git.WorkTree {
    const argv = &[_][]const u8{ "git", "worktree", "list", "--porcelain" };
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPath(self.dir, io, &cwd_buf);
    const cwd_str = cwd_buf[0..cwd_len];

    const res = std.process.run(a, io, .{ .argv = argv, .cwd = .{ .path = cwd_str } }) catch |err| {
        return err;
    };
    defer {
        a.free(res.stdout);
        a.free(res.stderr);
    }

    if (res.term != .exited or res.term.exited != 0) {
        return error.GitCommandFailed;
    }

    var worktrees = std.ArrayList(git.WorkTree).empty;
    errdefer {
        for (worktrees.items) |wt| {
            var m_wt = wt;
            m_wt.dir.close(io);
        }
        worktrees.deinit(a);
    }

    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r");
        if (std.mem.startsWith(u8, trimmed, "worktree ")) {
            const path = trimmed["worktree ".len..];
            const wt_dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
            try worktrees.append(a, .{ .alloc = a, .dir = wt_dir, .cached_ignore = null });
        }
    }

    return worktrees.toOwnedSlice(a);
}

/// getObject retrieves an object by ID.  The caller
/// owns the returned memory.
///
/// Loose objects are read and inflated directly from `.git/objects` without
/// spawning a process. Only when the object is packed (or otherwise not loose)
/// does this fall back to `git cat-file`.
pub fn getObject(r: Repo, io: std.Io, a: std.mem.Allocator, id: git.ID) !git.Object {
    if (try r.readLooseObject(io, a, id)) |obj| return obj;
    return r.getObjectFromGit(io, a, id);
}

/// readLooseObject tries to read `id` as a loose object at
/// `<objects>/<first two hex>/<remaining hex>`, where `<objects>` is
/// `.git/objects` in a checkout and `objects` in a bare repository. Loose
/// objects are stored zlib-compressed as `<type> <size>\0<payload>`, so a
/// present file is read and inflated here, avoiding a `git cat-file`
/// subprocess. Returns null when the object is not loose (packed, absent, or
/// the repository is a linked worktree whose `.git` is a file rather than a
/// directory) so the caller can use git. The caller owns the returned memory.
fn readLooseObject(r: Repo, io: std.Io, a: std.mem.Allocator, id: git.ID) !?git.Object {
    var hex_buf: [git.MAX_HEX_LEN]u8 = undefined;
    const hex = id.hex(&hex_buf);

    // "<objects>/" + "xx" + "/" + the remaining hex digits.
    var path_buf: [96]u8 = undefined;
    const objects = if (r.bare) "objects" else ".git/objects";
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}/{s}", .{ objects, hex[0..2], hex[2..] });

    const compressed = r.dir.readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return null,
        // A linked worktree's `.git` is a file pointing at the real git dir,
        // so `.git/objects/...` is not a path at all; let the caller fall
        // back to `git cat-file`, which resolves the worktree correctly.
        error.NotDir => return null,
        else => return err,
    };
    defer a.free(compressed);

    var in: std.Io.Reader = .fixed(compressed);
    var decompress: flate.Decompress = .init(&in, .zlib, &.{});
    const raw = decompress.reader.allocRemaining(a, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A corrupt or truncated loose file should not fail the lookup: fall
        // back to git, which may have the object packed and, failing that,
        // reports a clearer error than we could here.
        else => return null,
    };
    defer a.free(raw);

    return try parseLooseObject(a, id, raw);
}

/// parseLooseObject parses the inflated form of a loose object:
/// `<type> <size>\0<payload>`. The caller owns the returned memory; blobs are
/// copied into `a`.
fn parseLooseObject(a: std.mem.Allocator, id: git.ID, raw: []const u8) !git.Object {
    const space = std.mem.indexOfScalar(u8, raw, ' ') orelse return error.InvalidLooseObject;
    const type_name = raw[0..space];

    const after_type = raw[space + 1 ..];
    const nul = std.mem.indexOfScalar(u8, after_type, 0) orelse return error.InvalidLooseObject;
    const size = try std.fmt.parseInt(u64, after_type[0..nul], 10);
    const content = after_type[nul + 1 ..];
    if (size != content.len) return error.InvalidLooseObject;

    if (std.mem.eql(u8, type_name, "blob")) return .{ .blob = try a.dupe(u8, content) };
    if (std.mem.eql(u8, type_name, "commit")) return .{ .commit = try git.Commit.parse(content) };
    // Trees are stored in their raw binary form, not git's pretty-printed one.
    if (std.mem.eql(u8, type_name, "tree")) return .{ .tree = try git.Tree.parseRaw(a, content, id.byteLen()) };
    return error.UnsupportedObjectType;
}

/// getObjectFromGit retrieves an object by ID by spawning `git cat-file`.
/// The caller owns the returned memory.
///
/// This shells out to `git cat-file`: first to learn the object's type,
/// then to fetch its contents.  For commits and trees the pretty-printed
/// (`-p`) form is parsed; blobs are returned verbatim.
fn getObjectFromGit(r: Repo, io: std.Io, a: std.mem.Allocator, id: git.ID) !git.Object {
    var id_buf: [64]u8 = undefined;
    const id_hex = id.hex(&id_buf);

    const argv_type = &[_][]const u8{ "git", "cat-file", "-t", id_hex };
    const res_type = try runGit(r, io, a, argv_type);
    defer {
        a.free(res_type.stdout);
        a.free(res_type.stderr);
    }
    if (res_type.term != .exited or res_type.term.exited != 0) {
        return error.GitCommandFailed;
    }
    const kind = std.mem.trim(u8, res_type.stdout, " \n\r\t");

    const argv_cat = &[_][]const u8{ "git", "cat-file", "-p", id_hex };
    const res = try runGit(r, io, a, argv_cat);
    defer {
        a.free(res.stdout);
        a.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) {
        return error.GitCommandFailed;
    }

    if (std.mem.eql(u8, kind, "blob")) {
        return .{ .blob = try a.dupe(u8, res.stdout) };
    }
    if (std.mem.eql(u8, kind, "commit")) {
        return .{ .commit = try git.Commit.parse(res.stdout) };
    }
    if (std.mem.eql(u8, kind, "tree")) {
        return .{ .tree = try git.Tree.parse(a, res.stdout) };
    }
    return error.UnsupportedObjectType;
}

/// resolve resolves a revision (ref name, abbreviated SHA, etc.) to a full
/// commit ID by asking `git rev-parse`. Annotated tags are peeled (through
/// any chain of tag objects) to the commit they tag, so callers importing a
/// revision's tree always receive a commit ID rather than a tag object ID.
///
/// `ref` is treated strictly as a revision, never as an option: a leading '-'
/// (which rev-parse would otherwise parse as a flag) and an embedded NUL are
/// rejected, and `--end-of-options` terminates option parsing. A bare `--` is
/// ambiguous for rev-parse, so it is not used here.
pub fn resolve(r: Repo, io: std.Io, a: std.mem.Allocator, ref: []const u8) !git.ID {
    if (ref.len == 0) return error.UnknownRevision;
    if (ref[0] == '-') return error.UnknownRevision;
    if (std.mem.indexOfScalar(u8, ref, 0) != null) return error.UnknownRevision;
    const commit_ref = try std.fmt.allocPrint(a, "{s}^{{commit}}", .{ref});
    defer a.free(commit_ref);
    const argv = &[_][]const u8{ "git", "rev-parse", "--verify", "--end-of-options", commit_ref };
    const res = try runGit(r, io, a, argv);
    defer {
        a.free(res.stdout);
        a.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) {
        return error.UnknownRevision;
    }
    return git.ID.parse(std.mem.trim(u8, res.stdout, " \n\r\t"));
}

/// refsPointingAt returns the full names of the refs that point at `id`, in
/// git's sort order. Tags point at the commit too, but they are reported
/// separately (tagsPointingAt), so refs/tags/ names are excluded. The names
/// and the slice are allocated with `a`; the caller owns them.
pub fn refsPointingAt(r: Repo, io: std.Io, a: std.mem.Allocator, id: git.ID) ![][]const u8 {
    var hex_buf: [git.MAX_HEX_LEN]u8 = undefined;
    const hex = id.hex(&hex_buf);
    const points_at = try std.fmt.allocPrint(a, "--points-at={s}", .{hex});
    defer a.free(points_at);
    const res = try runGit(r, io, a, &.{ "git", "for-each-ref", "--format=%(refname)", points_at });
    defer {
        a.free(res.stdout);
        a.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) return error.GitCommandFailed;
    return splitLines(a, res.stdout, .skip_tags);
}

/// tagsPointingAt returns the names of the tags that point at `id`, in git's
/// sort order. Annotated tags are peeled to the commit they tag, so a tag
/// object whose target is `id` counts. The names and the slice are allocated
/// with `a`; the caller owns them.
pub fn tagsPointingAt(r: Repo, io: std.Io, a: std.mem.Allocator, id: git.ID) ![][]const u8 {
    var hex_buf: [git.MAX_HEX_LEN]u8 = undefined;
    const hex = id.hex(&hex_buf);
    const res = try runGit(r, io, a, &.{ "git", "tag", "--points-at", hex });
    defer {
        a.free(res.stdout);
        a.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) return error.GitCommandFailed;
    return splitLines(a, res.stdout, .keep_all);
}

/// LineFilter selects which lines splitLines keeps.
const LineFilter = enum { keep_all, skip_tags };

/// splitLines parses a git command's one-name-per-line output into owned
/// name slices. skip_tags drops refs/tags/ names, which refsPointingAt
/// reports through tagsPointingAt instead.
fn splitLines(a: std.mem.Allocator, stdout: []const u8, filter: LineFilter) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |name| a.free(name);
        out.deinit(a);
    }
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        const name = std.mem.trim(u8, line, " \r");
        if (name.len == 0) continue;
        if (filter == .skip_tags and std.mem.startsWith(u8, name, "refs/tags/")) continue;
        try out.append(a, try a.dupe(u8, name));
    }
    return out.toOwnedSlice(a);
}

/// runGit runs a git subcommand with the repository directory as its working
/// directory and returns the raw result.  The caller owns `.stdout`/`.stderr`.
fn runGit(r: Repo, io: std.Io, alloc: std.mem.Allocator, argv: []const []const u8) !std.process.RunResult {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPath(r.dir, io, &cwd_buf);
    return std.process.run(alloc, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd_buf[0..cwd_len] },
    });
}

test "Repo.create initializes a repository in an empty dir" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // A fresh directory is not a repository.
    try std.testing.expectError(error.NotAGitRepository, Repo.open(std.testing.allocator, tmp.dir, io));

    // create shells out to `git init`, after which open finds it.
    const repo = try Repo.create(std.testing.allocator, tmp.dir, io);
    _ = try repo.dir.statFile(io, ".git", .{});
    _ = try Repo.open(std.testing.allocator, tmp.dir, io);
}

test "openBare reads a bare repository's loose objects" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // A source checkout with one commit (loose objects).
    var src = std.testing.tmpDir(.{ .iterate = true });
    defer src.cleanup();
    try runGitTest(alloc, io, src.dir, &.{ "init", "-q" });
    try src.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hello from bare\n" });
    try runGitTest(alloc, io, src.dir, &.{ "add", "." });
    try runGitTest(alloc, io, src.dir, &.{
        "-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-q", "-m", "init",
    });

    // A local bare clone hardlinks the source's loose objects, so the reads
    // below exercise the bare loose-object path, not the cat-file fallback.
    var bare = std.testing.tmpDir(.{ .iterate = true });
    defer bare.cleanup();
    var src_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src_len = try std.Io.Dir.realPath(src.dir, io, &src_path_buf);
    try runGitTest(alloc, io, bare.dir, &.{ "clone", "--bare", "-q", src_path_buf[0..src_len], "." });

    const repo = try Repo.openBare(bare.dir, io);
    const head = try repo.resolve(io, alloc, "HEAD");
    const head_obj = try repo.getObject(io, alloc, head);
    const commit = switch (head_obj) {
        .commit => |c| c,
        else => return error.ExpectedCommit,
    };

    const tree_obj = try repo.getObject(io, alloc, commit.tree);
    const tree = switch (tree_obj) {
        .tree => |t| t,
        else => return error.ExpectedTree,
    };
    defer tree.deinit(alloc);

    for (tree.entries) |entry| {
        if (!std.mem.eql(u8, entry.name, "hello.txt")) continue;
        const blob_obj = try repo.getObject(io, alloc, entry.value);
        const blob = switch (blob_obj) {
            .blob => |b| b,
            else => return error.ExpectedBlob,
        };
        defer alloc.free(blob);
        try std.testing.expectEqualStrings("hello from bare\n", blob);
        return;
    }
    return error.MissingHelloFile;
}

// runGitTest runs one git subcommand in `dir`, failing the test on a nonzero
// exit. It is the shared plumbing for the bare-repo test above.
fn runGitTest(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, args: []const []const u8) !void {
    var argv: [16][]const u8 = undefined;
    argv[0] = "git";
    @memcpy(argv[1 .. 1 + args.len], args);

    const res = try std.process.run(alloc, io, .{ .argv = argv[0 .. 1 + args.len], .cwd = .{ .dir = dir } });
    defer {
        alloc.free(res.stdout);
        alloc.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("git {s} failed:\n{s}\n", .{ args[0], res.stderr });
        return error.GitCommandFailed;
    }
}

test "refsPointingAt and tagsPointingAt report the refs and tags at a commit" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try runGitTest(alloc, io, tmp.dir, &.{ "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    try runGitTest(alloc, io, tmp.dir, &.{ "add", "." });
    try runGitTest(alloc, io, tmp.dir, &.{
        "-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-q", "-m", "init",
    });
    try runGitTest(alloc, io, tmp.dir, &.{ "branch", "feature" });
    try runGitTest(alloc, io, tmp.dir, &.{ "tag", "light" });
    try runGitTest(alloc, io, tmp.dir, &.{
        "-c", "user.email=test@example.com", "-c", "user.name=Test", "tag", "-a", "annotated", "-m", "annotated",
    });

    const repo = try Repo.open(std.testing.allocator, tmp.dir, io);
    const head = try repo.resolve(io, alloc, "HEAD");

    // Refs: every ref at the commit except tags, which have their own field.
    const refs = try repo.refsPointingAt(io, alloc, head);
    defer {
        for (refs) |name| alloc.free(name);
        alloc.free(refs);
    }
    var found_feature = false;
    for (refs) |name| {
        try std.testing.expect(!std.mem.startsWith(u8, name, "refs/tags/"));
        if (std.mem.eql(u8, name, "refs/heads/feature")) found_feature = true;
    }
    try std.testing.expect(found_feature);

    // Tags: both the lightweight and the annotated tag peel to the commit.
    const tags = try repo.tagsPointingAt(io, alloc, head);
    defer {
        for (tags) |name| alloc.free(name);
        alloc.free(tags);
    }
    try std.testing.expectEqual(@as(usize, 2), tags.len);
    try std.testing.expectEqualStrings("annotated", tags[0]);
    try std.testing.expectEqualStrings("light", tags[1]);
}

test "resolve peels annotated tags to their commit" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try runGitTest(alloc, io, tmp.dir, &.{ "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    try runGitTest(alloc, io, tmp.dir, &.{ "add", "." });
    try runGitTest(alloc, io, tmp.dir, &.{
        "-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-q", "-m", "init",
    });
    try runGitTest(alloc, io, tmp.dir, &.{
        "-c", "user.email=test@example.com", "-c", "user.name=Test", "tag", "-a", "annotated", "-m", "annotated",
    });
    try runGitTest(alloc, io, tmp.dir, &.{
        "-c", "user.email=test@example.com", "-c", "user.name=Test", "tag", "-a", "nested", "-m", "nested", "annotated",
    });

    const repo = try Repo.open(alloc, tmp.dir, io);
    const head = try repo.resolve(io, alloc, "HEAD");
    try std.testing.expectEqual(head, try repo.resolve(io, alloc, "annotated"));
    try std.testing.expectEqual(head, try repo.resolve(io, alloc, "nested"));
}

test "resolve rejects option-shaped, empty, and NUL-bearing refs" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const repo = try Repo.create(alloc, tmp.dir, io);

    // These would otherwise be parsed by rev-parse as options.
    try std.testing.expectError(error.UnknownRevision, repo.resolve(io, alloc, "--help"));
    try std.testing.expectError(error.UnknownRevision, repo.resolve(io, alloc, "-c"));
    try std.testing.expectError(error.UnknownRevision, repo.resolve(io, alloc, ""));
    try std.testing.expectError(error.UnknownRevision, repo.resolve(io, alloc, "x\x00y"));
}
