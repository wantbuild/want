const std = @import("std");
const ordered = @import("ordered");
const exec = @import("../exec/root.zig");
const wantvm = @import("../exec/wantvm.zig");
const stores = @import("../stores.zig");
const wantfs = @import("../wantfs.zig");
const myc = @import("../mycelium.zig");

const Job = @import("job.zig").Job;
const Task = @import("job.zig").Task;
const TxnFS = @import("txnfs.zig").TxnFS;
const FS = wantfs.FS;

const btree_branching_factor = 8;

// System manages all the jobs running in the build system.
pub const System = struct {
    execs: exec.Executors = .{},
    alloc: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    root_jobs: RootJobMap,

    // watched_dirs are directories that are being continuously imported.
    watched_dirs: std.StringHashMapUnmanaged(*TxnFS) = .{},
    // pipelines are continuous builds that are always running.
    pipelines: std.StringHashMapUnmanaged(*Pipeline),

    pub fn init(allocator: std.mem.Allocator, io: std.Io) System {
        return .{
            .execs = .{},
            .alloc = allocator,
            .io = io,
            .root_jobs = RootJobMap.init(allocator),
            .watched_dirs = .{},
            .pipelines = .{},
        };
    }

    pub fn deinit(self: *System) void {
        self.root_jobs.deinit();

        var pit = self.pipelines.iterator();
        while (pit.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            const pl = entry.value_ptr.*;
            pl.deinit();
            self.alloc.destroy(pl);
        }
        self.pipelines.deinit(self.alloc);

        var it = self.watched_dirs.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            const tfs = entry.value_ptr.*;
            tfs.deinit();
            self.alloc.destroy(tfs);
        }
        self.watched_dirs.deinit(self.alloc);
    }

    // import is the first step in the build, it loads the directory into the system
    // and returns an FS.
    // memory referenced by FS is owned by the System.
    pub fn import(self: *System, dir: std.Io.Dir) !FS {
        var tfs: TxnFS = undefined;
        try tfs.init(self.alloc, self.io, dir);
        defer tfs.deinit();
        return try tfs.exportFS(self.alloc);
    }

    // add_dir adds a directory to the system.
    // It returns a TxnFS, which can be used watched for changes.
    pub fn addDir(self: *System, dir: std.Io.Dir) !*TxnFS {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path_len = try std.Io.Dir.realPath(dir, self.io, &path_buf);
        const path = path_buf[0..path_len];

        if (self.watched_dirs.get(path)) |existing| {
            return existing;
        }

        const path_key = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(path_key);

        const tfs = try self.alloc.create(TxnFS);
        errdefer self.alloc.destroy(tfs);

        try tfs.init(self.alloc, self.io, dir);
        errdefer tfs.deinit();

        try self.watched_dirs.put(self.alloc, path_key, tfs);
        return tfs;
    }

    // set_pipeline starts running a pipeline for the worktree
    pub fn set_pipeline(self: *System, tfs: *TxnFS, query: wantfs.PathSet) !void {
        std.log.info("set_pipeline called: tfs={*}, query={any}", .{ tfs, query });
        if (query == .empty) {
            return self.stop_pipeline(tfs);
        }

        const dir_key = self.findWatchedDirKeyByTxnFS(tfs) orelse return error.UnknownTxnFS;

        if (self.pipelines.fetchRemove(dir_key)) |existing| {
            existing.value.deinit();
            self.alloc.destroy(existing.value);
            self.alloc.free(existing.key);
            tfs.clearPendingViewsCancel();
        }

        const owned_query = try clonePathSet(self.alloc, query);
        errdefer freePathSet(self.alloc, owned_query);

        const pipeline = try self.alloc.create(Pipeline);
        errdefer self.alloc.destroy(pipeline);
        try pipeline.init(self, tfs, owned_query, self.alloc);
        errdefer pipeline.deinit();

        const pipeline_key = try self.alloc.dupe(u8, dir_key);
        errdefer self.alloc.free(pipeline_key);
        try self.pipelines.put(self.alloc, pipeline_key, pipeline);
    }

    // stop_pipeline stops the pipeline running for tfs if it exists.
    pub fn stop_pipeline(self: *System, tfs: *TxnFS) !void {
        const key = self.findPipelineKeyByTxnFS(tfs) orelse return;
        if (self.pipelines.fetchRemove(key)) |entry| {
            entry.value.deinit();
            self.alloc.destroy(entry.value);
            self.alloc.free(entry.key);
            tfs.clearPendingViewsCancel();
        }
    }

    // spawn spawns a root job and immediately returns it.
    pub fn spawn(self: *System, ro: stores.RO, task: Task) !struct { RootJobID, *Job } {
        const rji = RootJobID.init(self.io);
        const root_job = try self.alloc.create(Job);
        root_job.* = Job.init(self, ro, task, rji.created_at, .{ .max_mem_bytes = 1024 * 1024 });
        errdefer root_job.deinit();
        try self.root_jobs.put(rji, root_job);
        try root_job.start();
        return .{ rji, root_job };
    }

    // listRootJobs lists all of the root jobs
    pub fn listRootJobs(self: *System, alloc: std.mem.Allocator) ![]RootJobID {
        var list = std.ArrayList(RootJobID).init(alloc);
        defer list.deinit();

        var it = try self.root_jobs.iterator();
        defer it.deinit();
        while (try it.next()) |entry| {
            try list.append(entry.key);
        }

        return list.toOwnedSlice();
    }

    // listPipelines lists all pipeline names
    pub fn listPipelines(self: *System, alloc: std.mem.Allocator) ![]const u8 {
        var list = std.ArrayList([]const u8).init(alloc);
        defer list.deinit();

        var it = self.pipelines.iterator();
        while (it.next()) |entry| {
            const name = try alloc.dupe(u8, entry.key_ptr.*);
            errdefer alloc.free(name);
            try list.append(name);
        }

        return list.toOwnedSlice();
    }

    pub fn getPipelineQuery(self: *System, dir: std.Io.Dir) !wantfs.PathSet {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path_len = try std.Io.Dir.realPath(dir, self.io, &path_buf);
        const pl = self.pipelines.get(path_buf[0..path_len]);
        if (pl != null) {
            return pl.?.query;
        } else {
            return .empty;
        }
    }

    fn findWatchedDirKeyByTxnFS(self: *System, tfs: *TxnFS) ?[]const u8 {
        var it = self.watched_dirs.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == tfs) return entry.key_ptr.*;
        }
        return null;
    }

    fn findPipelineKeyByTxnFS(self: *System, tfs: *TxnFS) ?[]const u8 {
        var it = self.pipelines.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.txnfs == tfs) return entry.key_ptr.*;
        }
        return null;
    }
};

const Pipeline = struct {
    system: *System,
    txnfs: *TxnFS,
    query: wantfs.PathSet,
    mem: stores.Mem,
    thread: ?std.Thread,
    stop: std.atomic.Value(bool),

    pub fn init(
        self: *Pipeline,
        system: *System,
        txnfs: *TxnFS,
        query: wantfs.PathSet,
        allocator: std.mem.Allocator,
    ) !void {
        self.* = .{
            .system = system,
            .txnfs = txnfs,
            .query = query,
            .mem = stores.Mem.init(allocator),
            .thread = null,
            .stop = .init(false),
        };
        errdefer self.mem.deinit();
        errdefer freePathSet(system.alloc, self.query);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn deinit(self: *Pipeline) void {
        self.stop.store(true, .release);
        self.txnfs.cancelPendingViews();
        if (self.thread) |t| t.join();
        self.mem.deinit();
        freePathSet(self.system.alloc, self.query);
    }

    fn run(self: *Pipeline) void {
        var last_gen: ?u64 = null;
        var s = stores.Mem.init(self.system.alloc);
        defer s.deinit();

        const op = myc.marshalString(s.wo(), "want.build") catch return;
        while (!self.stop.load(.acquire)) {
            var snap = self.txnfs.view(self.system.io, last_gen) catch |err| {
                if (err == error.Canceled) {
                    if (self.stop.load(.acquire)) return;
                    sleepMs(5);
                }
                continue;
            };
            defer snap.deinit();
            last_gen = snap.gen;

            _ = self.system.spawn(s.ro(), .{ .op_name = op, .input = undefined }) catch continue;
        }
    }
};

fn sleepMs(ms: u64) void {
    const ns_total = ms * std.time.ns_per_ms;
    const sec: isize = @intCast(ns_total / std.time.ns_per_s);
    const nsec: isize = @intCast(ns_total % std.time.ns_per_s);
    var ts = std.os.linux.timespec{ .sec = sec, .nsec = nsec };
    _ = std.os.linux.nanosleep(&ts, null);
}

fn clonePathSet(alloc: std.mem.Allocator, query: wantfs.PathSet) !wantfs.PathSet {
    return switch (query) {
        .empty => .empty,
        .unit => |p| .{ .unit = try alloc.dupe(u8, p) },
        .prefix => |p| .{ .prefix = try alloc.dupe(u8, p) },
        .suffix => |p| .{ .suffix = try alloc.dupe(u8, p) },
        .NOT => |child| blk: {
            const out = try alloc.create(wantfs.PathSet);
            errdefer alloc.destroy(out);
            out.* = try clonePathSet(alloc, child.*);
            break :blk .{ .NOT = out };
        },
        .AND => |children| blk: {
            var out = try alloc.alloc(wantfs.PathSet, children.len);
            errdefer alloc.free(out);

            var i: usize = 0;
            errdefer {
                var j: usize = 0;
                while (j < i) : (j += 1) freePathSet(alloc, out[j]);
                alloc.free(out);
            }
            for (children) |child| {
                out[i] = try clonePathSet(alloc, child);
                i += 1;
            }
            break :blk .{ .AND = out };
        },
        .OR => |children| blk: {
            var out = try alloc.alloc(wantfs.PathSet, children.len);
            errdefer alloc.free(out);

            var i: usize = 0;
            errdefer {
                var j: usize = 0;
                while (j < i) : (j += 1) freePathSet(alloc, out[j]);
                alloc.free(out);
            }
            for (children) |child| {
                out[i] = try clonePathSet(alloc, child);
                i += 1;
            }
            break :blk .{ .OR = out };
        },
    };
}

fn freePathSet(alloc: std.mem.Allocator, query: wantfs.PathSet) void {
    switch (query) {
        .empty => {},
        .unit => |p| alloc.free(p),
        .prefix => |p| alloc.free(p),
        .suffix => |p| alloc.free(p),
        .NOT => |child| {
            freePathSet(alloc, child.*);
            alloc.destroy(child);
        },
        .AND => |children| {
            for (children) |child| freePathSet(alloc, child);
            alloc.free(children);
        },
        .OR => |children| {
            for (children) |child| freePathSet(alloc, child);
            alloc.free(children);
        },
    }
}

// RootJobs (no parent), have a distinct ID, which is the timestamp
// and a random value.
pub const RootJobID = packed struct {
    created_at: u64,
    random: u64,
    pub fn init(io: std.Io) RootJobID {
        const created_at = std.Io.Timestamp.now(io, .real);
        var r: u64 = undefined;
        io.random(std.mem.asBytes(&r));
        return .{ .created_at = @intCast(created_at.toMilliseconds()), .random = r };
    }
};

fn compareRootJobIDs(a: RootJobID, b: RootJobID) std.math.Order {
    const created_order = std.math.order(a.created_at, b.created_at);
    if (created_order != .eq) return created_order;
    return std.math.order(a.random, b.random);
}

const RootJobMap = ordered.BTreeMap(RootJobID, *Job, compareRootJobIDs, btree_branching_factor);
