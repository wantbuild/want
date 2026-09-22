const std = @import("std");
const sys = @import("../../sys/root.zig");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");

pub const OP_PICK = "want.pick";
pub const OP_PLACE = "want.place";
pub const OP_PLAN = "want.plan";
pub const OP_LS = "want.ls";
pub const OP_EMPTY_DIR = "want.emptyDir";

/// PickTask selects a path within a wantfs filesystem and re-roots it: the
/// entries at or below `path` are shifted to the root of a new filesystem.
/// Picking a file yields a flat single-file Segment (the shape linux.cspawn's
/// executable and wantfs.readFile expect); picking a directory yields that
/// directory's subtree at the new root.
pub const PickTask = struct {
    root: wantfs.Segment,
    path: []const u8,
};

/// PlaceEnt is one entry of a PlaceTask: a name and the single-file Segment
/// mounted at it. It is wantfs.Placement, so the field names match the want
/// stdlib's build.PlaceEnt and the spore-constructed task unwraps against it.
pub const PlaceEnt = wantfs.Placement;

/// PlaceTask is the input to the want.place operator: single-file Segments
/// mounted at names. Segment.place does the mounting and merging.
pub const PlaceTask = struct {
    ents: []const PlaceEnt,
};

/// PlanTask plans a build from a module's planning tree. `cfgfs` is the
/// module's filtered filesystem, which only contains the .want/.wants files
/// relevant for planning (Module.cfgfs).
pub const PlanTask = struct {
    cfgfs: wantfs.Segment,
};

/// LsTask lists the immediate children of `path` within `root`. An empty path
/// names the root of the tree.
pub const LsTask = struct {
    root: wantfs.Segment,
    path: []const u8,
};

/// EmptyDirTask takes no input (a Unit-shaped task) and yields an empty
/// wantfs.Segment.
pub const EmptyDirTask = struct {};

/// Work is something to compute: the wire form of want.Work. `fs` is a Proc
/// from the build context namespace (myccanon.NS) to a wantfs layer rooted at
/// the repo base.
pub const Work = union(enum) {
    fs: myc.Proc(myccanon.NS, wantfs.MSegment),
};

/// Target is one build target: the wire form of want.Target. dst is the
/// target's path as a unit spec; pathset.PathSet itself cannot marshal its
/// composite forms, so the want module reconstructs the rich form
/// (buildm.planFromWire).
pub const Target = struct {
    dst: []const u8,
    src: Work,
};

/// Plan is the set of targets to build: the wire form of want.Plan, returned
/// by the want.plan op.
pub const Plan = struct {
    targets: []const Target,

    /// deinit frees memory allocated during unmarshal: every target's dst
    /// string and the targets slice itself.
    pub fn deinit(self: *Plan, alloc: std.mem.Allocator) void {
        for (self.targets) |*t| alloc.free(@constCast(t.dst));
        alloc.free(self.targets);
    }
};

pub const Executor = struct {
    runtime_dir: std.Io.Dir,

    pub fn init(runtime_dir: std.Io.Dir) Executor {
        return .{ .runtime_dir = runtime_dir };
    }

    pub const op_names = [_][]const u8{
        OP_PICK,
        OP_PLACE,
        OP_PLAN,
        OP_LS,
        OP_EMPTY_DIR,
    };

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myc.String)) !void {
        for (op_names) |name| {
            try out.append(try zigcelium.marshal([]const u8, io, s, name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !sys.Result {
        _ = self;
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{
                .{ "pick", OP_PICK, PickTask },
                .{ "place", OP_PLACE, PlaceTask },
                .{ "plan", OP_PLAN, PlanTask },
                .{ "ls", OP_LS, LsTask },
                .{ "empty_dir", OP_EMPTY_DIR, EmptyDirTask },
            },
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .pick => |t| try execPick(jc, alloc, t),
            .place => |t| try execPlace(jc, alloc, t),
            .plan => |t| try execPlan(jc, alloc, t),
            .ls => |t| try execLs(jc, alloc, t),
            .empty_dir => |t| try execEmptyDir(jc, alloc, t),
        };
    }

    /// execPick shifts the selected path to the root of a new filesystem. It
    /// iterates the source Segment once, keeping every entry whose path is the
    /// target or lies strictly beneath it, and rewrites its path by stripping
    /// the target prefix. Extent blobs are already content-addressed in the
    /// store, so their references are reused unchanged (no data is re-read or
    /// re-posted); only the entry paths are re-encoded.
    pub fn execPick(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: PickTask) !sys.Result {
        const seg = try task.root.pick(jc.io, alloc, jc.store.ro(), jc.store.wo(), task.path);
        return .{ .ok = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, jc.io, jc.store.wo(), seg) };
    }

    /// execPlace mounts each entry's single-file Segment at its name.
    /// wantfs.Segment.place owns the fast-path/merge decision and the wire
    /// work; the op just marshals the result.
    pub fn execPlace(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: PlaceTask) !sys.Result {
        const seg = try wantfs.Segment.place(jc.io, alloc, jc.store.ro(), jc.store.wo(), task.ents);
        return .{ .ok = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, jc.io, jc.store.wo(), seg) };
    }

    /// execPlan derives the build Plan from the planning tree: one dummy
    /// target per .want/.wants planning file, with dst carrying the file path
    /// as a unit spec and src an inert Proc placeholder (the real Work
    /// derivation is DESIGN steps 3-4). The result is the wire Plan, which
    /// the want module converts into its rich Plan (buildm.planFromWire).
    pub fn execPlan(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: PlanTask) !sys.Result {
        const io = jc.io;

        var targets = std.array_list.Managed(Target).init(alloc);
        defer targets.deinit();

        var it = try wantfs.Iter.init(io, alloc, jc.store.ro(), task.cfgfs, .{});
        defer it.deinit();
        while (try it.next(io)) |entry| {
            // The info entry is the file itself; extents share its path. The
            // planning tree is pre-filtered to .want/.wants files, so every
            // info entry is a planning file.
            if (entry.key.end_at != 0) continue;
            try targets.append(.{
                .dst = try alloc.dupe(u8, entry.key.path),
                .src = .{ .fs = std.mem.zeroes(myc.Proc(myccanon.NS, wantfs.MSegment)) },
            });
        }

        const plan = Plan{ .targets = try targets.toOwnedSlice() };
        std.log.info("want.plan ok: {d} target(s) for {d} planning entries", .{ plan.targets.len, task.cfgfs.idx.item_count });
        return .{ .ok = try exec_root.task_marshaller.makeAnyValue(Plan, io, jc.store.wo(), plan) };
    }

    /// execLs returns the immediate children of `task.path` within
    /// `task.root`, deduplicated and in ascending byte order. `path` itself may
    /// be recorded as an explicit entry (a directory or a file) or be implied
    /// by entries strictly beneath it. A path naming a regular file, or one
    /// with no entry at all, is an application error.
    pub fn execLs(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: LsTask) !sys.Result {
        const io = jc.io;
        const path = std.mem.trim(u8, task.path, "/");

        // Child names are duplicated out of the iterator's reused path buffer
        // into `alloc` before advancing.
        var names = std.array_list.Managed([]const u8).init(alloc);
        defer names.deinit();

        var it = try wantfs.Iter.init(io, alloc, jc.store.ro(), task.root, .{});
        defer it.deinit();

        var exists = false;
        var is_file = false;

        while (try it.next(io)) |entry| {
            const p = entry.key.path;
            if (path.len == 0) {
                if (p.len == 0) {
                    exists = true;
                    if (entryIsFile(entry)) is_file = true;
                    continue;
                }
                exists = true;
                try appendChild(alloc, &names, firstComponent(p));
                continue;
            }

            if (std.mem.eql(u8, p, path)) {
                exists = true;
                if (entryIsFile(entry)) is_file = true;
                continue;
            }
            if (p.len > path.len and std.mem.startsWith(u8, p, path) and p[path.len] == '/') {
                exists = true;
                if (p.len > path.len + 1) {
                    try appendChild(alloc, &names, firstComponent(p[path.len + 1 ..]));
                }
                continue;
            }
        }

        if (is_file) return error.NotADirectory;
        if (!exists) return error.PathNotFound;

        // Entries arrive in ascending path order but descendants of a child
        // name can sort after a sibling that extends the name (e.g. "a/x"
        // after "a.txt"), so sort before deduplicating.
        std.mem.sort([]const u8, names.items, {}, lessString);
        var n: usize = 0;
        for (names.items) |name| {
            if (n > 0 and std.mem.eql(u8, names.items[n - 1], name)) continue;
            names.items[n] = name;
            n += 1;
        }
        names.shrinkRetainingCapacity(n);

        return .{ .ok = try exec_root.task_marshaller.makeAnyValue([][]const u8, io, jc.store.wo(), names.items) };
    }

    /// execEmptyDir takes a Unit-shaped task and returns a wantfs.Segment with no
    /// entries.
    pub fn execEmptyDir(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: EmptyDirTask) !sys.Result {
        _ = task;
        const io = jc.io;
        var w = wantfs.Writer.init(alloc, jc.store.wo());
        defer w.deinit();
        const seg = try w.flush(io);
        return .{ .ok = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, io, jc.store.wo(), seg) };
    }
};

/// entryIsFile reports whether an entry at a queried path is a non-directory.
/// A regular file is recorded as an info entry with file type bits (or none,
/// tar-style) followed by extents; a directory is an info entry with
/// directory type bits or a tar-style trailing slash.
fn entryIsFile(entry: wantfs.Entry) bool {
    return switch (entry.value) {
        .extent => true,
        .info => |info| blk: {
            const type_bits = info.mode & 0o170000;
            if (type_bits == 0o040000) break :blk false;
            if (type_bits == 0 and std.mem.endsWith(u8, entry.key.path, "/")) break :blk false;
            break :blk true;
        },
    };
}

/// firstComponent returns the first path component of `p`, excluding the '/'
/// separator and any suffix.
fn firstComponent(p: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, p, '/')) |i| return p[0..i];
    return p;
}

/// appendChild duplicates `name` into `alloc` and appends it to `names`.
fn appendChild(alloc: std.mem.Allocator, names: *std.array_list.Managed([]const u8), name: []const u8) !void {
    if (name.len == 0) return;
    try names.append(try alloc.dupe(u8, name));
}

fn lessString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("want_test.zig");
}
