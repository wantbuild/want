const std = @import("std");
const wantfs = @import("../wantfs.zig");
const stores = @import("../stores.zig");
const myc = @import("../mycelium.zig");
const System = @import("sys.zig").System;
const WorkTree = @import("worktree.zig").WorkTree;

// Pipeline continuously builds a worktree, by spawning new jobs on System.
// The caller is responsible for calling deinit.
pub const Pipeline = struct {
    system: *System,
    wt: *WorkTree,
    query: wantfs.PathSet = .empty,
    query_lock: std.Io.Mutex = .init,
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

    fn run(self: *Pipeline) void {
        var last_gen: ?u64 = null;
        var s = stores.Mem.init(self.system.alloc);
        defer s.deinit();

        const op = myc.marshalString(s.wo(), "want.build") catch return;
        while (!self.stop.load(.acquire)) {
            var snap = self.wt.view(self.system.io, last_gen) catch |err| {
                if (err == error.Canceled) {
                    if (self.stop.load(.acquire)) return;
                }
                continue;
            };
            defer snap.deinit();
            last_gen = snap.gen;

            _ = self.system.spawn(s.ro(), .{ .op_name = op, .input = undefined }) catch continue;
        }
    }

    fn runAsync(self: *Pipeline) void {
        self.run();
    }
};
