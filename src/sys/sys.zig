const std = @import("std");
const exec = @import("../exec/root.zig");
const wantvm = @import("../exec/wantvm.zig");
const mycelium = @import("../mycelium.zig");
const wantfs = @import("../wantfs.zig");
const Job = @import("job.zig").Job;
const TxnFS = @import("txnfs.zig").TxnFS;
const FS = wantfs.FS;

pub const Task = exec.Task;

// System manages all the jobs running in the build system.
pub const System = struct {
    execs: exec.Executors = .{},
    allocator: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    watched_dirs: std.StringHashMapUnmanaged(*TxnFS) = .{},

    pub fn init(allocator: std.mem.Allocator, io: std.Io) System {
        return .{
            .execs = .{},
            .allocator = allocator,
            .io = io,
            .watched_dirs = .{},
        };
    }

    pub fn deinit(self: *System) void {
        var it = self.watched_dirs.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            const tfs = entry.value_ptr.*;
            tfs.deinit();
            self.allocator.destroy(tfs);
        }
        self.watched_dirs.deinit(self.allocator);
    }

    // import is the first step in the build, it loads the directory into the system
    // and returns an FS.
    // memory referenced by FS is owned by the System.
    pub fn import(self: *System, dir: std.Io.Dir) !FS {
        var tfs: TxnFS = undefined;
        try tfs.init(self.allocator, self.io, dir);
        defer tfs.deinit();
        return try tfs.exportFS(self.allocator);
    }

    // add_dir adds a directory to the system.
    // It returns a TxnFS, which can be used watched for changes.
    pub fn add_dir(self: *System, dir: std.Io.Dir) !*TxnFS {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path_len = try std.Io.Dir.realPath(dir, self.io, &path_buf);
        const path = path_buf[0..path_len];

        if (self.watched_dirs.get(path)) |existing| {
            return existing;
        }

        const path_key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_key);

        const tfs = try self.allocator.create(TxnFS);
        errdefer self.allocator.destroy(tfs);

        try tfs.init(self.allocator, self.io, dir);
        errdefer tfs.deinit();

        try self.watched_dirs.put(self.allocator, path_key, tfs);
        return tfs;
    }

    pub fn spawn_root(self: *System, task: Task) !mycelium.AnyValue {
        var root_job = Job.init(self, task, .{ .max_mem_bytes = 1024 * 1024 });
        defer root_job.deinit();

        try root_job.start();
        return try root_job.await();
    }

    pub fn importModfile(self: *System, dir: std.Io.Dir) !wantvm.ModuleFile {
        const source = try dir.readFileAlloc(self.io, "WANT", self.allocator, .unlimited);
        return .{ .source = source };
    }
};
