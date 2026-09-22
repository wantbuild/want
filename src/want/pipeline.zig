const std = @import("std");
const wantfs = @import("wantfs");
const zigcelium = @import("zigcelium");
const pathset = @import("pathset.zig");
const sys = @import("sys");

const System = sys.System;
const FQJobID = sys.FQJobID;
const WorkTree = sys.WorkTree;
const wasm = sys.exec.wasm;
const want_init = @embedFile("embedded/want-init.wasm");

// Pipeline continuously builds a worktree, by spawning new jobs on System.
// The caller is responsible for calling deinit.
pub const Pipeline = struct {
    system: *System,
    wt: *WorkTree,
    /// query is the build query: the any-of list of PathSet specs the
    /// pipeline builds for. Empty means nothing is selected.
    query: []const pathset.PathSet = &.{},
    query_lock: std.Io.Mutex = .init,
    state_lock: std.Io.Mutex = .init,
    last_spawned: ?FQJobID = null,
    last_done: ?FQJobID = null,
    last_successful: ?FQJobID = null,
    worker: ?std.Io.Future(void),
    stop: std.atomic.Value(bool),

    pub fn init(
        self: *Pipeline,
        system: *System,
        wt: *WorkTree,
        allocator: std.mem.Allocator,
    ) !void {
        _ = allocator;
        self.* = .{
            .system = system,
            .wt = wt,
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
    }

    pub fn deinit(self: *Pipeline) void {
        self.stop.store(true, .release);
        self.wt.cancelPendingViews();
        if (self.worker) |*worker| {
            worker.cancel(self.system.io);
            worker.await(self.system.io);
            self.worker = null;
        }
        self.query_lock.lockUncancelable(self.system.io);
        defer self.query_lock.unlock(self.system.io);
        freeQuery(self.query, self.system.alloc);
        self.query = &.{};
    }

    // setQuery updates the build query, taking an owned copy of `query`.
    pub fn setQuery(self: *Pipeline, query: []const pathset.PathSet) !void {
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

    pub fn getQuery(self: *Pipeline, alloc: std.mem.Allocator) ![]pathset.PathSet {
        self.query_lock.lockUncancelable(self.system.io);
        defer self.query_lock.unlock(self.system.io);
        return cloneQuery(self.query, alloc);
    }

    // cloneQuery deep-copies `query` (each PathSet and the slice itself)
    // into `alloc`.
    fn cloneQuery(query: []const pathset.PathSet, alloc: std.mem.Allocator) ![]pathset.PathSet {
        const out = try alloc.alloc(pathset.PathSet, query.len);
        var done: usize = 0;
        errdefer freeQuery(out[0..done], alloc);
        for (query, 0..) |q, i| {
            out[i] = try q.clone(alloc);
            done = i + 1;
        }
        return out;
    }

    // freeQuery releases a query list allocated by cloneQuery.
    fn freeQuery(query: []const pathset.PathSet, alloc: std.mem.Allocator) void {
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

            const op = zigcelium.marshal([]const u8, self.system.io, snap.wo(), "wasm.run") catch continue;
            const seg = snap.segment();
            const seg_val = zigcelium.makeAnyValue(wantfs.Segment, self.system.io, snap.wo(), seg) catch continue;
            const exec_task = wasm.Task{
                .wasm_binary = want_init,
                .input = seg_val,
            };
            const input = exec_task.toAnyValue(self.system.io, snap.wo()) catch continue;

            const spawned = self.system.spawn(snap.ro, .{ .op_name = op, .input = input }) catch continue;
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
            std.log.err("pipeline run failed: {any}", .{err});
        };
    }
};
