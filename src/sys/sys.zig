const std = @import("std");
const ordered = @import("ordered");
const exec = @import("../exec/root.zig");
const wantvm = @import("../exec/wantvm.zig");
const stores = @import("stores");
const wantfs = @import("../wantfs.zig");
const myc = @import("mycelium");

const Job = @import("job.zig").Job;
const Task = @import("job.zig").Task;
const Pipeline = @import("pipeline.zig").Pipeline;
const WorkTree = @import("worktree.zig").WorkTree;
const MemFS = wantfs.MemFS;

const btree_branching_factor = 8;

// System manages all the jobs running in the build system.
pub const System = struct {
    execs: exec.Executors = .{},
    alloc: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    root_jobs: RootJobMap,
    op_names: std.AutoHashMapUnmanaged(myc.List, []const u8) = .{},

    // watched_dirs are directories that are being continuously imported.
    watched_dirs: std.StringHashMapUnmanaged(*WorkTree) = .{},
    pipelines: std.StringHashMapUnmanaged(*Pipeline) = .{},

    pub fn init(allocator: std.mem.Allocator, io: std.Io) System {
        return .{
            .execs = .{},
            .alloc = allocator,
            .io = io,
            .root_jobs = RootJobMap.init(allocator),
            .op_names = .{},
            .watched_dirs = .{},
            .pipelines = .{},
        };
    }

    pub fn deinit(self: *System) void {
        self.root_jobs.deinit();

        var oit = self.op_names.iterator();
        while (oit.next()) |entry| {
            self.alloc.free(entry.value_ptr.*);
        }
        self.op_names.deinit(self.alloc);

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

    pub fn intern_opname(self: *System, ro: stores.RO, task: Task) !void {
        if (self.op_names.contains(task.op_name)) return;

        const op_name = try self.alloc.alloc(u8, task.op_name.len);
        errdefer self.alloc.free(op_name);

        const n = try ro.get(task.op_name.ref.cid, op_name);
        if (n != task.op_name.len) return error.InvalidStringLength;
        try self.op_names.put(self.alloc, task.op_name, op_name);
    }

    // import is the first step in the build, it loads the directory into the system
    // and returns an FS.
    // memory referenced by FS is owned by the System.
    pub fn import(self: *System, dir: std.Io.Dir) !MemFS {
        var tfs: WorkTree = undefined;
        try tfs.init(self.alloc, self.io, dir);
        defer tfs.deinit();
        return try tfs.exportFS(self.alloc);
    }

    // add_dir adds a directory to the system.
    // It returns a TxnFS, which can be used watched for changes.
    pub fn addDir(self: *System, dir: std.Io.Dir) !*WorkTree {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path_len = try std.Io.Dir.realPath(dir, self.io, &path_buf);
        const path = path_buf[0..path_len];

        if (self.watched_dirs.get(path)) |existing| {
            return existing;
        }

        const path_key = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(path_key);

        const tfs = try self.alloc.create(WorkTree);
        errdefer self.alloc.destroy(tfs);

        try tfs.init(self.alloc, self.io, dir);
        errdefer tfs.deinit();

        try self.watched_dirs.put(self.alloc, path_key, tfs);
        return tfs;
    }

    // spawn spawns a root job and immediately returns it.
    pub fn spawn(self: *System, ro: stores.RO, task: Task) !struct { RootJobID, *Job } {
        try self.intern_opname(ro, task);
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
        var list = std.ArrayList(RootJobID).empty;
        defer list.deinit(alloc);

        var it = try self.root_jobs.iterator();
        defer it.deinit();
        while (try it.next()) |entry| {
            try list.append(alloc, entry.key);
        }

        return list.toOwnedSlice(alloc);
    }

    pub fn getRootJob(self: *System, id: RootJobID) !*Job {
        const pjob = self.root_jobs.get(id) orelse return error.RootJobNotFound;
        return pjob.*;
    }

    fn findWatchedDirKeyByTxnFS(self: *System, tfs: *WorkTree) ?[]const u8 {
        var it = self.watched_dirs.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == tfs) return entry.key_ptr.*;
        }
        return null;
    }

    fn findPipelineKeyByTxnFS(self: *System, tfs: *WorkTree) ?[]const u8 {
        var it = self.pipelines.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.wt == tfs) return entry.key_ptr.*;
        }
        return null;
    }
};

fn sleepMs(ms: u64) void {
    const ns_total = ms * std.time.ns_per_ms;
    const sec: isize = @intCast(ns_total / std.time.ns_per_s);
    const nsec: isize = @intCast(ns_total % std.time.ns_per_s);
    var ts = std.os.linux.timespec{ .sec = sec, .nsec = nsec };
    _ = std.os.linux.nanosleep(&ts, null);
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
