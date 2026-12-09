const std = @import("std");
pub const wantfs = @import("wantfs");
const sys = @import("sys");

const models = @import("models.zig");

const pathset = @import("pathset.zig");
pub const PathSet = pathset.PathSet;

const buildm = @import("build.zig");
pub const Build = buildm.Build;
pub const JobMetadata = buildm.JobMetadata;
pub const Output = buildm.Output;
pub const validatePlan = buildm.validatePlan;
pub const shapeResult = buildm.shapeResult;
pub const inputTree = buildm.inputTree;
pub const placeResult = buildm.placeResult;

pub const BuildCtx = models.BuildCtx;
pub const GitInfo = models.GitInfo;
pub const gitMetadata = models.gitMetadata;
pub const ModuleConfig = models.ModuleConfig;
pub const Secret = models.Secret;
pub const Http = models.Http;
pub const secretNamesFor = models.secretNamesFor;
/// httpNamesFor resolves a planning file's `.http` grants; `Http` shares
/// `Secret`'s shape, so it is the same helper.
pub const httpNamesFor = models.secretNamesFor;
pub const Target = models.Target;
pub const Work = models.Work;
pub const Sink = models.Sink;
pub const SinkCtx = models.SinkCtx;
pub const SinkWork = models.SinkWork;

pub const Planner = @import("planner.zig");
pub const STDLIB = Planner.StdLib;
pub const STDLIB_SOURCE = Planner.stdLibSource;
pub const STDLIB_WANTFS = Planner.wantStdLibRoot;

/// launch resolves a module's `.budget` and starts its root want.build job
/// under the selected ceiling (see launch.zig).
pub const launch = @import("launch.zig").launch;

/// buildTask is the want.build task builder: it runs a build for a worktree
/// snapshot.
pub const buildTask = @import("build_task.zig").task;

/// Child is one immediate child of a listed directory: its name and whether it
/// is a directory.
const Child = struct { name: []const u8, is_dir: bool };

/// childOf returns the immediate child of `prefix` that `p` lives under, or
/// null when `p` is not strictly below `prefix`. An empty prefix is the root.
/// `is_dir` is true when `p` continues past the child (it has a directory
/// component), which distinguishes directory children from files.
fn childOf(prefix: []const u8, p: []const u8) ?Child {
    if (prefix.len == 0) {
        const slash = std.mem.indexOfScalar(u8, p, '/') orelse
            return .{ .name = p, .is_dir = false };
        if (slash == 0) return null;
        return .{ .name = p[0..slash], .is_dir = true };
    }
    if (p.len <= prefix.len or !std.mem.startsWith(u8, p, prefix)) return null;
    if (p[prefix.len] != '/') return null;
    const rest = p[prefix.len + 1 ..];
    if (rest.len == 0) return null;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse
        return .{ .name = rest, .is_dir = false };
    if (slash == 0) return null;
    return .{ .name = rest[0..slash], .is_dir = true };
}

/// listOutput writes the immediate children of `path` (module-root-relative)
/// in the build output tree to stdout, one name per line, directories suffixed
/// with "/". An empty path lists the root. The output is read from the store:
/// nothing is materialized on disk.
pub fn listOutput(jsys: *sys.System, out: wantfs.Segment, path: []const u8) !void {
    const io = jsys.io;
    const alloc = jsys.alloc;
    const ro = jsys.store.rw().ro();

    const prefix = std.mem.trim(u8, path, "/");

    var children = std.ArrayList(Child).empty;
    defer {
        for (children.items) |c| alloc.free(c.name);
        children.deinit(alloc);
    }

    var it = try wantfs.Iter.init(io, alloc, ro, out, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        // Only info entries name a path; extents share their file's path.
        if (entry.key.end_at != 0) continue;
        const child = childOf(prefix, entry.key.path) orelse continue;
        const is_dir = child.is_dir or switch (entry.value) {
            .info => |info| (info.mode & 0o170000) == 0o040000,
            .extent => false,
        };
        // The iterator reuses its path buffer, so dupe before the next read.
        const name = try alloc.dupe(u8, child.name);
        var merged = false;
        for (children.items) |*c| {
            if (std.mem.eql(u8, c.name, name)) {
                c.is_dir = c.is_dir or is_dir;
                merged = true;
                break;
            }
        }
        if (merged) alloc.free(name) else try children.append(alloc, .{ .name = name, .is_dir = is_dir });
    }

    std.mem.sort(Child, children.items, {}, struct {
        fn lt(_: void, a: Child, b: Child) bool {
            return wantfs.comparePaths(a.name, b.name) == .lt;
        }
    }.lt);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const w = &stdout_file_writer.interface;
    for (children.items) |c| {
        try w.writeAll(c.name);
        if (c.is_dir) try w.writeByte('/');
        try w.writeByte('\n');
    }
    try w.flush();
}

/// catOutput writes the bytes of the file at `path` (module-root-relative) in
/// the build output tree to stdout. The bytes are read from the store; nothing
/// is materialized on disk.
pub fn catOutput(jsys: *sys.System, out: wantfs.Segment, path: []const u8) !void {
    const io = jsys.io;
    const alloc = jsys.alloc;
    const ro = jsys.store.rw().ro();

    const trimmed = std.mem.trim(u8, path, "/");
    if (trimmed.len == 0) return error.IsDirectory;

    const data = try wantfs.readFileAlloc(io, alloc, ro, out, trimmed);
    defer alloc.free(data);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const w = &stdout_file_writer.interface;
    try w.writeAll(data);
    try w.flush();
}
