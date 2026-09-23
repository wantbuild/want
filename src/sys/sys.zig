const std = @import("std");
const ordered = @import("ordered");
const exec = @import("../exec/root.zig");
const stores = @import("stores");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const lmdb = @import("lmdb");

const Job = @import("job.zig").Job;
const Task = @import("job.zig").Task;
const JobLimits = @import("job.zig").JobLimits;
const WorkTree = @import("worktree.zig").WorkTree;
const CachedFS = @import("cachedfs.zig").CachedFS;
const MemFS = wantfs.MemFS;

const btree_branching_factor = 8;

// System manages all the jobs running in the build system.
pub const System = struct {
    alloc: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    runtime_dir: std.Io.Dir,
    execs: exec.Executor,
    lock: std.Io.RwLock = .init,
    fsstore: *CachedFS,
    lmdb_env: lmdb.Environment,
    /// import_cache is the shared, persistent importer cache. It lives in a
    /// named LMDB database (a second table) in the same environment as the
    /// executor cache, so imported file extents survive across sessions.
    import_cache: wantfs.Importer.Cache,

    root_job_cache: RootJobMap,
    op_names: std.AutoHashMapUnmanaged(myc.String, []const u8) = .{},
    // watched_dirs are directories that are being continuously imported.
    watched_dirs: WorkTreeHM = .{},
    ports: PortHM,

    const WorkTreeHM = std.StringHashMapUnmanaged(*WorkTree);
    pub const MycPort = myc.Port(void, void);
    const PortHM = std.AutoHashMap(MycPort, Resource);

    pub fn init(allocator: std.mem.Allocator, io: std.Io, runtime_dir: std.Io.Dir) !System {
        try runtime_dir.createDirPath(io, "blob");
        const blob_dir = try runtime_dir.openDir(io, "blob", .{});

        const fsstore = try allocator.create(CachedFS);
        errdefer allocator.destroy(fsstore);
        fsstore.* = CachedFS.init(allocator, blob_dir);
        fsstore.link();

        // Open the persistent task cache at {runtime_dir}/want.db.
        try runtime_dir.createDirPath(io, "want.db");
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path_len = try std.Io.Dir.realPath(runtime_dir, io, &path_buf);
        const path = path_buf[0..path_len];
        var db_path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const db_path = try std.fmt.bufPrint(&db_path_buf, "{s}/want.db", .{path});
        db_path_buf[db_path.len] = 0;

        // Open the exec runtime dir at {runtime_dir}/exec. Sub-executors each
        // get their own directory beneath it.
        try runtime_dir.createDirPath(io, "exec");
        const exec_dir = try runtime_dir.openDir(io, "exec", .{});

        const lmdb_env = try lmdb.Environment.init(@ptrCast(db_path.ptr), .{ .max_dbs = 2 });
        const executor = try exec.Executor.init(io, lmdb_env, exec_dir);
        const import_cache = try wantfs.Importer.Cache.init(lmdb_env);
        var self = System{
            .execs = executor,
            .alloc = allocator,
            .io = io,
            .runtime_dir = runtime_dir,
            .fsstore = fsstore,
            .lmdb_env = lmdb_env,
            .import_cache = import_cache,
            .root_job_cache = RootJobMap.init(allocator),
            .ports = PortHM.init(allocator),
            .op_names = .{},
            .watched_dirs = .{},
        };
        try self.runtime_dir.createDirPath(self.io, "root_job");
        return self;
    }

    pub fn deinit(self: *System) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        var jit = self.root_job_cache.iterator() catch return;
        defer jit.deinit();
        while (jit.next() catch null) |entry| {
            const job = entry.value;
            job.deinit();
            self.alloc.destroy(job);
        }
        self.root_job_cache.deinit();

        var oit = self.op_names.iterator();
        while (oit.next()) |entry| {
            self.alloc.free(entry.value_ptr.*);
        }
        self.op_names.deinit(self.alloc);

        var it = self.watched_dirs.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            const tfs = entry.value_ptr.*;
            tfs.deinit();
            self.alloc.destroy(tfs);
        }
        self.watched_dirs.deinit(self.alloc);
        var pit = self.ports.iterator();
        while (pit.next()) |entry| {
            // host ports carry an interned copy of their path (see add_port);
            // the interned bytes are freed with the system.
            switch (entry.value_ptr.*) {
                .host_ro, .host_rw => |path| self.alloc.free(path),
                else => {},
            }
        }
        self.ports.deinit();
        self.import_cache.deinit();
        self.execs.deinit(self.io);
        self.fsstore.deinit(self.io);
        self.alloc.destroy(self.fsstore);
    }

    pub fn intern_opname(self: *System, ro: stores.RO, task: Task) !void {
        if (self.op_names.contains(task.op_name)) return;

        const op_name = try self.alloc.alloc(u8, task.op_name.len);
        errdefer self.alloc.free(op_name);

        const n = try ro.get(self.io, task.op_name.ref.cid, op_name);
        if (n != task.op_name.len) return error.InvalidStringLength;
        try self.op_names.put(self.alloc, task.op_name, op_name);
    }

    // import is the first step in the build, it loads the directory into the system
    // and returns an FS.
    // memory referenced by FS is owned by the System.
    pub fn import(self: *System, dir: std.Io.Dir) !MemFS {
        var tfs: WorkTree = undefined;
        try tfs.init(self.alloc, self.io, dir, self.fsstore.rw(), &self.import_cache);
        defer tfs.deinit();
        return try tfs.exportFS(self.alloc);
    }

    // add_dir adds a directory to the system.
    // It returns a TxnFS, which can be used watched for changes.
    pub fn addDir(self: *System, dir: std.Io.Dir) !*WorkTree {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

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

        try tfs.init(self.alloc, self.io, dir, self.fsstore.rw(), &self.import_cache);
        errdefer tfs.deinit();

        try self.watched_dirs.put(self.alloc, path_key, tfs);
        return tfs;
    }

    // spawn spawns a root job and immediately returns it.
    pub fn spawn(self: *System, ro: stores.RO, task: Task) !struct { FQJobID, *Job } {
        try zigcelium.sync(Task, self.io, self.alloc, ro, self.fsstore.rw().wo(), task);
        return _spawn(self, null, self.fsstore.rw().ro(), task);
    }

    pub fn _spawn(self: *System, parent: ?*Job, ro: stores.RO, task: Task) !struct { FQJobID, *Job } {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        try self.intern_opname(ro, task);
        const fqid = FQJobID.init(self.io);

        const hex_name = fqid.toString();

        var job_path_buf: [4 + 32 + 1]u8 = undefined;
        const job_path = try std.fmt.bufPrint(&job_path_buf, "job/{s}", .{hex_name[0..]});
        try self.runtime_dir.createDirPath(self.io, job_path);
        const job_dir = try self.runtime_dir.openDir(self.io, job_path, .{ .iterate = true });
        errdefer job_dir.close(self.io);

        if (parent) |p| {
            var parent_path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const parent_path_len = try std.Io.Dir.realPath(p.dir, self.io, &parent_path_buf);
            const parent_path = parent_path_buf[0..parent_path_len];

            var parent_link_buf: [4 + 32 + 7 + 1]u8 = undefined;
            const parent_link = try std.fmt.bufPrint(&parent_link_buf, "job/{s}/parent", .{hex_name[0..]});
            try self.runtime_dir.symLink(self.io, parent_path, parent_link, .{ .is_directory = true });

            var children_buf: [4096]u8 = undefined;
            const existing = p.dir.readFile(self.io, "children", &children_buf) catch &.{};
            const offset = existing.len;
            const id_bytes = std.mem.asBytes(&fqid);
            @memcpy(children_buf[offset .. offset + id_bytes.len], id_bytes);
            try p.dir.writeFile(self.io, .{ .sub_path = "children", .data = children_buf[0 .. offset + id_bytes.len] });
        } else {
            var link_path_buf: [9 + 32 + 1]u8 = undefined;
            const link_path = try std.fmt.bufPrint(&link_path_buf, "root_job/{s}", .{hex_name[0..]});
            var target_buf: [7 + 32 + 1]u8 = undefined;
            const target = try std.fmt.bufPrint(&target_buf, "../job/{s}", .{hex_name[0..]});
            try self.runtime_dir.symLink(self.io, target, link_path, .{ .is_directory = true });
        }

        const root_job = try self.alloc.create(Job);
        root_job.* = try Job.init(self, job_dir, ro, task, fqid, .{ .max_mem_bytes = 1024 * 1024 });
        errdefer root_job.deinit();
        if (parent == null) {
            try self.root_job_cache.put(fqid, root_job);
            try root_job.start();
        }
        return .{ fqid, root_job };
    }

    // listRootJobs lists all of the root jobs. Only their IDs are returned;
    // individual jobs are loaded into the cache lazily on access.
    pub fn listRootJobs(self: *System, alloc: std.mem.Allocator) ![]FQJobID {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);

        var list = std.ArrayList(FQJobID).empty;
        defer list.deinit(alloc);

        // Include IDs already in the cache (jobs spawned this session).
        var it = self.root_job_cache.iterator() catch return error.Invalid;
        defer it.deinit();
        while (try it.next()) |entry| {
            try list.append(alloc, entry.key);
        }

        // Scan the on-disk root_job directory for jobs not yet cached.
        const root_job_dir = self.runtime_dir.openDir(self.io, "root_job", .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound) return list.toOwnedSlice(alloc);
            return err;
        };
        defer root_job_dir.close(self.io);

        var dit = root_job_dir.iterate();
        while (try dit.next(self.io)) |entry| {
            if (entry.kind != .sym_link and entry.kind != .directory) continue;
            const fqid = parseFQJobID(entry.name) catch continue;
            if (self.root_job_cache.contains(fqid)) continue;
            try list.append(alloc, fqid);
        }

        return list.toOwnedSlice(alloc);
    }

    pub fn getRootJob(self: *System, id: FQJobID) !*Job {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        if (self.root_job_cache.get(id)) |pjob| return pjob.*;
        return try self.loadRootJob(id);
    }

    // loadRootJob loads a single root job from disk into the cache on demand.
    fn loadRootJob(self: *System, id: FQJobID) !*Job {
        const hex = id.toString();
        var root_path_buf: [9 + 32 + 1]u8 = undefined;
        const root_path = try std.fmt.bufPrint(&root_path_buf, "root_job/{s}", .{hex[0..]});
        const sub_dir = self.runtime_dir.openDir(self.io, root_path, .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound) return error.RootJobNotFound;
            return err;
        };
        errdefer sub_dir.close(self.io);

        const root_job = try self.alloc.create(Job);
        errdefer self.alloc.destroy(root_job);

        root_job.* = try Job.initDone(self, sub_dir, id, .{ .max_mem_bytes = 1024 * 1024 });
        try self.root_job_cache.put(id, root_job);
        return root_job;
    }

    /// add_port adds a port to the system.
    /// Ports give access to additional resources on the host.
    pub fn add_port(self: *System, port: Resource) !MycPort {
        if (port == .sys) {
            return .{ .token = 0 };
        }
        var ret: MycPort = .{ .token = 0 };
        try self.io.randomSecure(std.mem.asBytes(&ret));
        const port2: Resource = switch (port) {
            .host_ro => |p| .{ .host_ro = try self.intern_bytes(p) },
            .host_rw => |p| .{ .host_rw = try self.intern_bytes(p) },
            else => port,
        };
        try self.ports.put(ret, port2);
        return ret;
    }

    fn intern_bytes(self: *System, x: []const u8) ![]const u8 {
        const internal = try self.alloc.alloc(u8, x.len);
        std.mem.copyForwards(u8, internal, x);
        return internal;
    }

    pub fn get_port(self: System, port: MycPort) ?Resource {
        if (port.token == 0) {
            return .sys;
        }
        return self.ports.get(port);
    }

    pub fn drop_port(self: *System, x: MycPort) void {
        if (self.get_port(x)) |port| {
            switch (port) {
                // TODO: need to free host paths here?
                else => {},
            }
            _ = self.ports.remove(x);
        }
    }
};

/// Resource represents access to an external resource.
/// The System can intern ports representing resources
/// and return myc.Port's as tokens.
/// myc.Ports can be included arbitrarily in task data.
pub const Resource = union(enum) {
    sys,
    /// stdin is the process's standard input stream.
    stdin: std.Io.File,
    /// stdout is the process's standard output stream.
    stdout: std.Io.File,
    /// stderr is the process's standard error stream.
    stderr: std.Io.File,
    /// wtro is a read-only WorkTree
    wt_ro: *WorkTree,
    // wtrw is a read-write WorkTree
    wt_rw: *WorkTree,
    host_ro: []const u8,
    host_rw: []const u8,
    /// internet grants the capability to reach the internet: a container tun
    /// whose backend names this port may proxy flows to host sockets. It is
    /// void; holding the token is the whole capability.
    internet,
};

fn parseFQJobID(name: []const u8) !FQJobID {
    if (name.len != 32) return error.InvalidJobDirName;
    const created_at = try std.fmt.parseInt(u64, name[0..16], 16);
    const random = try std.fmt.parseInt(u64, name[16..32], 16);
    return .{ .created_at = created_at, .random = random };
}

// RootJobs (no parent), have a distinct ID, which is the timestamp
// and a random value.
pub const FQJobID = packed struct {
    created_at: u64,
    random: u64,
    pub fn init(io: std.Io) FQJobID {
        const created_at = std.Io.Timestamp.now(io, .real);
        var r: u64 = undefined;
        io.random(std.mem.asBytes(&r));
        return .{ .created_at = @intCast(created_at.toMilliseconds()), .random = r };
    }

    pub fn toString(self: FQJobID) [32]u8 {
        var buf: [32]u8 = undefined;
        _ = std.fmt.bufPrint(&buf, "{x:0>16}{x:0>16}", .{ self.created_at, self.random }) catch unreachable;
        return buf;
    }
};

fn compareFQJobIDs(a: FQJobID, b: FQJobID) std.math.Order {
    const created_order = std.math.order(a.created_at, b.created_at);
    if (created_order != .eq) return created_order;
    return std.math.order(a.random, b.random);
}

const RootJobMap = ordered.BTreeMap(FQJobID, *Job, compareFQJobIDs, btree_branching_factor);
