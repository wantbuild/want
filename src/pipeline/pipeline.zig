const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys");
const exec = @import("exec");
const stores = @import("stores");
const wantfs = @import("wantfs");
const want = @import("want");

const System = sys.System;
const FQJobID = sys.FQJobID;
const WorkTree = @import("worktree.zig").WorkTree;

/// TaskBuilder builds the `sys.Task` a Pipeline spawns for one snapshot
/// generation. It is supplied at runtime by the caller, so the pipeline module
/// never has to know which program runs (or embed it). `ctx` is borrowed and
/// opaque to the pipeline.
pub const TaskBuilder = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, seg: wantfs.Segment) anyerror!sys.Task,
};

// Pipeline continuously builds a worktree, by spawning new jobs on System.
// The caller is responsible for calling deinit.
pub const Pipeline = struct {
    system: *System,
    wt: *WorkTree,
    /// task builds the job to run for each new snapshot generation.
    task: TaskBuilder,
    /// query is the build query: the any-of list of PathSet specs the
    /// pipeline builds for. Empty means nothing is selected.
    query: []const want.PathSet = &.{},
    query_lock: std.Io.Mutex = .init,
    state_lock: std.Io.Mutex = .init,
    last_spawned: ?FQJobID = null,
    last_done: ?FQJobID = null,
    last_successful: ?FQJobID = null,
    worker: ?std.Io.Future(void),
    stop: std.atomic.Value(bool),

    /// init allocates a Pipeline on `system.alloc`, starts its worker, and
    /// returns it. Release it with `deinit`, which frees the allocation.
    pub fn init(system: *System, wt: *WorkTree, task: TaskBuilder) !*Pipeline {
        const alloc = system.alloc;
        const self = try alloc.create(Pipeline);
        errdefer alloc.destroy(self);
        self.* = .{
            .system = system,
            .wt = wt,
            .task = task,
            .query = &.{},
            .query_lock = .init,
            .state_lock = .init,
            .last_spawned = null,
            .last_done = null,
            .last_successful = null,
            .worker = null,
            .stop = .init(false),
        };
        self.worker = std.Io.async(self.system.io, runAsync, .{self});
        return self;
    }

    pub fn deinit(self: *Pipeline) void {
        self.stop.store(true, .release);
        self.wt.cancelPendingViews();
        if (self.worker) |*worker| {
            worker.cancel(self.system.io);
            worker.await(self.system.io);
            self.worker = null;
        }
        const alloc = self.system.alloc;
        const io = self.system.io;
        self.query_lock.lockUncancelable(io);
        freeQuery(self.query, alloc);
        self.query = &.{};
        self.query_lock.unlock(io);
        alloc.destroy(self);
    }

    // setQuery updates the build query, taking an owned copy of `query`.
    pub fn setQuery(self: *Pipeline, query: []const want.PathSet) !void {
        const query2 = try cloneQuery(query, self.system.alloc);
        std.log.info("pipeline query updated", .{});
        self.wt.cancelPendingViews();
        self.query_lock.lockUncancelable(self.system.io);
        defer self.query_lock.unlock(self.system.io);
        const old = self.query;
        self.query = query2;
        freeQuery(old, self.system.alloc);
        self.wt.clearPendingViewsCancel();
    }

    pub fn getQuery(self: *Pipeline, alloc: std.mem.Allocator) ![]want.PathSet {
        self.query_lock.lockUncancelable(self.system.io);
        defer self.query_lock.unlock(self.system.io);
        return cloneQuery(self.query, alloc);
    }

    // cloneQuery deep-copies `query` (each PathSet and the slice itself)
    // into `alloc`.
    fn cloneQuery(query: []const want.PathSet, alloc: std.mem.Allocator) ![]want.PathSet {
        const out = try alloc.alloc(want.PathSet, query.len);
        var done: usize = 0;
        errdefer freeQuery(out[0..done], alloc);
        for (query, 0..) |q, i| {
            out[i] = try q.clone(alloc);
            done = i + 1;
        }
        return out;
    }

    // freeQuery releases a query list allocated by cloneQuery.
    fn freeQuery(query: []const want.PathSet, alloc: std.mem.Allocator) void {
        if (query.len == 0) return;
        for (query) |*q| @constCast(q).deinit(alloc);
        alloc.free(query);
    }

    pub fn latestJob(self: *Pipeline) ?FQJobID {
        self.state_lock.lockUncancelable(self.system.io);
        defer self.state_lock.unlock(self.system.io);
        return self.last_successful;
    }

    pub fn latestSpawnedJob(self: *Pipeline) ?FQJobID {
        self.state_lock.lockUncancelable(self.system.io);
        defer self.state_lock.unlock(self.system.io);
        return self.last_spawned;
    }

    pub fn latestDoneJob(self: *Pipeline) ?FQJobID {
        self.state_lock.lockUncancelable(self.system.io);
        defer self.state_lock.unlock(self.system.io);
        return self.last_done;
    }

    fn run(self: *Pipeline) !void {
        var last_gen: ?u64 = null;
        while (!self.stop.load(.acquire)) {
            var snap = self.wt.view(self.system.io, last_gen) catch |err| {
                if (err == error.Canceled) {
                    if (self.stop.load(.acquire)) return;
                }
                continue;
            };
            defer snap.deinit();
            last_gen = snap.gen;

            const task = self.task.func(self.task.ctx, self.system.io, self.system.alloc, snap.wo(), snap.segment()) catch continue;
            const spawned = self.system.spawn(snap.ro, task) catch continue;
            self.state_lock.lockUncancelable(self.system.io);
            self.last_spawned = spawned[0];
            self.state_lock.unlock(self.system.io);

            const await_result = spawned[1].await();

            self.state_lock.lockUncancelable(self.system.io);
            self.last_done = spawned[0];
            if (await_result) |res| {
                switch (res) {
                    .ok => self.last_successful = spawned[0],
                    .err => {},
                }
            } else |_| {}
            self.state_lock.unlock(self.system.io);
        }
    }

    fn runAsync(self: *Pipeline) void {
        self.run() catch |err| {
            // Tests may drive a failing run on purpose; an error log from a
            // passing test fails the step (see DEV.md).
            if (comptime !builtin.is_test) {
                std.log.err("pipeline run failed: {any}", .{err});
            }
        };
    }
};

test "pipeline init/deinit workflow" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "src");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/root.txt", .data = "ok" });

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    // Root the worktree at `src`, not the System's state dir: importing the
    // state dir would pull the LMDB environment's map-sized `data.mdb` into
    // the store it belongs to.
    var src = try tmp.dir.openDir(std.testing.io, "src", .{ .iterate = true });
    defer src.close(std.testing.io);
    const wt = try WorkTree.createOn(&system, src);
    defer wt.destroy(std.testing.allocator);

    const tb = testTB{};
    const pl = try Pipeline.init(&system, wt, .{ .ctx = @ptrCast(@constCast(&tb)), .func = testTB.callback });
    defer pl.deinit();

    try pl.setQuery(&.{});
}

const testTB = struct {
    pub fn callback(userdata: *anyopaque, io: std.Io, a: std.mem.Allocator, s: stores.WO, fs: wantfs.Segment) anyerror!sys.Task {
        const self: *testTB = @ptrCast(userdata);
        _ = self;
        _ = io;
        _ = a;
        _ = s;
        _ = fs;
        return error.NotImplemented;
    }
};
