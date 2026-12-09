const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys");
const exec = @import("exec");
const wantfs = @import("wantfs");
const spore = @import("spore");
const stores = @import("stores");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");
const pathset = @import("pathset.zig");
const models = @import("models.zig");
const planner = @import("planner.zig");

/// logErr logs a build failure unless this is a test build: tests exercise
/// failure cases on purpose, and the test runner fails a run that logs any
/// error. Routine job logs are test-silent for the same reason (see
/// sys/job.zig's logStart/logEnd).
fn logErr(comptime fmt: []const u8, args: anytype) void {
    if (comptime builtin.is_test) return;
    std.log.err(fmt, args);
}

const MODULE_CONFIG_PATH = models.MODULE_CONFIG_PATH;
const WANT_EXT = models.WANT_EXT;
const WANTS_EXT = models.WANTS_EXT;
const SPORE_EXT = models.SPORE_EXT;
const ModuleConfig = models.ModuleConfig;
const Target = models.Target;
const Plan = models.Plan;
const Sink = models.Sink;

/// renderDiags renders compile diagnostics against the config source they
/// refer to, as `WANT:<line>:<col>: <msg>` lines. The result is owned by
/// `alloc`; an empty diagnostics set renders to an empty slice.
pub fn renderDiags(alloc: std.mem.Allocator, src: []const u8, diags: *const spore.Diagnostics) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    for (diags.items.items) |d| {
        if (buf.items.len > 0) try buf.append(alloc, '\n');
        const pos = lineCol(src, d.beg);
        const text = try std.fmt.allocPrint(alloc, "WANT:{d}:{d}: {s}", .{ pos.line, pos.col, d.msg });
        defer alloc.free(text);
        try buf.appendSlice(alloc, text);
    }
    return buf.toOwnedSlice(alloc);
}

/// lineCol converts a byte offset into a 1-based line/column pair.
fn lineCol(src: []const u8, offset: u32) struct { line: usize, col: usize } {
    var line: usize = 1;
    var col: usize = 1;
    for (src, 0..) |c, i| {
        if (i >= offset) break;
        if (c == '\n') {
            line += 1;
            col = 1;
        } else {
            col += 1;
        }
    }
    return .{ .line = line, .col = col };
}

/// validatePlan checks the planned targets against each other and the
/// module's source tree (DESIGN step 3): every unit output path must not
/// already exist in the source tree, and no two targets may claim
/// overlapping outputs. Returns null when the plan is valid; otherwise a
/// newline-separated list of the violations (owned by `alloc`). No logging
/// happens here; the caller logs the violations and fails the build.
pub fn validatePlan(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, srcfs: wantfs.Segment, p: Plan) !?[]u8 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    var wrote = false;

    // A unit output must not already exist in the source tree (DESIGN).
    // Unit outputs are few, so instead of indexing every source path, collect
    // the output paths and scan the tree once, marking which ones it holds.
    // A path is present when the tree has an entry at it or, for a directory,
    // at it with a trailing slash: directories are stored with a trailing
    // slash, and an output path never carries one.
    const UnitOut = struct { path: []u8, present: bool = false };
    var unit_outs: std.ArrayList(UnitOut) = .empty;
    defer {
        for (unit_outs.items) |u| alloc.free(u.path);
        unit_outs.deinit(alloc);
    }
    for (p.targets) |t| {
        const frame = fileDir(t.defined_at.path);
        for (t.output) |o| switch (o) {
            .unit => |out| try unit_outs.append(alloc, .{ .path = try joinPath(alloc, frame, out) }),
            .prefix, .suffix, .empty, .all => {},
        };
    }
    if (unit_outs.items.len > 0) {
        var it = try wantfs.Iter.init(io, alloc, ro, srcfs, .{});
        defer it.deinit();
        while (try it.next(io)) |entry| {
            // The info entry is the file itself; extents share its path.
            if (entry.key.end_at != 0) continue;
            const path = std.mem.trimEnd(u8, entry.key.path, "/");
            for (unit_outs.items) |*u| {
                if (!u.present and std.mem.eql(u8, u.path, path)) u.present = true;
            }
        }
    }
    var out_i: usize = 0;
    for (p.targets) |t| {
        for (t.output) |o| switch (o) {
            .unit => {
                const u = unit_outs.items[out_i];
                out_i += 1;
                if (u.present) {
                    if (wrote) try buf.writer.writeByte('\n');
                    try buf.writer.print("plan: {s}: output '{s}' already exists in the source tree", .{ t.defined_at.path, u.path });
                    wrote = true;
                }
            },
            .prefix, .suffix, .empty, .all => {},
        };
    }

    // No two targets may claim overlapping outputs: the build's results
    // would otherwise depend on the order they are merged in.
    for (p.targets, 0..) |ta, i| {
        const frame_a = fileDir(ta.defined_at.path);
        for (p.targets[i + 1 ..]) |tb| {
            const frame_b = fileDir(tb.defined_at.path);
            for (ta.output) |oa| {
                for (tb.output) |ob| {
                    if (try outputsCollide(alloc, frame_a, oa, frame_b, ob)) {
                        const da = try describeSpec(alloc, frame_a, oa);
                        defer alloc.free(da);
                        const db = try describeSpec(alloc, frame_b, ob);
                        defer alloc.free(db);
                        if (wrote) try buf.writer.writeByte('\n');
                        try buf.writer.print("plan: {s} ({s}) and {s} ({s}) claim overlapping outputs", .{ ta.defined_at.path, da, tb.defined_at.path, db });
                        wrote = true;
                    }
                }
            }
        }
    }

    const issues = try buf.toOwnedSlice();
    if (issues.len == 0) {
        alloc.free(issues);
        return null;
    }
    return issues;
}

/// SpecKind classifies an output spec for the collision check: unit and
/// prefix specs resolve to a module-frame path (by joining their target's
/// root); a suffix spec matches any depth under its root and does not
/// resolve to a single path.
const SpecKind = enum { unit, prefix, suffix };

fn specKind(spec: pathset.PathSet) SpecKind {
    return switch (spec) {
        .unit => .unit,
        .prefix => .prefix,
        .suffix => .suffix,
        // `empty` matches nothing and `all` matches everything; neither
        // resolves to a single path, so both read as the path-agnostic suffix
        // kind here. `all` is short-circuited in outputsCollide.
        .empty, .all => .suffix,
    };
}

/// specStr returns the string a spec carries (an empty or all spec reads as "").
fn specStr(spec: pathset.PathSet) []const u8 {
    return switch (spec) {
        .unit, .prefix, .suffix => |p| p,
        .empty, .all => "",
    };
}

/// specIsAll reports whether `spec` claims every path.
fn specIsAll(spec: pathset.PathSet) bool {
    return switch (spec) {
        .all => true,
        else => false,
    };
}

/// specIsEmpty reports whether `spec` claims no paths.
fn specIsEmpty(spec: pathset.PathSet) bool {
    return switch (spec) {
        .empty => true,
        else => false,
    };
}

/// joinPath joins a target's root with a frame-relative path: "a/b" ++
/// "c.txt" is "a/b/c.txt"; an empty root is the module root, so the path is
/// unchanged. The result is owned by `alloc`.
fn joinPath(alloc: std.mem.Allocator, root: []const u8, p: []const u8) ![]u8 {
    if (root.len == 0) return alloc.dupe(u8, p);
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, p });
}

/// related reports whether `path` is `dir` itself or lies beneath it,
/// respecting path boundaries ("a/bc" is not under "a/b").
fn related(path: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, path, dir)) return true;
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

/// fileDir returns the directory component of `path` (everything up to the
/// last slash), or "" when the path has none. A target's frame — the
/// directory its output specs live in — is the fileDir of its planning file
/// (defined_at.path).
fn fileDir(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[0..i] else "";
}

/// resolveSpec resolves a unit/prefix output spec to its module-frame path
/// (its target's root joined with the spec); a suffix spec matches any
/// depth under its root and resolves to null. The result is owned by
/// `alloc`.
fn resolveSpec(alloc: std.mem.Allocator, root: []const u8, spec: pathset.PathSet) !?[]u8 {
    return switch (specKind(spec)) {
        .unit, .prefix => try joinPath(alloc, root, specStr(spec)),
        .suffix => null,
    };
}

/// unitUnderSuffix reports whether the module-frame file `full` lies in a
/// suffix spec's extent: beneath the spec's root, with a frame-relative
/// path ending in the suffix.
fn unitUnderSuffix(root: []const u8, suffix: []const u8, full: []const u8) bool {
    if (!related(full, root)) return false;
    // Strip the root (and its separator) to get the frame-relative path.
    const rel = if (full.len > root.len) full[root.len + 1 ..] else "";
    return std.mem.endsWith(u8, rel, suffix);
}

/// outputsCollide conservatively reports whether two targets' output specs
/// could produce the same module-frame path. The unit/prefix checks mirror
/// PathSet's contains/intersects semantics on the joined paths; suffix
/// extents are checked by root relatedness (a suffix matches any depth
/// under its root, so related roots with compatible suffixes overlap).
/// A conservative yes may over-approximate a disjoint pair; a no is exact.
fn outputsCollide(alloc: std.mem.Allocator, root_a: []const u8, oa: pathset.PathSet, root_b: []const u8, ob: pathset.PathSet) !bool {
    // `all` claims every path, so it collides with any non-empty spec; `empty`
    // claims nothing and collides with nothing.
    if (specIsAll(oa)) return !specIsEmpty(ob);
    if (specIsAll(ob)) return !specIsEmpty(oa);

    const ra = try resolveSpec(alloc, root_a, oa);
    defer if (ra) |r| alloc.free(r);
    const rb = try resolveSpec(alloc, root_b, ob);
    defer if (rb) |r| alloc.free(r);
    const sa = specStr(oa);
    const sb = specStr(ob);
    return switch (specKind(oa)) {
        .unit => switch (specKind(ob)) {
            .unit => std.mem.eql(u8, ra.?, rb.?),
            .prefix => std.mem.startsWith(u8, ra.?, rb.?),
            .suffix => unitUnderSuffix(root_b, sb, ra.?),
        },
        .prefix => switch (specKind(ob)) {
            .unit => std.mem.startsWith(u8, rb.?, ra.?),
            .prefix => std.mem.startsWith(u8, ra.?, rb.?) or std.mem.startsWith(u8, rb.?, ra.?),
            .suffix => related(ra.?, root_b),
        },
        .suffix => switch (specKind(ob)) {
            .unit => unitUnderSuffix(root_a, sa, rb.?),
            .prefix => related(rb.?, root_a),
            .suffix => (related(root_a, root_b) or related(root_b, root_a)) and
                (std.mem.endsWith(u8, sa, sb) or std.mem.endsWith(u8, sb, sa)),
        },
    };
}

/// describeSpec renders one output spec for logging, framed by its target's
/// root: e.g. `build/unit "app"` or `a/b/suffix ".pb.go"`. The result is
/// owned by `alloc`.
fn describeSpec(alloc: std.mem.Allocator, root: []const u8, spec: pathset.PathSet) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    if (root.len > 0) try buf.writer.print("{s}/", .{root});
    switch (spec) {
        .unit => |p| try buf.writer.print("unit \"{s}\"", .{p}),
        .prefix => |p| try buf.writer.print("prefix \"{s}\"", .{p}),
        .suffix => |p| try buf.writer.print("suffix \"{s}\"", .{p}),
        .empty => try buf.writer.writeAll("empty"),
        .all => try buf.writer.writeAll("all"),
    }
    return buf.toOwnedSlice();
}

/// describeSpecs renders a spec list for logging: `none`, or
/// comma-separated `unit "x"` / `prefix "x"` / `suffix "x"` entries. The
/// result is owned by `alloc`.
fn describeSpecs(alloc: std.mem.Allocator, specs: []const pathset.PathSet) ![]u8 {
    if (specs.len == 0) return alloc.dupe(u8, "none");
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    for (specs, 0..) |spec, i| {
        if (i > 0) try buf.writer.writeAll(", ");
        switch (spec) {
            .unit => |p| try buf.writer.print("unit \"{s}\"", .{p}),
            .prefix => |p| try buf.writer.print("prefix \"{s}\"", .{p}),
            .suffix => |p| try buf.writer.print("suffix \"{s}\"", .{p}),
            .empty => try buf.writer.writeAll("empty"),
            .all => try buf.writer.writeAll("all"),
        }
    }
    return buf.toOwnedSlice();
}

/// filterInputTree builds the tree of `srcfs` files the target may read: every
/// file whose path one of the target's input specs contains, minus the paths
/// the target's own outputs claim (DESIGN: a target's inputs implicitly
/// exclude its output paths). Extent entries follow their file's info entry.
/// The result is built in `s` (the store srcfs lives in).
pub fn filterInputTree(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, srcfs: wantfs.Segment, t: Target) !wantfs.Segment {
    return filterInputTreeAt(io, alloc, s, srcfs, t, "");
}

/// filterInputTreeAt is filterInputTree for a tree rooted at `prefix` in the
/// module frame: an entry at `rel` is matched as `prefix` + "/" + `rel` (the
/// prefix itself for a root entry), so a submodule's tree can be read through
/// its parent's input specs. An empty prefix is the module itself.
pub fn filterInputTreeAt(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, srcfs: wantfs.Segment, t: Target, prefix: []const u8) !wantfs.Segment {
    // Fast path: when the tree is a module-frame part (empty prefix) that one
    // input spec covers entirely and no output spec can claim any of it, the
    // filtered tree is the part itself. This is the common case for a target
    // reading another target's whole result (e.g. a fetched package tree), and
    // it avoids decoding the part entry by entry.
    if (prefix.len == 0) {
        const span = try srcfs.spanAlloc(io, alloc, s.ro());
        defer wantfs.freeSpan(alloc, span);
        const beg = boundPath(span.beg);
        const end = boundPath(span.end);
        if (inputCoversSpan(t, beg, end) and !try outputsReach(alloc, t, beg, end)) return srcfs;
    }

    var it = try wantfs.Iter.init(io, alloc, s.ro(), srcfs, .{});
    defer it.deinit();
    var w = try wantfs.Writer.init(alloc, s.wo());
    defer w.deinit();
    while (try it.next(io)) |entry| {
        var owned: ?[]u8 = null;
        defer if (owned) |p| alloc.free(p);
        const full = if (prefix.len == 0)
            entry.key.path
        else if (entry.key.path.len == 0)
            prefix
        else blk: {
            owned = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix, entry.key.path });
            break :blk owned.?;
        };
        if (!inputContains(t, full)) continue;
        if (try outputContains(alloc, t, full)) continue;
        try w.push(io, .{ .key = .{ .path = full, .end_at = entry.key.end_at }, .value = entry.value });
    }
    return (try w.flush(io)).clone(alloc);
}

/// boundPath returns the path a span bound names ("" for an unbounded edge).
fn boundPath(bound: wantfs.KeySpan.Bound) []const u8 {
    return switch (bound) {
        .include, .exclude => |k| k.path,
        .none => "",
    };
}

/// inputCoversSpan reports whether one of the target's input specs contains
/// every path in [beg, end]. Paths are ordered, so a prefix spec covers the
/// whole range when it covers both ends; a unit spec covers only a one-path
/// range. Suffix specs never prove full coverage.
fn inputCoversSpan(t: Target, beg: []const u8, end: []const u8) bool {
    for (t.input) |spec| switch (spec) {
        .all => return true,
        .prefix => |p| {
            if (std.mem.startsWith(u8, beg, p) and std.mem.startsWith(u8, end, p)) return true;
        },
        .unit => |p| {
            if (std.mem.eql(u8, beg, p) and std.mem.eql(u8, end, p)) return true;
        },
        else => {},
    };
    return false;
}

/// outputsReach conservatively reports whether any of the target's output
/// specs could claim a path in [beg, end]. A suffix or `all` spec is always
/// reported as reaching; a unit/prefix spec reaches when its extent starts at
/// or before the range's end, since everything it covers sorts at or after
/// its resolved path. (`beg` is unused by that rule; it is kept from the
/// span so callers read symmetrically.)
fn outputsReach(alloc: std.mem.Allocator, t: Target, beg: []const u8, end: []const u8) !bool {
    _ = beg;
    const frame = fileDir(t.defined_at.path);
    for (t.output) |o| switch (o) {
        .empty => {},
        .all, .suffix => return true,
        .unit, .prefix => |p| {
            const full = try joinPath(alloc, frame, p);
            defer alloc.free(full);
            if (wantfs.comparePaths(full, end) != .gt) return true;
        },
    };
    return false;
}

/// inputContains reports whether any of the target's input specs contains
/// `path` (module-root-relative; the spec list is implicitly OR'd).
fn inputContains(t: Target, path: []const u8) bool {
    for (t.input) |spec| {
        if (spec.contains(path)) return true;
    }
    return false;
}

/// outputContains reports whether `path` lies in the target's output extent
/// (module frame): unit and prefix specs match from the target's frame; a
/// suffix spec matches any depth under the frame ending in the suffix.
fn outputContains(alloc: std.mem.Allocator, t: Target, path: []const u8) !bool {
    const frame = fileDir(t.defined_at.path);
    for (t.output) |o| switch (o) {
        .empty => {},
        .all => return true,
        .unit => |p| {
            const full = try joinPath(alloc, frame, p);
            defer alloc.free(full);
            if (std.mem.eql(u8, path, full)) return true;
        },
        .prefix => |p| {
            const full = try joinPath(alloc, frame, p);
            defer alloc.free(full);
            if (std.mem.startsWith(u8, path, full)) return true;
        },
        .suffix => |suf| {
            if (!related(path, frame)) continue;
            const rel = if (path.len > frame.len) path[frame.len + 1 ..] else "";
            if (std.mem.endsWith(u8, rel, suf)) return true;
        },
    };
    return false;
}

/// BuiltFile is one shaped output file: its final module-frame path, mode,
/// and bytes. Strings and data are allocated from the shaping allocator;
/// free the list with freeBuiltFiles.
pub const BuiltFile = struct {
    path: []const u8,
    mode: u32,
    data: []const u8,
};

/// freeBuiltFiles frees a shaped file list's paths, data, and the slice
/// itself.
pub fn freeBuiltFiles(alloc: std.mem.Allocator, files: []BuiltFile) void {
    for (files) |f| {
        alloc.free(f.path);
        alloc.free(f.data);
    }
    alloc.free(files);
}

/// frameContains reports whether a frame-relative file path is contained by
/// a target output spec (specs are frame-relative; no root join here).
fn frameContains(spec: pathset.PathSet, rel: []const u8) bool {
    return switch (spec) {
        .empty => false,
        .all => true,
        .unit => |p| std.mem.eql(u8, p, rel),
        .prefix => |p| std.mem.startsWith(u8, rel, p),
        .suffix => |p| std.mem.endsWith(u8, rel, p),
    };
}

/// InputPart is one derived tree a target's input is drawn from: the
/// finished result of a target it needs, or a submodule's sources or built
/// files. `prefix` is where the part's root sits in the module frame (""
/// for a tree already in module-frame paths, a submodule's root for its
/// sources).
pub const InputPart = struct {
    seg: wantfs.Segment,
    prefix: []const u8 = "",
};

/// inputTree builds the tree a target reads: the derived filesystem's state
/// for it. It is this module's sources that the target's input specs name
/// (its own outputs implicitly excluded, see filterInputTree), overlaid with
/// each derived part, filtered the same way. Later parts replace earlier
/// entries under the same key. The caller must have waited for every derived
/// part's producer first.
pub fn inputTree(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, srcfs: wantfs.Segment, t: Target, derived: []const InputPart) !wantfs.Segment {
    var parts = std.array_list.Managed(wantfs.Segment).init(alloc);
    defer parts.deinit();
    try parts.append(try filterInputTree(io, alloc, s, srcfs, t));
    for (derived) |part| {
        try parts.append(try filterInputTreeAt(io, alloc, s, part.seg, t, part.prefix));
    }
    return wantfs.merge(io, alloc, s, parts.items);
}

/// placeResult converts a finished target's produced FS into the derived
/// filesystem: the produced paths positioned in module-frame. A unit target's
/// whole FS shifts beneath its single derived output path (entry "" lands
/// exactly there, a tree becomes the subtree beneath it); a multi target's
/// files are filtered to its declared outputs (a path it did not declare is
/// dropped) and shifted beneath the target's frame.
pub fn placeResult(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, t: Target, produced: wantfs.Segment) !wantfs.Segment {
    const frame = fileDir(t.defined_at.path);
    if (t.unit == 1 and t.output.len == 1) {
        const loc = try joinPath(alloc, frame, specStr(t.output[0]));
        defer alloc.free(loc);
        return shiftTree(io, alloc, s, produced, loc);
    }

    var it = try wantfs.Iter.init(io, alloc, s.ro(), produced, .{});
    defer it.deinit();
    var w = try wantfs.Writer.init(alloc, s.wo());
    defer w.deinit();
    while (try it.next(io)) |entry| {
        var declared = false;
        for (t.output) |o| {
            if (frameContains(o, entry.key.path)) {
                declared = true;
                break;
            }
        }
        if (!declared) continue;
        try w.push(io, entry);
    }
    const filtered = try (try w.flush(io)).clone(alloc);
    if (frame.len == 0) return filtered;
    // shiftTree reads `filtered` and builds its own segment; the intermediate
    // clone is no longer needed once the shift is done.
    const shifted = try shiftTree(io, alloc, s, filtered, frame);
    filtered.deinit(alloc);
    return shifted;
}

/// shiftTree re-roots `seg` beneath the directory `prefix`: the entry at ""
/// lands at `prefix` itself, every other entry beneath it. (addPrefix
/// concatenates bytes, so it cannot insert the separator a tree shift needs;
/// this is the segment-level form of shapeUnit's path rewrite.)
fn shiftTree(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, seg: wantfs.Segment, prefix: []const u8) !wantfs.Segment {
    var it = try wantfs.Iter.init(io, alloc, s.ro(), seg, .{});
    defer it.deinit();
    var w = try wantfs.Writer.init(alloc, s.wo());
    defer w.deinit();
    while (try it.next(io)) |entry| {
        const rel = entry.key.path;
        const full = if (rel.len == 0)
            // The root entry: a directory root keeps the trailing slash it is
            // stored with (see wantfs.comparePaths), so it still sorts before
            // its children; a file root lands exactly at the prefix.
            if (entry.value == .info and (entry.value.info.mode & 0o170000) == 0o040000)
                try std.fmt.allocPrint(alloc, "{s}/", .{prefix})
            else
                try alloc.dupe(u8, prefix)
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix, rel });
        defer alloc.free(full);
        try w.push(io, .{ .key = .{ .path = full, .end_at = entry.key.end_at }, .value = entry.value });
    }
    return (try w.flush(io)).clone(alloc);
}

/// shapeResult folds one finished target's produced FS into module-frame
/// output files. A unit target's entire produced FS shifts into place
/// beneath its single derived output path (DESIGN: the returned value from
/// do is rooted at the file's name — a flat single-file FS lands exactly
/// there, a tree becomes the subtree beneath it), so no output filtering
/// happens and no path can be undeclared. A multi target's files are
/// filtered to its declared outputs (in the target's frame — a file
/// written to an undeclared path fails the target); on
/// error.UndeclaredOutput the offending frame-relative path is rendered
/// into `undeclared` (owned by `alloc`). The file list is owned by
/// `alloc`; free it with freeBuiltFiles.
pub fn shapeResult(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, t: Target, produced: wantfs.Segment, undeclared: *?[]u8) ![]BuiltFile {
    if (t.unit == 1 and t.output.len == 1) {
        return shapeUnit(alloc, io, ro, t, produced);
    }
    var files = std.array_list.Managed(BuiltFile).init(alloc);
    errdefer {
        for (files.items) |f| {
            alloc.free(f.path);
            alloc.free(f.data);
        }
        files.deinit();
    }

    var it = try wantfs.Iter.init(io, alloc, ro, produced, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        // The info entry is the file itself; extents share its path.
        if (entry.key.end_at != 0) continue;
        const rel = entry.key.path;
        var kept = false;
        for (t.output) |o| {
            if (frameContains(o, rel)) {
                kept = true;
                break;
            }
        }
        if (!kept) {
            undeclared.* = try alloc.dupe(u8, rel);
            return error.UndeclaredOutput;
        }
        const data = try wantfs.readFileAlloc(io, alloc, ro, produced, rel);
        errdefer alloc.free(data);
        try files.append(.{
            .path = try joinPath(alloc, fileDir(t.defined_at.path), rel),
            .mode = switch (entry.value) {
                .info => |i| i.mode,
                else => 0o100644,
            },
            .data = data,
        });
    }
    return files.toOwnedSlice();
}

/// shapeUnit shifts a unit target's entire produced FS under its single
/// derived output path: entry "" (a flat single-file FS) lands exactly at
/// the output path; any other entry lands beneath it. File data is
/// accumulated from the same iteration pass (info entry, then its
/// extents).
fn shapeUnit(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, t: Target, produced: wantfs.Segment) ![]BuiltFile {
    const loc = try joinPath(alloc, fileDir(t.defined_at.path), specStr(t.output[0]));
    defer alloc.free(loc);

    var files = std.array_list.Managed(BuiltFile).init(alloc);
    errdefer {
        for (files.items) |f| {
            alloc.free(f.path);
            alloc.free(f.data);
        }
        files.deinit();
    }

    var it = try wantfs.Iter.init(io, alloc, ro, produced, .{});
    defer it.deinit();
    var path: ?[]u8 = null;
    var mode: u32 = 0o100644;
    var data: std.ArrayListUnmanaged(u8) = .empty;
    defer data.deinit(alloc);
    defer if (path) |p| alloc.free(p);

    while (try it.next(io)) |entry| {
        switch (entry.value) {
            .info => |info| {
                // Flush the previous file; its extents have all arrived.
                if (path) |p| {
                    try files.append(.{ .path = p, .mode = mode, .data = try alloc.dupe(u8, data.items) });
                    path = null;
                    data.clearRetainingCapacity();
                }
                // The unit output shifts the FS's root entry to the output
                // path itself; deeper entries land beneath it. A directory
                // root keeps the trailing slash it is stored with (see
                // wantfs.comparePaths), so it still sorts before its children.
                const rel = entry.key.path;
                path = if (rel.len == 0)
                    if ((info.mode & 0o170000) == 0o040000)
                        try std.fmt.allocPrint(alloc, "{s}/", .{loc})
                    else
                        try alloc.dupe(u8, loc)
                else
                    try std.fmt.allocPrint(alloc, "{s}/{s}", .{ loc, rel });
                mode = info.mode;
            },
            .extent => |ext| {
                const start = data.items.len;
                try data.resize(alloc, start + ext.len);
                const got = try ro.get(io, ext.ref, data.items[start..]);
                if (got != ext.len) return error.ShortRead;
            },
        }
    }
    if (path) |p| {
        try files.append(.{ .path = p, .mode = mode, .data = try alloc.dupe(u8, data.items) });
        path = null;
    }
    return files.toOwnedSlice();
}

/// logPlan writes one line per target: where the target came from (its
/// planning file), where its build lands (its frame and outputs), and what
/// it reads (its input specs) — the full picture of what the build will do
/// before anything runs.
pub fn logPlan(alloc: std.mem.Allocator, p: Plan) !void {
    for (p.targets, 0..) |t, i| {
        const inputs = try describeSpecs(alloc, t.input);
        defer alloc.free(inputs);
        const outputs = try describeSpecs(alloc, t.output);
        defer alloc.free(outputs);
        std.log.info("target[{d}] from {s}: frame \"{s}\" writes {s} reads {s}", .{ i, t.defined_at.path, fileDir(t.defined_at.path), outputs, inputs });
    }
}

/// planningPred selects the entries planning can reach: the .want/.wants
/// planning files themselves, the module config at the root, and the .sp
/// spore package sources their unqualified imports resolve against
/// (WantFSSource only imports .sp paths). Extents share their file's path, so
/// the suffix test covers them too.
fn planningPred(ent: wantfs.Entry) bool {
    const path = ent.key.path;
    return std.mem.eql(u8, path, MODULE_CONFIG_PATH) or
        std.mem.endsWith(u8, path, WANT_EXT) or
        std.mem.endsWith(u8, path, WANTS_EXT) or
        std.mem.endsWith(u8, path, SPORE_EXT);
}

/// isModuleConfig reports whether `path` names a module's root config: a WANT
/// file at any depth. Modules can be nested, so a WANT within a module roots
/// another module.
fn isModuleConfig(path: []const u8) bool {
    if (std.mem.eql(u8, path, MODULE_CONFIG_PATH)) return true;
    return path.len > MODULE_CONFIG_PATH.len and
        path[path.len - MODULE_CONFIG_PATH.len - 1] == '/' and
        std.mem.eql(u8, path[path.len - MODULE_CONFIG_PATH.len ..], MODULE_CONFIG_PATH);
}

/// within reports whether `path` is `dir` itself or lies beneath it,
/// respecting path boundaries ("a/bc" is not within "a/b"). An empty `dir` is
/// the root, so every path is within it.
fn within(dir: []const u8, path: []const u8) bool {
    if (dir.len == 0) return true;
    if (std.mem.eql(u8, path, dir)) return true;
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

/// nestedRoot returns the root among `nested` that `path` lies at or under,
/// or null when the path is outside every one. The roots are relative to the
/// same frame as `path`.
fn nestedRoot(nested: []const []const u8, path: []const u8) ?[]const u8 {
    for (nested) |r| {
        if (within(r, path)) return r;
    }
    return null;
}

/// JobMetadata describes one direct child job of a running build. A build
/// publishes it in its job's task state (see Ctx.hook), keyed by the child's
/// JobID, so the job-tree renderer can label build steps with the planning
/// file they came from and read the target's parsed input/output paths.
pub const JobMetadata = struct {
    /// job is the child's JobHandle: its index in the parent job's children
    /// list (see Job.spawn and Ctx.getChild).
    job: sys.Ctx.JobHandle,
    /// wantfile is the planning file the child's work is defined in
    /// (module-root-relative), e.g. "build/zig-pkg.want"; empty when the
    /// child is not tied to a planning file.
    wantfile: []const u8 = "",
    /// target is the parsed target a target or sink job runs; null for jobs
    /// not tied to a target (e.g. a submodule build). Its input/output specs
    /// and Work describe the parsed spore package.
    target: ?*const Target = null,
};

/// Build is state of a running Build: one module and its submodules. The
/// spore compilation service and Session live in the Planner
/// (src/want/planner.zig), which runs the planning pass inside the module's
/// want.plan job; each submodule is built by its own want.build job.
///
/// The Ctx (and the store it wraps) is caller-owned and must outlive the
/// Build.
pub const Build = struct {
    // Begin parameters
    jc: sys.Ctx,
    /// system backs the build's marshalling and its jobs/port setup; it
    /// outlives every job the build spawns.
    system: *sys.System,
    /// state is where the Build's own long-lived host data comes from: the
    /// module map and its keys, the submodule list and its roots, the target
    /// states, the Output's result list, and the values it unwraps from job
    /// results. The caller owns it and is expected to release it once the
    /// Output has been marshalled. Per-target working data uses jc.allocator
    /// instead, so it is freed as it is produced.
    state: std.mem.Allocator,
    /// srcfs is the srcfs passed to init.
    /// It is NOT necessarily the srcfs for the root module.
    /// e.g. if the root module contains submodules, then srcfs will need to have segments
    /// removed first.
    srcfs: wantfs.Segment,
    /// query is the build query: the OR'd PathSets selecting the targets to
    /// run. A target runs when its outputs could produce a path one of the
    /// specs contains, along with every target it needs, transitively. An
    /// empty list selects the whole plan (the default whole-module build).
    query: []const pathset.PathSet,
    /// publish makes run execute the plan's sinks after every selected target
    /// and every sub-build has succeeded (see run). A plain build ignores
    /// sinks even though the plan carries them.
    publish: bool = false,
    /// secrets are the named secrets supplied for a publish build, in command
    /// line order. Only publish builds consult them: the named ports are
    /// attached to the build/sink contexts of the planning files a WANT
    /// `.secrets` grant matches, and every name a directly queried target
    /// needs must be present or the build fails (see checkSecrets).
    secrets: []const exec.want_exec.NamedSecret = &.{},
    /// http are the named HTTP clients supplied for a publish build, in
    /// command line order. Like secrets they are only consulted on publish: a
    /// granted name resolves to the client spec a sink's http client is built
    /// from, and a missing one fails the build (see checkHttp).
    http: []const exec.want_exec.NamedHttp = &.{},
    /// metadata is the build's metadata namespace, carried into every
    /// BuildCtx and SinkCtx this build (and its sub-builds) hands out. It is
    /// empty for a workspace build and carries the "git" GitInfo entry for
    /// `build-git` (see models.gitMetadata).
    metadata: myccanon.NS,
    // End parameters

    // Begin Build state
    /// do_not_cache records that a result this build consumed (the plan, a
    /// target job, or a sub-build) was marked do_not_cache: something below
    /// the build read a cache mount, so the build's own result must not be
    /// cached. See Result.Ok.do_not_cache.
    do_not_cache: bool = false,
    /// cfgfs is this module's planning tree: the module config, the .want/.wants
    /// files to evaluate, and the .sp sources their imports resolve against,
    /// filtered from the module's source tree (see planningPred). Set by
    /// scanModules.
    cfgfs: wantfs.Segment = undefined,
    /// modules holds every module of the build, keyed by module root relative
    /// to the build's srcfs ("" is this module). Each value is the module's
    /// source tree: this module's is srcfs with a gap at each submodule root
    /// (see gapTree), a submodule's is its subtree picked out of srcfs. Set by
    /// scanModules.
    modules: std.StringHashMap(wantfs.Segment),
    /// submodules holds this module's direct submodules, in scan order: each
    /// one's root (relative to this module), its want.build child job, and the
    /// loaded result its dependents read. Set by scanModules.
    submodules: std.array_list.Managed(Submodule),
    /// modcfg is this module's parsed config, from the plan job's result. Set
    /// by plan.
    modcfg: ?ModuleConfig = null,
    /// child_budget is the ceiling every child job this build spawns receives:
    /// the build job's own budget (jc.budget), which want.launch already set to
    /// the module budget clamped to the root budget. The job's resource set is
    /// therefore the whole limit its subtree may draw, and the build does not
    /// claim anything itself. Set by init.
    child_budget: sys.Cost = .{},
    /// targets is this module's planned targets, from the plan job's result,
    /// in path order. Set by plan.
    targets: ?[]const Target = null,
    /// sinks is this module's planned sinks, from the plan job's result, in
    /// planning-file order; each Sink's target indexes `targets`. Set by plan.
    sinks: []const Sink = &.{},
    /// secret_grants is this module's planned secret grants, from the plan
    /// job's result: which planning files may access which named secrets. Set
    /// by plan; consulted only by publish builds.
    secret_grants: []const models.Secret = &.{},
    /// http_grants is this module's planned HTTP client grants, from the plan
    /// job's result: which planning files may access which named HTTP
    /// clients. Set by plan; consulted only by publish builds.
    http_grants: []const models.Http = &.{},
    /// target_states holds one entry per planned target, in plan order: a
    /// target's progress during run's target phase. makeTarget waits on the
    /// entries of the targets it needs before it starts. Set by run.
    target_states: []TargetState = &.{},
    /// target_lock guards target_states; target_cond wakes a target waiting
    /// on its needs when one of them finishes.
    target_lock: std.Io.Mutex = .init,
    target_cond: std.Io.Condition = .init,
    /// direct is run's direct-selection mask: the targets the build query
    /// names, before needs propagation. Sinks run only for direct targets,
    /// and only their planning files receive secret ports. Set by run.
    direct: []const bool = &.{},
    /// job_meta[jid] describes the build's direct child job `jid` (JobIDs
    /// are positions in the job's children list, see Job.spawn). Entries are
    /// registered as jobs spawn, under meta_lock, so a reader inside
    /// jobMetadata cannot see a torn table. Read through jobMetadata.
    job_meta: std.ArrayListUnmanaged(?JobMetadata) = .empty,
    /// meta_lock guards job_meta. It is a separate lock from the job's
    /// task-state lock: the latter only pins the Build while a viewer reads,
    /// this one serializes the child table itself.
    meta_lock: std.Io.Mutex = .init,
    // End Build state

    pub fn init(system: *sys.System, jc: sys.Ctx, state: std.mem.Allocator, srcfs: wantfs.Segment, query: []const pathset.PathSet, publish: bool, secrets: []const exec.want_exec.NamedSecret, http: []const exec.want_exec.NamedHttp, metadata: myccanon.NS) Build {
        const modules = std.StringHashMap(wantfs.Segment).init(state);
        return .{
            .jc = jc,
            .system = system,
            .state = state,
            .srcfs = srcfs,
            .query = query,
            .publish = publish,
            .secrets = secrets,
            .http = http,
            .metadata = metadata,
            .modules = modules,
            .submodules = std.array_list.Managed(Submodule).init(state),
            .child_budget = jc.budget,
        };
    }

    /// run is the entrypoint for running the build.
    pub fn run(self: *Build) !Output {
        const io = self.jc.io;
        const alloc = self.jc.allocator;

        try self.scanModules();
        try self.plan();

        // Publish this build's child-job metadata for the job-tree renderer:
        // the plan is known, and sub-build/target/sink entries register under
        // meta_lock as they spawn. The hook clears when run returns, before the
        // Build's memory is.
        self.jc.hook(@ptrCast(self));
        defer self.jc.unhook();

        // Select the targets the build query asks for: the targets whose
        // outputs could produce a query path, plus every target they need
        // (transitively, see planner.selectTargets). An empty query selects
        // the whole plan (the default whole-module build). Only selected
        // targets get a makeTarget future; the needs each one waits on are
        // selected too, so nothing waits on a target that will not run.
        const planned = self.targets orelse &.{};
        const selected = try planner.selectTargets(alloc, planned, self.query);
        defer alloc.free(selected);
        // direct marks the targets the query names itself. Sinks run only for
        // direct targets, and only their files receive secret ports: a target
        // pulled in to satisfy a need is an implementation detail of the
        // directly queried work, not something the user asked to publish.
        self.direct = try planner.selectDirect(alloc, planned, self.query);
        defer {
            alloc.free(self.direct);
            self.direct = &.{};
        }
        // A publish build must be able to grant every secret its directly
        // queried files are configured to receive. Fail before any target
        // runs, so a missing secret never produces a partial publish.
        if (self.publish) {
            try self.checkSecrets(planned);
            try self.checkHttp(planned);
        }

        // Start the submodule builds this build needs: the submodule the query
        // reaches (with the query restricted to it), plus any submodule a
        // selected target reads. The rest are not built at all.
        try self.startSubbuilds(planned, selected);

        // Run every selected target concurrently: each makeTarget call blocks
        // until the targets it needs have finished, then assembles its input
        // tree from the derived filesystem (sources overlaid with those
        // results) and runs its mvm.apply child job to completion. The futures
        // are all started before the first is awaited, so a target only ever
        // waits on its needs, not on unrelated targets.
        //
        // results is parallel to planned: one entry per plan target, in plan
        // order. Every slot starts as skipped and is overwritten in place when
        // its target runs, so a caller can look up a target's result by its
        // plan slot even when the query selected only some targets.
        var results = try self.state.alloc(Result, planned.len);
        for (results) |*r| r.* = .{ .skipped = {} };

        var spawning = std.array_list.Managed(std.Io.Future(anyerror!sys.Ctx.JobHandle)).init(alloc);
        defer spawning.deinit();
        // spawn_slots[i] is the plan slot of the target whose future is
        // spawning.items[i], so a finished job's result lands at its slot.
        var spawn_slots = std.array_list.Managed(usize).init(alloc);
        defer spawn_slots.deinit();
        var selected_count: usize = 0;
        if (planned.len > 0) {
            self.target_states = try self.state.alloc(TargetState, planned.len);
            for (self.target_states) |*state| state.* = .{};
            for (planned, 0..) |t, i| {
                if (!selected[i]) continue;
                selected_count += 1;
                // Record the slot before the future: if the future append
                // fails, the zip below still covers every live future.
                try spawn_slots.append(i);
                try spawning.append(io.async(makeTarget, .{ self, @intCast(i), t }));
            }
        }
        std.log.info("build: module: {d} of {d} target(s) selected", .{ selected_count, planned.len });
        // Every makeTarget future is awaited even when one fails: each task
        // owns a child job and borrows this Build, so none may outlive run.
        // The first error is remembered and returned once the target phase has
        // wound down.
        var target_jobs = std.array_list.Managed(TargetJob).init(alloc);
        defer target_jobs.deinit();
        var phase_err: ?anyerror = null;
        for (spawning.items, spawn_slots.items) |*fut, slot| {
            const id = fut.await(io) catch |err| {
                if (phase_err == null) phase_err = err;
                continue;
            };
            target_jobs.append(.{ .id = id, .slot = slot }) catch |err| {
                if (phase_err == null) phase_err = err;
            };
        }
        if (phase_err) |err| return err;

        // Collect every target's finished result, writing it into its plan
        // slot. Each job is already done (makeTarget waited for it), so this
        // reads its recorded result. A failed target is an err result; a
        // job-level fault (or an unreadable result) is logged and leaves the
        // slot skipped. Either way the build reports it in all_ok instead of
        // failing.
        var all_ok: bool = true;
        for (target_jobs.items) |tj| {
            const fut = try self.jc.future(tj.id);
            const res = fut.await(io) catch |err| {
                logErr("build: target job {d} failed: {s}", .{ tj.id, @errorName(err) });
                all_ok = false;
                continue;
            };
            switch (res) {
                .ok => |ok| {
                    if (ok.do_not_cache) self.do_not_cache = true;
                    const produced = self.system.unwrapAnyValue(wantfs.Segment, io, self.state, ok.value) catch |err| {
                        logErr("build: target job {d}: unreadable result: {s}", .{ tj.id, @errorName(err) });
                        all_ok = false;
                        continue;
                    };
                    results[tj.slot] = .{ .ok = produced };
                },
                .err => |val| {
                    all_ok = false;
                    self.logFailure("target", tj.id, val);
                    results[tj.slot] = .{ .err = val };
                },
            }
        }

        // The sub-builds have been running since scanModules, concurrently
        // with this module's plan and targets; loading their results is the
        // build's last step.
        try self.awaitSubbuilds();

        // The whole build is green: with publish, run the plan's sinks. A
        // sink belongs to a unit target and consumes that target's do output
        // (kept in its TargetState.raw); only sinks whose target the query
        // selected run. Sinks are independent, so every one is scheduled
        // before any is awaited and a failure never cancels or blocks the
        // others; any failure leaves the build not-ok.
        if (self.publish and all_ok) try self.runSinks(planned, selected, &all_ok);

        // Compose this module's output: every successful target's placed
        // result, plus every submodule's output placed at its root (a
        // submodule's output already contains its own submodules'). Sources
        // are not copied in; srcfs stays the original files. The merged output
        // outlives the build call (execBuild marshals it after run returns),
        // so it belongs to the build's state arena, not the job allocator.
        var out_parts = std.array_list.Managed(wantfs.Segment).init(self.state);
        defer out_parts.deinit();
        for (self.target_states[0..planned.len]) |state| {
            if (state.produced) |produced| try out_parts.append(produced);
        }
        for (self.submodules.items) |sm| {
            if (sm.outfs) |outfs| try out_parts.append(outfs);
        }
        const outfs = try wantfs.merge(io, self.state, self.jc.store, out_parts.items);

        const modcfg = self.modcfg orelse return error.NotAModule;
        return .{
            .srcfs = self.srcfs,
            .outfs = outfs,
            .modcfg = modcfg,
            .targets = self.targets orelse &.{},
            .results = results,
            .all_ok = all_ok,
            .do_not_cache = self.do_not_cache,
        };
    }

    /// jobMetadata returns this build's direct child job `jid`'s metadata, or
    /// null when `jid` is not a build child (or has not been registered yet:
    /// a target job registers as it spawns). It takes meta_lock, so it is
    /// safe to call while a viewer holds the job's task-state read lock; the
    /// returned slices and target borrow this Build. The cast is the reader's
    /// shared lock: a `*const Build` view still needs the mutex to be mutable.
    pub fn jobMetadata(self: *const Build, jid: sys.Ctx.JobHandle) ?JobMetadata {
        const lock: *std.Io.Mutex = @constCast(&self.meta_lock);
        lock.lockUncancelable(self.jc.io);
        defer lock.unlock(self.jc.io);
        if (jid >= self.job_meta.items.len) return null;
        return self.job_meta.items[jid];
    }

    /// publishJobMeta records `meta` for the child job it names, under
    /// meta_lock so a concurrent reader cannot see a torn entry.
    fn publishJobMeta(self: *Build, meta: JobMetadata) void {
        self.meta_lock.lockUncancelable(self.jc.io);
        defer self.meta_lock.unlock(self.jc.io);
        self.setJobMeta(meta);
    }

    /// setJobMeta stores `meta` at its job id, growing the table (with null
    /// entries) when jobs registered out of order left gaps.
    fn setJobMeta(self: *Build, meta: JobMetadata) void {
        const index: usize = meta.job;
        if (index >= self.job_meta.items.len) {
            const old = self.job_meta.items.len;
            self.job_meta.resize(self.state, index + 1) catch return;
            @memset(self.job_meta.items[old..], null);
        }
        self.job_meta.items[index] = meta;
    }

    /// runSinks is the build's publish phase: it runs every selected unit
    /// target's sink. Each sink is a want.sink child job carrying the target's
    /// do result, so the sink proc receives its SinkCtx (jobs port, input,
    /// internet) from the op. Every job is scheduled before any is awaited:
    /// sinks run in parallel, and one sink's failure never cancels or blocks
    /// another — it only clears all_ok.
    fn runSinks(self: *Build, planned: []const Target, selected: []const bool, all_ok: *bool) !void {
        const io = self.jc.io;
        const alloc = self.jc.allocator;
        if (self.sinks.len == 0) return;

        // sink_for maps a plan target index to its sink. At most one unit
        // file defines each target, so at most one sink names it.
        const sink_for = try alloc.alloc(?models.SinkWork, planned.len);
        defer alloc.free(sink_for);
        for (sink_for) |*s| s.* = null;
        for (self.sinks) |s| {
            if (s.target < planned.len) sink_for[s.target] = s.work;
        }

        // Schedule every eligible sink first, collecting their job ids. A
        // sink is eligible when its target was selected, was named directly
        // by the build query (a sink of a transitive need does not publish),
        // and produced a result to hand it. The target's file also supplies
        // the secret ports the sink receives.
        var jobs = std.array_list.Managed(sys.Ctx.JobHandle).init(alloc);
        defer jobs.deinit();
        for (planned, 0..) |t, i| {
            if (!selected[i] or !self.direct[i]) continue;
            const work = sink_for[i] orelse continue;
            const raw = self.target_states[i].raw orelse continue;
            const secrets = if (self.publish) try self.secretPorts(alloc, t.defined_at.path) else &.{};
            defer alloc.free(secrets);
            const http_specs = if (self.publish) try self.httpSpecsFor(alloc, t.defined_at.path) else &.{};
            defer alloc.free(http_specs);
            const task = sys.Task{
                .op_name = try myccanon.SmallString.init(exec.want_exec.OP_SINK),
                .input = try self.system.makeAnyValue(exec.want_exec.SinkTask, io, .{
                    .sink = work,
                    .input = raw,
                    .secrets = secrets,
                    .http_specs = http_specs,
                    .metadata = self.metadata,
                }),
            };
            const child = self.jc.spawn(task, self.child_budget) catch |err| {
                logErr("build: sink {s}: spawn failed: {s}", .{ t.defined_at.path, @errorName(err) });
                all_ok.* = false;
                continue;
            };
            self.jc.start(child) catch |err| {
                logErr("build: sink {s}: start failed: {s}", .{ t.defined_at.path, @errorName(err) });
                all_ok.* = false;
                continue;
            };
            // Label the sink job with its target's planning file and target.
            self.publishJobMeta(.{
                .job = child,
                .wantfile = t.defined_at.path,
                .target = &planned[i],
            });
            try jobs.append(child);
        }
        if (jobs.items.len > 0) std.log.info("build: module: {d} sink(s) running", .{jobs.items.len});

        // Await every scheduled sink: none may outlive run, and no failure
        // may stop the others.
        for (jobs.items) |id| {
            const fut = self.jc.future(id) catch |err| {
                logErr("build: sink job {d}: no such job: {s}", .{ id, @errorName(err) });
                all_ok.* = false;
                continue;
            };
            const res = fut.await(io) catch |err| {
                logErr("build: sink job {d} failed: {s}", .{ id, @errorName(err) });
                all_ok.* = false;
                continue;
            };
            switch (res) {
                .ok => {},
                .err => |val| {
                    all_ok.* = false;
                    self.logFailure("sink", id, val);
                },
            }
        }
    }

    /// MissingSecret is one declared secret a directly queried file needs but
    /// the command line did not supply, for reporting.
    const MissingSecret = struct { file: []const u8, name: []const u8 };

    /// checkSecrets fails a publish build when a secret name granted to a
    /// directly queried target's planning file was not supplied on the command
    /// line. Every missing name is logged with the flag that supplies it;
    /// error.MissingSecrets is returned so the CLI can exit without a system
    /// error trace. A target built only to satisfy a need requires nothing:
    /// it receives no secrets.
    fn checkSecrets(self: *Build, planned: []const Target) !void {
        const alloc = self.jc.allocator;

        var missing = std.array_list.Managed(MissingSecret).init(alloc);
        defer missing.deinit();
        for (planned, 0..) |t, i| {
            if (!self.direct[i]) continue;
            const names = try models.secretNamesFor(self.secret_grants, alloc, t.defined_at.path);
            defer alloc.free(names);
            for (names) |name| {
                if (self.secretPort(name) != null) continue;
                try missing.append(.{ .file = t.defined_at.path, .name = name });
            }
        }
        if (missing.items.len == 0) return;
        for (missing.items) |m| {
            logErr("build: {s}: missing secret \"{s}\"; pass --secret {s}:<path> or --secrets {s}:<path>", .{ m.file, m.name, m.name, m.name });
        }
        return error.MissingSecrets;
    }

    /// secretPort resolves a supplied secret name to its port, or null when
    /// the name was not supplied.
    fn secretPort(self: *const Build, name: []const u8) ?myc.Port(void, void) {
        for (self.secrets) |s| {
            if (std.mem.eql(u8, s.name, name)) return s.port;
        }
        return null;
    }

    /// MissingHttp is one declared HTTP client a directly queried file needs
    /// but the command line did not supply, for reporting.
    const MissingHttp = struct { file: []const u8, name: []const u8 };

    /// checkHttp fails a publish build when an HTTP client name granted to a
    /// directly queried target's planning file was not supplied on the command
    /// line, mirroring checkSecrets.
    fn checkHttp(self: *Build, planned: []const Target) !void {
        const alloc = self.jc.allocator;

        var missing = std.array_list.Managed(MissingHttp).init(alloc);
        defer missing.deinit();
        for (planned, 0..) |t, i| {
            if (!self.direct[i]) continue;
            const names = try models.secretNamesFor(self.http_grants, alloc, t.defined_at.path);
            defer alloc.free(names);
            for (names) |name| {
                if (self.httpSpec(name) != null) continue;
                try missing.append(.{ .file = t.defined_at.path, .name = name });
            }
        }
        if (missing.items.len == 0) return;
        for (missing.items) |m| {
            logErr("build: {s}: missing http client \"{s}\"; pass --http {s}:<path>", .{ m.file, m.name, m.name });
        }
        return error.MissingHttp;
    }

    /// httpSpec resolves a supplied HTTP client name to its spec, or null
    /// when the name was not supplied.
    fn httpSpec(self: *const Build, name: []const u8) ?sys.http.ClientSpec {
        for (self.http) |h| {
            if (std.mem.eql(u8, h.name, name)) return h.spec;
        }
        return null;
    }

    /// httpSpecsFor returns the client specs granted to the planning file at
    /// `path`, in WANT declaration order. The result is owned by `alloc` (empty
    /// when the file has no grants). Every granted name is expected to have
    /// been supplied; a publish build checks that before targets run (see
    /// checkHttp).
    fn httpSpecsFor(self: *Build, alloc: std.mem.Allocator, path: []const u8) ![]const sys.http.ClientSpec {
        const names = try models.secretNamesFor(self.http_grants, alloc, path);
        defer alloc.free(names);
        if (names.len == 0) return &.{};
        const specs = try alloc.alloc(sys.http.ClientSpec, names.len);
        errdefer alloc.free(specs);
        for (names, 0..) |name, i| {
            specs[i] = self.httpSpec(name) orelse return error.MissingHttp;
        }
        return specs;
    }

    /// secretPorts returns the secret ports granted to the planning file at
    /// `path`, in WANT declaration order. The result is owned by `alloc`
    /// (empty when the file has no grants). Every granted name is expected to
    /// have been supplied; a publish build checks that before targets run (see
    /// checkSecrets), so a missing name here is an internal error.
    fn secretPorts(self: *Build, alloc: std.mem.Allocator, path: []const u8) ![]const myc.Port(void, void) {
        const names = try models.secretNamesFor(self.secret_grants, alloc, path);
        defer alloc.free(names);
        if (names.len == 0) return &.{};
        const ports = try alloc.alloc(myc.Port(void, void), names.len);
        errdefer alloc.free(ports);
        for (names, 0..) |name, i| {
            ports[i] = self.secretPort(name) orelse return error.MissingSecrets;
        }
        return ports;
    }

    /// scanModules prepares this module and delegates its submodules. The WANT
    /// at the root of srcfs is this module's config; every other WANT found
    /// roots a submodule: its subtree is picked into its own srcfs and a
    /// want.build child job is started for it. The scan skips a submodule's
    /// subtree, so WANTs nested deeper belong to that submodule's own build
    /// (submodules are not traversed here beyond a single level).
    ///
    /// This module's srcfs is left with a gap at each submodule root (see
    /// gapTree), and its planning-relevant part becomes cfgfs. Every module is
    /// recorded in `modules`, so the plan checks know where the gaps are.
    fn scanModules(self: *Build) !void {
        const io = self.jc.io;
        const alloc = self.jc.allocator;

        // Pass 1: find the direct submodules (the WANT at the root is this
        // module's config, so it is not one of them).
        var roots = std.array_list.Managed([]const u8).init(alloc);
        defer {
            for (roots.items) |root| alloc.free(root);
            roots.deinit();
        }
        var it = try wantfs.Iter.init(io, alloc, self.jc.store.ro(), self.srcfs, .{});
        defer it.deinit();
        while (try it.next(io)) |entry| {
            // The info entry is the file itself; extents share its path.
            if (entry.key.end_at != 0) continue;
            if (!isModuleConfig(entry.key.path)) continue;
            const dir = std.fs.path.dirname(entry.key.path) orelse "";
            if (dir.len == 0) continue;
            // The iterator reuses its path buffer across entries, so the root
            // is duped out.
            const root = try alloc.dupe(u8, dir);
            errdefer alloc.free(root);
            try roots.append(root);
            // The rest of the subtree belongs to the submodule: its own build
            // finds any WANTs below this one.
            const prefix = try std.fmt.allocPrint(alloc, "{s}/", .{dir});
            defer alloc.free(prefix);
            try it.skipPrefix(io, prefix);
        }

        // Pass 2: pick each submodule's srcfs. The whole subtree is picked; its
        // own submodules are that build's business. The sub-build job itself is
        // started later, by startSubbuilds: only then does the plan say whether
        // the build query reaches the submodule or a selected target reads it.
        for (roots.items) |root| {
            // The picked segment is kept in `modules` for the whole build, so
            // it lives in the build's state arena.
            const sub_srcfs = try self.srcfs.pick(io, self.state, self.jc.store.ro(), self.jc.store.wo(), root);
            // The map owns the key.
            const key = try self.state.dupe(u8, root);
            errdefer self.state.free(key);
            try self.modules.put(key, sub_srcfs);
            // The submodule list owns its root.
            try self.submodules.append(.{ .root = try self.state.dupe(u8, root) });
        }

        // This module's tree leaves a gap at each submodule root, and its
        // cfgfs is the planning-relevant part of it.
        const gapped = try self.gapTree(roots.items);
        self.cfgfs = try wantfs.filter(io, self.state, self.jc.store, gapped, &planningPred);
        // "" names this module, in the module-frame paths used by checkPlan.
        try self.modules.put("", gapped);
        std.log.info("build: module: {d} entries, {d} planning entries", .{ gapped.index.cumm_count, self.cfgfs.index.cumm_count });
    }

    /// startSubbuilds starts the want.build job for each submodule this build
    /// needs: a submodule the build query reaches, or one a selected target
    /// reads. The query a submodule runs with is the parent query restricted
    /// to the submodule's subtree (see planner.submoduleQuery), plus the input
    /// specs the selected targets read from it (see submoduleReads), likewise
    /// restricted: a parent target that reads one file narrows the submodule's
    /// build to what produces that file. A submodule the query does not reach
    /// and no selected target reads is not built at all, so a build that only
    /// names paths in one submodule never pays for the others.
    fn startSubbuilds(self: *Build, planned: []const Target, selected: []const bool) !void {
        const io = self.jc.io;
        const alloc = self.jc.allocator;
        // Only a whole-module publish publishes submodules (see BuildTask):
        // their sinks were not directly queried by a narrowed build.
        const sub_publish = self.publish and planner.queryIsAll(self.query);
        for (self.submodules.items, 0..) |*sm, index| {
            // The query the submodule's build runs with: what this build's
            // query asks for inside it, plus the files the selected targets
            // read from it. A read narrows the submodule's build to the files
            // that feed this build instead of building the submodule whole.
            var query = std.array_list.Managed(pathset.PathSet).init(alloc);
            defer {
                for (query.items) |*spec| spec.destroy(alloc);
                query.deinit();
            }
            const reached = try planner.submoduleQuery(alloc, self.query, sm.root);
            try moveQuery(&query, reached, alloc);

            // A selected target that reads the submodule must wait on its
            // build (see ensureSubmodule), so the build runs even when the
            // build query names nothing inside it. Its reads say what it needs
            // there; reads that name only the submodule's own root need no
            // target at all, and a single `empty` spec selects none — unlike
            // an empty query, which would build the whole submodule.
            if (submoduleNeeded(planned, selected, index)) {
                const reads = try self.submoduleReads(alloc, planned, selected, index);
                defer alloc.free(reads);
                const narrow = try planner.submoduleQuery(alloc, reads, sm.root);
                try moveQuery(&query, narrow, alloc);
                if (query.items.len == 0) try query.append(.empty);
            }
            if (query.items.len == 0) {
                std.log.info("build: module \"{s}\": query does not reach it and nothing reads it; not built", .{sm.root});
                continue;
            }
            const sub_srcfs = self.modules.get(sm.root) orelse return error.UnknownModule;
            const task = sys.Task{
                .op_name = try myccanon.SmallString.init(exec.want_exec.OP_BUILD),
                .input = try self.system.makeAnyValue(exec.want_exec.BuildTask, io, .{
                    .srcfs = sub_srcfs,
                    .env = exec.want_exec.buildEnvID(io),
                    .query = query.items,
                    .publish = @intFromBool(sub_publish),
                    .secrets = if (sub_publish) self.secrets else &.{},
                    // Sub-builds carry this build's metadata (see BuildTask).
                    .metadata = self.metadata,
                }),
            };
            const child = try self.jc.spawn(task, self.child_budget);
            try self.jc.start(child);
            sm.job = child;
            // The sub-build's job reads as the module's WANT file.
            const wantfile = try std.fmt.allocPrint(self.state, "{s}/{s}", .{ sm.root, MODULE_CONFIG_PATH });
            self.publishJobMeta(.{ .job = child, .wantfile = wantfile });
            std.log.info("build: module \"{s}\": spawned sub-build job {d}", .{ sm.root, child });
        }
    }

    /// moveQuery moves the specs `submoduleQuery` returned into `list`, which
    /// takes their ownership, and frees the slice. On error the specs not yet
    /// moved are destroyed.
    fn moveQuery(list: *std.array_list.Managed(pathset.PathSet), specs: []pathset.PathSet, alloc: std.mem.Allocator) !void {
        for (specs, 0..) |spec, i| {
            list.append(spec) catch |err| {
                for (specs[i..]) |*rest| rest.destroy(alloc);
                alloc.free(specs);
                return err;
            };
        }
        alloc.free(specs);
    }

    /// submoduleNeeded reports whether any selected target reads the submodule
    /// at `index` (its `need_submodules`, from the plan): the target's input
    /// tree includes that submodule's files, so its build must run whatever
    /// the build query says. The query it runs with is narrowed to the reads
    /// of the selected targets (see submoduleReads).
    fn submoduleNeeded(planned: []const Target, selected: []const bool, index: usize) bool {
        const want_index: u32 = @intCast(index);
        for (planned, 0..) |t, i| {
            if (!selected[i]) continue;
            for (t.need_submodules) |need| {
                if (need == want_index) return true;
            }
        }
        return false;
    }

    /// submoduleReads returns the input specs the selected targets read from
    /// the submodule at `index`: what the submodule's build must produce for
    /// this build. The specs are module-frame (input specs are module-relative,
    /// see Target) and borrowed from the plan: only the returned slice is owned
    /// by `alloc`.
    fn submoduleReads(self: *Build, alloc: std.mem.Allocator, planned: []const Target, selected: []const bool, index: usize) ![]pathset.PathSet {
        const submod = self.submodules.items[index].root;
        const want_index: u32 = @intCast(index);
        var out = std.array_list.Managed(pathset.PathSet).init(alloc);
        errdefer out.deinit();
        for (planned, 0..) |t, i| {
            if (!selected[i]) continue;
            var needed = false;
            for (t.need_submodules) |need| {
                if (need == want_index) needed = true;
            }
            if (!needed) continue;
            try planner.appendReadSpecsInSubmodule(alloc, t, submod, &out);
        }
        return out.toOwnedSlice();
    }

    /// gapTree returns this module's tree: srcfs with each submodule's
    /// subtree cut out, so a submodule reads as a gap — exactly as if its
    /// root directory had been removed. A submodule's entries — its root and
    /// everything beneath it — are a contiguous run in path order, so
    /// skipPrefix walks past the whole run at once. Extent blobs are
    /// content-addressed and shared by reference, so nothing is re-read or
    /// re-posted.
    fn gapTree(self: *Build, subroots: []const []const u8) !wantfs.Segment {
        if (subroots.len == 0) return self.srcfs;

        const io = self.jc.io;
        // The returned segment is stored in `modules` alongside the state arena
        // that owns the module map, so its paths belong to the arena too.
        const alloc = self.state;
        var w = try wantfs.Writer.init(alloc, self.jc.store.wo());
        defer w.deinit();
        var it = try wantfs.Iter.init(io, alloc, self.jc.store.ro(), self.srcfs, .{});
        defer it.deinit();
        while (try it.next(io)) |entry| {
            const r = nestedRoot(subroots, entry.key.path) orelse {
                try w.push(io, entry);
                continue;
            };
            // The entry is the submodule's root or lies under it: drop it and
            // skip the rest of that subtree.
            const prefix = try std.fmt.allocPrint(alloc, "{s}/", .{r});
            defer alloc.free(prefix);
            try it.skipPrefix(io, prefix);
        }
        const seg = try w.flush(io);
        return try seg.clone(alloc);
    }

    /// plan spawns this module's planning phase: one want.plan job over its
    /// cfgfs. The Planner inside the job evaluates every planning file
    /// (resolving "want:" imports from its own embedded stdlib sources) and
    /// returns the module's Plan, whose targets are stored in `targets` for
    /// run's target phase. The plan is then validated by checkPlan, before any
    /// target runs. The task carries only the filtered tree, which keys the
    /// plan job's cache. Submodules are not planned here: each one's own
    /// want.build job plans it (see scanModules).
    fn plan(self: *Build) !void {
        const io = self.jc.io;

        // The submodule roots travel with the plan task: the Planner rejects
        // targets that write into one, and they key the plan job's cache.
        const submods = try self.jc.allocator.alloc([]const u8, self.submodules.items.len);
        defer self.jc.allocator.free(submods);
        for (self.submodules.items, 0..) |sm, i| submods[i] = sm.root;

        // The compiled-in want stdlib as a filesystem travels with the plan
        // task too: the Planner uses it as the WANT preamble's LATEST and as
        // the bootstrap "want:" source, and its content keys the plan job's
        // cache (a new stdlib invalidates cached plans).
        const stdlib = try planner.wantStdLibRoot(self.state, io, self.jc.store.wo());

        const task = sys.Task{
            .op_name = try myccanon.SmallString.init(exec.want_exec.OP_PLAN),
            .input = try self.system.makeAnyValue(exec.want_exec.PlanTask, io, .{
                .cfgfs = self.cfgfs,
                .submods = try zigcelium.marshal([]const []const u8, io, self.jc.store.wo(), submods),
                .stdlib = stdlib,
                // Dep procs run against a BuildCtx during planning, so the
                // plan's task carries the build's metadata too.
                .metadata = self.metadata,
            }),
        };
        const planJob = try self.jc.spawn(task, self.jc.budget);
        try self.jc.start(planJob);
        var fut = try self.jc.future(planJob);
        const res = fut.await(io) catch |err| {
            logErr("build: module: plan job {d} failed: {s}", .{ planJob, @errorName(err) });
            return error.PlanFailed;
        };
        switch (res) {
            .ok => |ok| {
                if (ok.do_not_cache) self.do_not_cache = true;
                // The plan op returns this module's Plan; keep its config,
                // targets, and sinks for run's target and sink phases.
                const pl = try self.system.unwrapAnyValue(Plan, io, self.state, ok.value);
                self.modcfg = pl.modcfg;
                self.secret_grants = pl.secret_grants;
                self.http_grants = pl.http_grants;
                self.targets = pl.targets;
                self.sinks = pl.sinks;
                // Validate before any target runs: a plan that writes into a
                // submodule's gap or over a source file fails here, with
                // checkPlan logging each violation.
                try self.checkPlan("", pl);
            },
            .err => |val| {
                self.logFailure("plan", planJob, val);
                return error.PlanFailed;
            },
        }
        std.log.info("build: module: plan job {d} done: {d} target(s)", .{ planJob, if (self.targets) |ts| ts.len else 0 });
    }

    /// awaitSubbuilds loads every submodule's want.build job (spawned by
    /// startSubbuilds) and fails this build if any of them failed. Loading also
    /// records each submodule's output tree for the parent's targets and for
    /// this build's own outfs. A submodule the query did not reach and no
    /// target reads has no job: it contributes nothing. It is run's last step.
    fn awaitSubbuilds(self: *Build) !void {
        var failed = false;
        for (self.submodules.items, 0..) |sm, i| {
            if (sm.job == null) continue;
            try self.ensureSubmodule(@intCast(i));
            const loaded = self.submodules.items[i];
            if (loaded.do_not_cache) self.do_not_cache = true;
            if (!loaded.failed) continue;
            failed = true;
            if (loaded.err) |val| {
                self.logFailure("sub-build", loaded.job.?, val);
            } else {
                logErr("build: sub-build job {d} failed", .{loaded.job.?});
            }
        }
        if (failed) return error.SubbuildFailed;
    }

    /// ensureSubmodule loads the submodule at `index` if it is not loaded yet
    /// and blocks until it is. Loading awaits the submodule's want.build job,
    /// takes its output tree, and shifts it to this module's frame so
    /// dependents can read it. Only one waiter loads; the rest wait on the
    /// target condition. A failed build records `failed` (dependents get no
    /// files from it).
    fn ensureSubmodule(self: *Build, index: u32) !void {
        const io = self.jc.io;
        // The shifted output is stored in this submodule's slot for the rest
        // of the build, so it belongs to the build's state arena.
        const alloc = self.state;

        if (index >= self.submodules.items.len) return error.UnknownSubmodule;
        // A target only reaches a submodule startSubbuilds started for it, so a
        // missing job is an internal error, not a state to wait on.
        const job = self.submodules.items[index].job orelse return error.UnknownSubmoduleJob;

        self.target_lock.lockUncancelable(io);
        while (true) {
            const sm = &self.submodules.items[index];
            if (sm.done) {
                self.target_lock.unlock(io);
                return;
            }
            if (!sm.loading) {
                sm.loading = true;
                break;
            }
            self.target_cond.wait(io, &self.target_lock) catch |err| {
                self.target_lock.unlock(io);
                return err;
            };
        }
        self.target_lock.unlock(io);

        // A cancelled load must not strand waiters: record a failed result on
        // every path out.
        errdefer self.finishSubmodule(index, null, true, null, false);

        const root = self.submodules.items[index].root;
        var outfs: ?wantfs.Segment = null;
        var failed = false;
        var do_not_cache = false;
        var err_val: ?myc.AnyValue = null;
        const res: ?sys.Result = if (self.jc.future(job)) |fut| fut.await(io) catch |err| blk: {
            logErr("build: submodule \"{s}\": job failed: {s}", .{ root, @errorName(err) });
            break :blk null;
        } else |err| blk: {
            logErr("build: submodule \"{s}\": no such job: {s}", .{ root, @errorName(err) });
            break :blk null;
        };
        if (res) |r| switch (r) {
            .ok => |ok| {
                if (ok.do_not_cache) do_not_cache = true;
                if (self.system.unwrapAnyValue(Output, io, self.state, ok.value)) |out_const| {
                    var out = out_const;
                    out.modcfg.deinit(self.state);
                    outfs = shiftTree(io, alloc, self.jc.store, out.outfs, root) catch |err| blk: {
                        logErr("build: submodule \"{s}\": unloadable output: {s}", .{ root, @errorName(err) });
                        break :blk null;
                    };
                    failed = outfs == null;
                } else |err| {
                    logErr("build: submodule \"{s}\": unreadable output: {s}", .{ root, @errorName(err) });
                    failed = true;
                }
            },
            .err => |val| {
                failed = true;
                err_val = val;
            },
        } else failed = true;
        self.finishSubmodule(index, outfs, failed, err_val, do_not_cache);
    }

    /// finishSubmodule records a loaded submodule's result and wakes its
    /// waiters.
    fn finishSubmodule(self: *Build, index: u32, outfs: ?wantfs.Segment, failed: bool, err_val: ?myc.AnyValue, do_not_cache: bool) void {
        const io = self.jc.io;
        self.target_lock.lockUncancelable(io);
        defer self.target_lock.unlock(io);
        const sm = &self.submodules.items[index];
        sm.loading = false;
        sm.done = true;
        sm.outfs = outfs;
        sm.failed = failed;
        sm.do_not_cache = do_not_cache;
        sm.err = err_val;
        self.target_cond.broadcast(io);
    }

    /// logFailure logs a failed job's err payload: its marshalled Failure (a
    /// plain struct of three strings) when it unwraps.
    fn logFailure(self: *Build, comptime what: []const u8, id: sys.Ctx.JobHandle, val: myc.AnyValue) void {
        const io = self.jc.io;
        const alloc = self.jc.allocator;
        const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
        if (exec.task_marshaller.unwrapAnyValue(PlainFailure, io, alloc, self.jc.store.ro(), val)) |fail| {
            defer alloc.free(fail.code);
            defer alloc.free(fail.message);
            defer alloc.free(fail.trace);
            logErr(what ++ " job {d} failed: {s}: {s}", .{ id, fail.code, fail.message });
        } else |_| {
            logErr(what ++ " job {d} failed", .{id});
        }
    }

    /// checkPlan checks that the plan is valid for the module at `modpath` (a
    /// key of Build.modules): no target writes over a file the module's source
    /// tree already holds. (Writes into submodules are rejected by the Planner
    /// itself, which has the submodule roots on its task and reports them as
    /// plan diagnostics.)
    ///
    /// Violations are logged and fail the build with error.InvalidPlan. The
    /// check is conservative — an output spec that *could* reach an existing
    /// file counts — so an output that claims a broad extent (a suffix, or
    /// all) can fail the plan even though the finished build might not have
    /// written the path.
    fn checkPlan(self: Build, modpath: []const u8, pl: Plan) !void {
        const io = self.jc.io;
        const alloc = self.jc.allocator;

        // Every target output spec, with its frame-joined path resolved once
        // (suffix specs have no joined path). The source tree is scanned once,
        // testing each source path against the specs, instead of indexing
        // every source path and then scanning that index per spec.
        const OutSpec = struct {
            t: *const Target,
            frame: []const u8,
            spec: pathset.PathSet,
            joined: ?[]const u8 = null,
            /// matched is the first source path this spec would write over.
            matched: ?[]u8 = null,

            fn init(a: std.mem.Allocator, t: *const Target, spec: pathset.PathSet) !@This() {
                const frame = fileDir(t.defined_at.path);
                return .{
                    .t = t,
                    .frame = frame,
                    .spec = spec,
                    .joined = switch (spec) {
                        .unit, .prefix => try joinPath(a, frame, specStr(spec)),
                        else => null,
                    },
                };
            }

            fn deinit(s: @This(), a: std.mem.Allocator) void {
                if (s.joined) |j| a.free(@constCast(j));
                if (s.matched) |m| a.free(@constCast(m));
            }

            /// covers reports whether this spec could write the module-frame
            /// path `path`: `all` within its frame, `unit` at its joined path
            /// (and, for a unit target, the subtree beneath it), `prefix`
            /// under its joined path, `suffix` at any depth under the frame.
            fn covers(s: @This(), path: []const u8) bool {
                return switch (s.spec) {
                    .empty => false,
                    .all => within(s.frame, path),
                    .unit => std.mem.eql(u8, s.joined.?, path) or
                        (s.t.unit == 1 and within(s.joined.?, path)),
                    .prefix => within(s.joined.?, path),
                    .suffix => |suf| blk: {
                        if (!within(s.frame, path)) break :blk false;
                        const rel = if (path.len > s.frame.len) path[s.frame.len + 1 ..] else "";
                        break :blk std.mem.endsWith(u8, rel, suf);
                    },
                };
            }
        };

        var specs: std.ArrayList(OutSpec) = .empty;
        defer {
            for (specs.items) |s| s.deinit(alloc);
            specs.deinit(alloc);
        }
        for (pl.targets) |*t| {
            for (t.output) |spec| try specs.append(alloc, try OutSpec.init(alloc, t, spec));
        }
        if (specs.items.len == 0) return;

        const srcfs = self.modules.get(modpath) orelse return error.UnknownModule;
        var unmatched: usize = specs.items.len;
        var it = try wantfs.Iter.init(io, alloc, self.jc.store.ro(), srcfs, .{});
        defer it.deinit();
        while (try it.next(io)) |entry| {
            // The info entry is the file itself; extents share its path.
            if (entry.key.end_at != 0) continue;
            const path = std.mem.trimEnd(u8, entry.key.path, "/");
            for (specs.items) |*s| {
                if (s.matched != null or !s.covers(path)) continue;
                s.matched = try alloc.dupe(u8, path);
                unmatched -= 1;
            }
            if (unmatched == 0) break;
        }

        var invalid = false;
        for (specs.items) |s| {
            const path = s.matched orelse continue;
            const desc = try describeSpec(alloc, s.frame, s.spec);
            defer alloc.free(desc);
            logErr("plan: {s}: output {s} writes over existing file \"{s}\"", .{ s.t.defined_at.path, desc, path });
            invalid = true;
        }
        if (invalid) return error.InvalidPlan;
    }

    /// Submodule is one direct submodule's build: its root relative to this
    /// module, its want.build child job (once started, see startSubbuilds),
    /// and the derived state its dependents read. `loading`/`done` are guarded
    /// by target_lock and make loading lazy and single-flight: the first
    /// waiter at a submodule's result awaits the job and records `outfs`; the
    /// rest wait on target_cond.
    const Submodule = struct {
        /// root is the submodule's root, relative to this module's root.
        root: []const u8,
        /// job is the want.build child job spawned for it, or null when the
        /// build query does not reach the submodule and no selected target
        /// reads it: then it is never built, and contributes no output.
        job: ?sys.Ctx.JobHandle = null,
        /// loading is set while a waiter loads the job's result.
        loading: bool = false,
        /// done is set once the load has recorded its outcome.
        done: bool = false,
        /// outfs is the submodule's output tree, positioned at `root` in this
        /// module's frame. Null when its build failed.
        outfs: ?wantfs.Segment = null,
        /// failed is true when the submodule's build failed; its dependents
        /// read no derived files from it.
        failed: bool = false,
        /// do_not_cache is true when the sub-build's result was marked
        /// do_not_cache: this build's result is then do_not_cache too.
        do_not_cache: bool = false,
        /// err is the raw failure payload, for logging.
        err: ?myc.AnyValue = null,
    };

    /// TargetState is one target's progress in run's target phase: `done` is
    /// set once the target's mvm.apply job has finished (or its spawn failed),
    /// so the targets that need it can start; `raw` is the finished do result
    /// exactly as the proc returned it (the sink's input); `produced` is the
    /// finished result placed in module-frame paths (see placeResult) — this
    /// target's contribution to the derived filesystem its dependents read.
    /// `raw` and `produced` are null until the target finishes and when it
    /// produced nothing readable.
    const TargetState = struct {
        done: bool = false,
        raw: ?wantfs.Segment = null,
        produced: ?wantfs.Segment = null,
    };

    /// awaitTargetDone blocks until the target at `index` (a plan index) has
    /// finished. It returns error.UnknownTarget when the index is not a
    /// planned target.
    fn awaitTargetDone(self: *Build, index: u32) !void {
        const io = self.jc.io;
        if (index >= self.target_states.len) return error.UnknownTarget;
        self.target_lock.lockUncancelable(io);
        defer self.target_lock.unlock(io);
        while (!self.target_states[index].done) {
            self.target_cond.wait(io, &self.target_lock) catch |err| return err;
        }
    }

    /// finishTarget marks the target at `index` done, records the raw result
    /// it produced (the sink's input) and the placed result it contributes to
    /// the derived filesystem (both null when it failed or produced nothing),
    /// and wakes the targets waiting on it.
    fn finishTarget(self: *Build, index: u32, raw: ?wantfs.Segment, produced: ?wantfs.Segment) void {
        const io = self.jc.io;
        self.target_lock.lockUncancelable(io);
        defer self.target_lock.unlock(io);
        self.target_states[index].raw = raw;
        self.target_states[index].produced = produced;
        self.target_states[index].done = true;
        self.target_cond.broadcast(io);
    }

    /// makeTarget is the per-target build step run calls once the plan is
    /// validated: it blocks until every target this one needs (`target.needs`,
    /// indexes into the plan) has finished — the inputs it reads may be those
    /// targets' outputs, so they must be in the derived filesystem — then
    /// spawns the target's do proc as an mvm.apply child job of this build,
    /// waits for that job to finish, and returns the job's id.
    ///
    /// The target runs against a build context assembled here: its input tree
    /// — this module's sources it reads, overlaid with the placed results of
    /// the targets it needs and with the sources and built files of every
    /// submodule its inputs reach (waiting for those submodules first, see
    /// inputTree) — and this build's jobs port, so the proc's build ops spawn
    /// as children of the target's own run job.
    /// The job's ok value is the FS the do proc produced; the target's placed
    /// result is also recorded in its TargetState for its dependents, and the
    /// caller can read the raw result from the returned id (see shapeResult).
    fn makeTarget(self: *Build, index: u32, target: Target) anyerror!sys.Ctx.JobHandle {
        const io = self.jc.io;
        // The input tree and the placed result live in this target's state for
        // its dependents, so they belong to the build's state arena.
        const alloc = self.state;

        // A failure anywhere below (a bad need, a failed spawn) marks this
        // target finished too, so the targets that need it never wait on a
        // target that will not run.
        errdefer self.finishTarget(index, null, null);

        // Block until every target this one needs has finished.
        for (target.needs) |need| try self.awaitTargetDone(need);

        // This module's tree is the one with a gap at each submodule root.
        const srcfs = self.modules.get("") orelse return error.UnknownModule;

        // The derived filesystem's state for this target: the finished
        // results of the targets it needs, in needs order ("", module-frame),
        // and the sources and built files of every submodule it reads
        // (need_submodules, derived by the planner; each is loaded by waiting
        // on its build). A failed target or submodule contributes nothing.
        var derived = std.array_list.Managed(InputPart).init(alloc);
        defer derived.deinit();
        for (target.needs) |need| {
            if (self.target_states[need].produced) |produced| {
                try derived.append(.{ .seg = produced });
            }
        }
        for (target.need_submodules) |i| {
            try self.ensureSubmodule(i);
            const sm = self.submodules.items[i];
            // The submodule's original files are the tree picked at scan
            // time; its built files are the loaded output, already in this
            // module's frame.
            if (self.modules.get(sm.root)) |subsrcfs| {
                try derived.append(.{ .seg = subsrcfs, .prefix = sm.root });
            }
            if (sm.outfs) |outfs| try derived.append(.{ .seg = outfs });
        }
        const input = try inputTree(io, alloc, self.jc.store, srcfs, target, derived.items);

        // The jobs port is the sys port (token 0): the VM resolves it to the
        // running job's Ctx, so the do proc's build ops become children of
        // the target's own mvm.apply job. Only a directly queried target of a
        // publish build receives secret ports; a target built as a need stays
        // hermetic.
        const sys_port = try self.system.add_port(.sys);
        const secrets = if (self.publish and self.direct[index])
            try self.secretPorts(alloc, target.defined_at.path)
        else
            &.{};
        defer alloc.free(secrets);
        const ctx = models.BuildCtx{
            .jobs = .{ .token = sys_port.token },
            .input = input,
            .secrets = secrets,
            .metadata = self.metadata,
        };

        const task = sys.Task{
            .op_name = try myccanon.SmallString.init(exec.mvm.OP_APPLY),
            .input = try self.system.makeAnyValue(exec.mvm.ApplyTask, io, .{
                // The do proc compiles against the permissive Work shape
                // (Proc build.Ctx AnyValue), so flatten_anyvalue unwraps the
                // result: the ok value is the produced FS itself.
                .main = try self.system.makeAnyValue(models.Work, io, target.work),
                .input = try self.system.makeAnyValue(models.BuildCtx, io, ctx),
                .flatten_anyvalue = 1,
                // A target is a build composite: cache its result even when a
                // child (a container with a cache mount) is non-hermetic, so
                // an unrelated source change does not re-run it. See
                // exec_root.ALLOW_NON_HERMETIC.
                .allow_non_hermetic = 1,
            }),
        };
        const child = try self.jc.spawn(task, self.child_budget);
        try self.jc.start(child);
        // The renderer can label this mvm.apply job with the planning file
        // that defined it, plus the target's parsed input/output specs.
        const planned = self.targets orelse &.{};
        if (index < planned.len) {
            self.publishJobMeta(.{
                .job = child,
                .wantfile = target.defined_at.path,
                .target = &planned[index],
            });
        }
        std.log.info("build: target {s}: spawned mvm.apply job {d}", .{ target.defined_at.path, child });

        // Wait for the target itself: its dependents start only once it has
        // finished. A job fault stays recorded in the job for run's target
        // phase to report.
        const fut = try self.jc.future(child);
        const res = fut.await(io) catch null;
        var raw_out: ?wantfs.Segment = null;
        var produced: ?wantfs.Segment = null;
        if (res) |r| switch (r) {
            .ok => |ok| {
                // A successful target contributes its result, placed in
                // module-frame paths, to the derived filesystem; the raw
                // result is kept for the sink phase.
                if (self.system.unwrapAnyValue(wantfs.Segment, io, self.state, ok.value)) |raw| {
                    raw_out = raw;
                    produced = placeResult(io, alloc, self.jc.store, target, raw) catch |err| blk: {
                        logErr("build: target {s}: unplaceable result: {s}", .{ target.defined_at.path, @errorName(err) });
                        break :blk null;
                    };
                } else |err| {
                    logErr("build: target {s}: unreadable result: {s}", .{ target.defined_at.path, @errorName(err) });
                }
            },
            .err => {},
        };
        self.finishTarget(index, raw_out, produced);
        return child;
    }
};

/// Result is one planned target's outcome: the FS its do proc produced (ok),
/// the Failure value from its mvm.apply job (err), or skipped when the build
/// query did not select the target. Output.results holds one entry per plan
/// target, in plan order.
pub const Result = union(enum) {
    ok: wantfs.Segment,
    err: myc.AnyValue, // can change this to whatever comes back from a failed Job.
    skipped: void,
};

/// TargetJob pairs a finished target's child job id with its plan slot, so the
/// collected result is written to the target's index in Output.results.
const TargetJob = struct { id: sys.Ctx.JobHandle, slot: usize };

/// Output is the build output.
/// It does not necessarily mean the build was successful.
pub const Output = struct {
    /// srcfs is the module's original files: the source tree the build was
    /// started with, including the submodules' subtrees.
    srcfs: wantfs.Segment,
    /// outfs holds the files the build produced, in module-frame paths: every
    /// successful target's result placed at its outputs, plus every
    /// submodule's outfs placed at its root (each submodule's output already
    /// contains its own submodules'). It does not repeat the sources; srcfs
    /// and outfs are disjoint, so their merge is the full built module.
    outfs: wantfs.Segment,
    /// modcfg is the parsed module config.
    modcfg: ModuleConfig,
    /// targets is the module's planned targets, in path order.
    targets: []const Target,
    /// results is parallel to `targets`: one entry per planned target, in plan
    /// order. A target the build query did not select stays skipped; a target
    /// whose job faulted (rather than returning an err result) does too.
    results: []Result,
    /// all_ok is true when every target succeeded; want_exec passes the
    /// Output as the job's err when it is false.
    all_ok: bool,
    /// do_not_cache is true when the plan, a target, or a sub-build consumed
    /// state outside the store (a cache mount): the build's own result is then
    /// do_not_cache and must not be cached.
    do_not_cache: bool,
};
