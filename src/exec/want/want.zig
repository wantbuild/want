const std = @import("std");
const sys = @import("../../sys/root.zig");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");

pub const OP_PICK = "want.pick";
pub const OP_PLAN = "want.plan";

/// PickTask selects a path within a wantfs filesystem and re-roots it: the
/// entries at or below `path` are shifted to the root of a new filesystem.
/// Picking a file yields a flat single-file Root (the shape linux.cspawn's
/// executable and wantfs.readFile expect); picking a directory yields that
/// directory's subtree at the new root.
pub const PickTask = struct {
    root: wantfs.Root,
    path: []const u8,
};

/// PlanTask plans a build from a module's planning tree. `cfgfs` is the
/// module's filtered filesystem, which only contains the .want/.wants files
/// relevant for planning (Module.cfgfs).
pub const PlanTask = struct {
    cfgfs: wantfs.Root,
};

/// Work is something to compute: the wire form of want.Work. `fs` is a Proc
/// from the build context namespace (myccanon.NS) to a wantfs layer rooted at
/// the repo base.
pub const Work = union(enum) {
    fs: myc.Proc(myccanon.NS, wantfs.MRoot),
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
        OP_PLAN,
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
                .{ "plan", OP_PLAN, PlanTask },
            },
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .pick => |t| try execPick(jc, alloc, t),
            .plan => |t| try execPlan(jc, alloc, t),
        };
    }

    /// execPick shifts the selected path to the root of a new filesystem. It
    /// iterates the source Root once, keeping every entry whose path is the
    /// target or lies strictly beneath it, and rewrites its path by stripping
    /// the target prefix. Extent blobs are already content-addressed in the
    /// store, so their references are reused unchanged (no data is re-read or
    /// re-posted); only the entry paths are re-encoded.
    pub fn execPick(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: PickTask) !sys.Result {
        const root = try task.root.pick(jc.io, alloc, jc.store.ro(), jc.store.wo(), task.path);
        return .{ .ok = try exec_root.task_marshaller.makeAnyValue(wantfs.Root, jc.io, jc.store.wo(), root) };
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
                .src = .{ .fs = std.mem.zeroes(myc.Proc(myccanon.NS, wantfs.MRoot)) },
            });
        }

        const plan = Plan{ .targets = try targets.toOwnedSlice() };
        std.log.info("want.plan ok: {d} target(s) for {d} planning entries", .{ plan.targets.len, task.cfgfs.idx.item_count });
        return .{ .ok = try exec_root.task_marshaller.makeAnyValue(Plan, io, jc.store.wo(), plan) };
    }
};

test {
    std.testing.refAllDecls(@This());
    _ = @import("want_test.zig");
}
