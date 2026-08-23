const std = @import("std");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const System = @import("sys.zig").System;
const FQJobID = @import("sys.zig").FQJobID;
const WorkTree = @import("worktree.zig").WorkTree;
const wasm = @import("../exec/wasm/wasm.zig");
const want_init = @embedFile("../want/embedded/want-init.wasm");

// Pipeline continuously builds a worktree, by spawning new jobs on System.
// The caller is responsible for calling deinit.
pub const Pipeline = struct {
    system: *System,
    wt: *WorkTree,
    query: wantfs.PathSet = .empty,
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
            .query = .empty,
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
        self.query.deinit(self.system.alloc);
        self.query = .empty;
    }

    // setQuery updates the build query.
    pub fn setQuery(self: *Pipeline, query: wantfs.PathSet) !void {
        const query2 = try query.clone(self.system.alloc);
        std.log.info("pipeline query updated", .{});
        self.wt.cancelPendingViews();
        self.query_lock.lockUncancelable(self.system.io);
        defer self.query_lock.unlock(self.system.io);
        var old = self.query;
        self.query = query2;
        old.deinit(self.system.alloc);
        self.wt.clearPendingViewsCancel();
    }

    pub fn getQuery(self: *Pipeline, alloc: std.mem.Allocator) !wantfs.PathSet {
        self.query_lock.lockUncancelable(self.system.io);
        defer self.query_lock.unlock(self.system.io);
        return try self.query.clone(alloc);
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
            const root = snap.root();
            const root_val = zigcelium.makeAnyValue(wantfs.Root, self.system.io, snap.wo(), root) catch continue;
            const exec_task = wasm.Task{
                .wasm_binary = want_init,
                .input = root_val,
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
