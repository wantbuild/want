//! wantignore parses a root `.wantignore` file and matches paths against it
//! with gitignore(5) semantics. It lives inside the `worktree` module, whose
//! `loadfs` wires the matcher into the directory importer's filter; it depends
//! only on `wantfs`.
//!
//! Only the root `.wantignore` is consulted, and the matcher always excludes
//! itself and the `.want` local-state directory (see `alwaysIgnored`), so they
//! are never part of a snapshot even when the file is missing or does not list
//! them. A missing file yields an empty pattern set (nothing else is filtered).
//! Parsing mirrors git:
//!
//!   - blank lines and `#` comments are skipped;
//!   - trailing whitespace is trimmed unless backslash-escaped;
//!   - `!` negates a pattern; the last matching pattern wins;
//!   - a `/` at the beginning or middle anchors the pattern to the root,
//!     otherwise it matches at any depth (by basename);
//!   - a trailing `/` restricts the pattern to directories;
//!   - `*` matches within a path segment, `?` matches one character, `[...]`
//!     is a character class, and `**` matches across segments where git says
//!     it does (`**/`, `/**`, `/**/`);
//!   - a directory matched by a pattern is not descended into, so files under
//!     an excluded parent cannot be re-included (matching git's behavior).

const std = @import("std");
const wantfs = @import("wantfs");

pub const WANTIGNORE_PATH = ".wantignore";

/// WANT_DIR_PATH is the worktree's local-state directory (`.want`). It and
/// everything under it are always excluded from a snapshot.
pub const WANT_DIR_PATH = ".want";

/// Pattern is one compiled line of a `.wantignore` file.
pub const Pattern = struct {
    /// glob is the pattern body with the leading `!` and trailing `/` removed
    /// and any leading `/` stripped. Backslash escapes are preserved for the
    /// matcher.
    glob: []const u8,
    negated: bool,
    dir_only: bool,
    /// anchored is true when the pattern contains a separator at its
    /// beginning or middle, restricting the match to the root level.
    anchored: bool,

    /// matches reports whether `path` (root-relative) is matched by this
    /// pattern. `is_dir` distinguishes files from directories for the
    /// trailing-slash rule.
    pub fn matches(self: Pattern, path: []const u8, is_dir: bool) bool {
        if (self.dir_only and !is_dir) return false;
        if (self.anchored) return matchSegments(self.glob, path);
        return matchSingle(self.glob, basename(path));
    }
};

pub const WantIgnore = struct {
    alloc: std.mem.Allocator,
    patterns: []Pattern,

    /// parse compiles the contents of a `.wantignore` file. Malformed lines
    /// are taken literally (like git); parse only fails on allocation errors.
    pub fn parse(alloc: std.mem.Allocator, data: []const u8) !WantIgnore {
        var patterns = std.ArrayList(Pattern).empty;
        errdefer {
            for (patterns.items) |p| alloc.free(p.glob);
            patterns.deinit(alloc);
        }

        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            const maybe = try cleanLine(alloc, line);
            const cleaned = maybe orelse continue;
            errdefer alloc.free(cleaned.glob);
            try patterns.append(alloc, cleaned);
        }

        return .{ .alloc = alloc, .patterns = try patterns.toOwnedSlice(alloc) };
    }

    /// load reads `.wantignore` from `dir`. A missing file yields an empty
    /// pattern set so nothing is filtered and callers never fail on its
    /// absence.
    pub fn load(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) !WantIgnore {
        const data = dir.readFileAlloc(io, WANTIGNORE_PATH, alloc, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return .{ .alloc = alloc, .patterns = &.{} },
            else => return err,
        };
        defer alloc.free(data);
        return parse(alloc, data);
    }

    pub fn deinit(self: *WantIgnore, alloc: std.mem.Allocator) void {
        for (self.patterns) |p| alloc.free(p.glob);
        if (self.patterns.len > 0) alloc.free(self.patterns);
        self.* = undefined;
    }

    /// ignores reports whether `path` (root-relative, no leading slash) should
    /// be skipped. The matcher's own file and the worktree's local-state
    /// directory are always skipped; otherwise the last matching pattern
    /// decides the outcome.
    pub fn ignores(self: *const WantIgnore, path: []const u8, is_dir: bool) bool {
        if (alwaysIgnored(path)) return true;
        var result = false;
        for (self.patterns) |p| {
            if (p.matches(path, is_dir)) result = !p.negated;
        }
        return result;
    }

    /// filter adapts this matcher to a `wantfs.Importer.Filter`. The context
    /// borrows `self`, so the caller must keep it alive for as long as the
    /// filter is used.
    pub fn filter(self: *WantIgnore) wantfs.Importer.Filter {
        return .{ .ctx = self, .func = ignoresCtx };
    }

    fn ignoresCtx(ctx: ?*anyopaque, path: []const u8, is_dir: bool) bool {
        const self: *const WantIgnore = @ptrCast(@alignCast(ctx.?));
        return self.ignores(path, is_dir);
    }
};

/// alwaysIgnored reports whether `path` is unconditionally excluded from a
/// snapshot, whatever the pattern set says: the `.wantignore` file itself and
/// the `.want` local-state directory with every path under it. This keeps the
/// local state (the import cache, job logs) out of every snapshot even when
/// the root `.wantignore` is missing or does not list them.
fn alwaysIgnored(path: []const u8) bool {
    if (std.mem.eql(u8, path, WANTIGNORE_PATH)) return true;
    if (std.mem.eql(u8, path, WANT_DIR_PATH)) return true;
    return std.mem.startsWith(u8, path, WANT_DIR_PATH ++ "/");
}

/// wantignoreFilter returns a `wantfs.Importer.Filter` that excludes the root
/// `.wantignore` file. It consults no parsed pattern set, so it is for callers
/// that import a tree without a `.wantignore` of their own (the git importer):
/// the ignore file is local configuration and never part of the source.
pub fn wantignoreFilter() wantfs.Importer.Filter {
    return .{ .ctx = null, .func = wantignoreFilterCtx };
}

fn wantignoreFilterCtx(_: ?*anyopaque, path: []const u8, _: bool) bool {
    return std.mem.eql(u8, path, WANTIGNORE_PATH);
}

/// cleanLine turns one raw line into a cleaned pattern, or null for a blank
/// line or comment. The returned glob is allocated from `alloc`.
fn cleanLine(alloc: std.mem.Allocator, line: []const u8) !?Pattern {
    if (line.len == 0) return null;

    var i: usize = 0;
    var negated = false;
    if (line[i] == '!') {
        negated = true;
        i += 1;
    } else if (line[i] == '\\' and line.len > 1 and line[i + 1] == '!') {
        // An escaped '!' is a literal pattern character.
        i += 1;
    }

    // A '#' at the start (not escaped) begins a comment.
    if (i < line.len and line[i] == '#' and !isEscaped(line, i)) return null;

    // Trim trailing whitespace unless it is backslash-escaped.
    var end = line.len;
    while (end > i) {
        const c = line[end - 1];
        if (c != ' ' and c != '\t') break;
        if (isEscaped(line, end - 1)) break;
        end -= 1;
    }
    if (end <= i) return null;

    var body = line[i..end];

    var dir_only = false;
    if (body.len > 0 and body[body.len - 1] == '/' and !isEscaped(body, body.len - 1)) {
        dir_only = true;
        body = body[0 .. body.len - 1];
    }
    if (body.len == 0) return null;

    var anchored = false;
    if (body[0] == '/') {
        anchored = true;
        body = body[1..];
    } else if (std.mem.indexOfScalar(u8, body, '/') != null) {
        anchored = true;
    }
    if (body.len == 0) return null;

    return .{
        .glob = try alloc.dupe(u8, body),
        .negated = negated,
        .dir_only = dir_only,
        .anchored = anchored,
    };
}

/// isEscaped reports whether the byte at `idx` is preceded by an odd number of
/// backslashes.
fn isEscaped(s: []const u8, idx: usize) bool {
    var bs: usize = 0;
    var k = idx;
    while (k > 0 and s[k - 1] == '\\') {
        bs += 1;
        k -= 1;
    }
    return bs % 2 == 1;
}

fn basename(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

/// matchSegments matches a slash-separated pattern against a slash-separated
/// path, honoring git's `**` rules: a non-final `**` segment matches zero or
/// more segments, and a final `**` segment matches one or more remaining
/// segments.
fn matchSegments(pat: []const u8, path: []const u8) bool {
    if (pat.len == 0) return path.len == 0;

    const p_end = std.mem.indexOfScalar(u8, pat, '/') orelse pat.len;
    const seg = pat[0..p_end];
    const rest_pat = if (p_end < pat.len) pat[p_end + 1 ..] else "";

    if (std.mem.eql(u8, seg, "**")) {
        if (rest_pat.len == 0) return path.len > 0;
        var rest = path;
        while (true) {
            if (matchSegments(rest_pat, rest)) return true;
            if (rest.len == 0) return false;
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return false;
            rest = rest[slash + 1 ..];
        }
    }

    if (path.len == 0) return false;
    const s_end = std.mem.indexOfScalar(u8, path, '/') orelse path.len;
    if (!matchSingle(seg, path[0..s_end])) return false;
    const rest_path = if (s_end < path.len) path[s_end + 1 ..] else "";
    return matchSegments(rest_pat, rest_path);
}

/// matchSingle matches a glob against one path segment (which contains no
/// `/`). Supported: `*`, `?`, `[...]` (with `!`/`^` negation and `a-z`
/// ranges), and `\` escapes. A `**` here behaves like `*`.
fn matchSingle(pat: []const u8, s: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star_pi: ?usize = null;
    var star_si: usize = 0;

    while (si < s.len) {
        if (pi < pat.len) {
            switch (pat[pi]) {
                '*' => {
                    star_pi = pi;
                    star_si = si;
                    pi += 1;
                    continue;
                },
                '?' => {
                    pi += 1;
                    si += 1;
                    continue;
                },
                '[' => {
                    var next: usize = pi;
                    if (matchClass(pat, &next, s[si])) {
                        pi = next;
                        si += 1;
                        continue;
                    }
                },
                '\\' => {
                    if (pi + 1 < pat.len and pat[pi + 1] == s[si]) {
                        pi += 2;
                        si += 1;
                        continue;
                    }
                },
                else => {
                    if (pat[pi] == s[si]) {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                },
            }
        }
        if (star_pi) |sp| {
            pi = sp + 1;
            star_si += 1;
            si = star_si;
            continue;
        }
        return false;
    }

    while (pi < pat.len and pat[pi] == '*') pi += 1;
    return pi == pat.len;
}

/// matchClass matches `c` against the character class starting at `pat[pi.*]`
/// (which must be '['), advancing `pi.*` past the closing ']'. Returns false
/// (and leaves `pi.*` unchanged) when the class is unterminated.
fn matchClass(pat: []const u8, pi: *usize, c: u8) bool {
    var i = pi.* + 1;
    var negate = false;
    if (i < pat.len and (pat[i] == '!' or pat[i] == '^')) {
        negate = true;
        i += 1;
    }

    var matched = false;
    var first = true;
    while (i < pat.len) {
        if (pat[i] == ']' and !first) {
            pi.* = i + 1;
            return matched != negate;
        }
        first = false;

        const lo = if (pat[i] == '\\' and i + 1 < pat.len) blk: {
            i += 1;
            break :blk pat[i];
        } else pat[i];

        if (i + 2 < pat.len and pat[i + 1] == '-' and pat[i + 2] != ']') {
            const hi = pat[i + 2];
            if (c >= lo and c <= hi) matched = true;
            i += 3;
        } else {
            if (c == lo) matched = true;
            i += 1;
        }
    }
    return false;
}

test "wantignore parses and matches gitignore patterns" {
    const alloc = std.testing.allocator;

    var wi = try WantIgnore.parse(alloc,
        \\# comment
        \\zig-out/
        \\zig-cache/
        \\*.log
        \\!important.log
        \\/root-only
        \\doc/*.html
        \\a/**/b
        \\
    );
    defer wi.deinit(alloc);

    // A trailing slash matches directories (and, via pruning, their contents).
    try std.testing.expect(wi.ignores("zig-out", true));
    try std.testing.expect(!wi.ignores("zig-out", false));
    try std.testing.expect(wi.ignores("deep/zig-cache", true));

    // Unanchored patterns match at any depth by basename.
    try std.testing.expect(wi.ignores("a/b/foo.log", false));
    try std.testing.expect(wi.ignores("foo.log", false));

    // Negation: the last matching pattern wins, so a negated pattern
    // re-includes a path matched by an earlier pattern.
    try std.testing.expect(!wi.ignores("a/important.log", false));
    try std.testing.expect(!wi.ignores("important.log", false));
    try std.testing.expect(wi.ignores("other.log", false));

    // Anchored patterns only match at the root.
    try std.testing.expect(wi.ignores("root-only", false));
    try std.testing.expect(!wi.ignores("sub/root-only", false));

    // `*` does not cross `/`.
    try std.testing.expect(wi.ignores("doc/x.html", false));
    try std.testing.expect(!wi.ignores("doc/sub/x.html", false));

    // `a/**/b` matches zero or more intermediate directories.
    try std.testing.expect(wi.ignores("a/b", false));
    try std.testing.expect(wi.ignores("a/x/b", false));
    try std.testing.expect(wi.ignores("a/x/y/b", false));
    try std.testing.expect(!wi.ignores("x/a/b", false));
}

test "wantignore trailing ** matches contents only" {
    const alloc = std.testing.allocator;
    var wi = try WantIgnore.parse(alloc, "abc/**\n");
    defer wi.deinit(alloc);

    try std.testing.expect(wi.ignores("abc/x", false));
    try std.testing.expect(wi.ignores("abc/x/y", false));
    try std.testing.expect(!wi.ignores("abc", true));
}

test "wantignore character classes and question marks" {
    const alloc = std.testing.allocator;
    var wi = try WantIgnore.parse(alloc, "file?.[ch]\n");
    defer wi.deinit(alloc);

    try std.testing.expect(wi.ignores("file1.c", false));
    try std.testing.expect(wi.ignores("fileA.h", false));
    try std.testing.expect(!wi.ignores("file10.c", false));
    try std.testing.expect(!wi.ignores("file1.o", false));
}

test "wantignore missing file yields an empty matcher" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var wi = try WantIgnore.load(std.testing.io, alloc, tmp.dir);
    defer wi.deinit(alloc);
    try std.testing.expect(!wi.ignores("anything", false));
    try std.testing.expect(!wi.ignores("anything", true));
}

test "wantignore filter adapts to the importer closure" {
    const alloc = std.testing.allocator;
    var wi = try WantIgnore.parse(alloc, "build/\n");
    defer wi.deinit(alloc);

    const f = wi.filter();
    try std.testing.expect(f.ignores("build", true));
    try std.testing.expect(!f.ignores("src", true));
}

test "wantignore always ignores itself and .want" {
    const alloc = std.testing.allocator;
    // Even with no patterns at all, the built-in exclusions apply.
    var wi = try WantIgnore.parse(alloc, "");
    defer wi.deinit(alloc);

    // The matcher's own file, at the root only.
    try std.testing.expect(wi.ignores(WANTIGNORE_PATH, false));
    try std.testing.expect(!wi.ignores("sub/" ++ WANTIGNORE_PATH, false));

    // `.want` itself, as a file or a directory, and anything under it.
    try std.testing.expect(wi.ignores(WANT_DIR_PATH, true));
    try std.testing.expect(wi.ignores(WANT_DIR_PATH, false));
    try std.testing.expect(wi.ignores(".want/local_db", true));
    try std.testing.expect(wi.ignores(".want/local_db/data.mdb", false));
    try std.testing.expect(wi.ignores(".want/job.log", false));

    // A sibling with the same prefix is ordinary source.
    try std.testing.expect(!wi.ignores(".wantfoo", false));
    try std.testing.expect(!wi.ignores(".wantfoo/keep.txt", false));
    // And a plain path is still included.
    try std.testing.expect(!wi.ignores("src/main.zig", false));
}

test "wantignoreFilter excludes only the root ignore file" {
    const f = wantignoreFilter();
    try std.testing.expect(f.ignores(WANTIGNORE_PATH, false));
    try std.testing.expect(!f.ignores("sub/" ++ WANTIGNORE_PATH, false));
    try std.testing.expect(!f.ignores(WANT_DIR_PATH, true));
    try std.testing.expect(!f.ignores("src/main.zig", false));
}

test {
    std.testing.refAllDecls(@This());
}
