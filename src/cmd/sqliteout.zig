//! sqliteout is `want build --sqlite DSN`/`want build-git --sqlite DSN`'s
//! SQLite export: it owns the connection to the export database and the
//! schema (init.sql) the build's job events are recorded into. The DSN may
//! name a fresh database or an existing export; opening creates the file when
//! necessary; callers use isEmpty to decide whether to run initTables.
const std = @import("std");
const sqlite = @import("sqlite");
const sys = @import("sys");
const exec = @import("exec");
const want = @import("want");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const stores = @import("stores");
const myccanon = @import("myccanon");

const init_sql = @embedFile("init.sql");
pub const Writer = @This();
const Self = Writer;

pub const Db = sqlite.Db;

db: *sqlite.Db,
alloc: std.mem.Allocator,
tx_depth: usize = 0,

stmts: struct {
    begin_tx: ?sqlite.DynamicStatement = null,
    commit_tx: ?sqlite.DynamicStatement = null,
    rollback_tx: ?sqlite.DynamicStatement = null,
    insert_mycelium: ?sqlite.DynamicStatement = null,
    select_mycelium: ?sqlite.DynamicStatement = null,
    insert_jobs: ?sqlite.DynamicStatement = null,
    insert_jobs_jobs: ?sqlite.DynamicStatement = null,
    insert_job_runs: ?sqlite.DynamicStatement = null,
    insert_job_results: ?sqlite.DynamicStatement = null,
    insert_job_log: ?sqlite.DynamicStatement = null,
    insert_wantfs_seg: ?sqlite.DynamicStatement = null,
    select_wantfs_seg: ?sqlite.DynamicStatement = null,
    insert_wantfs_info: ?sqlite.DynamicStatement = null,
    insert_wantfs_ext: ?sqlite.DynamicStatement = null,
    insert_build: ?sqlite.DynamicStatement = null,
    select_build: ?sqlite.DynamicStatement = null,
    insert_build_sub: ?sqlite.DynamicStatement = null,
    insert_build_target: ?sqlite.DynamicStatement = null,
    insert_build_target_output: ?sqlite.DynamicStatement = null,
} = .{},

pub fn init(db: *sqlite.Db, alloc: std.mem.Allocator) !Self {
    // foreign_keys is a per-connection setting; enable it every time a
    // connection is wrapped, including when its schema already exists.
    try db.exec("PRAGMA foreign_keys = ON", .{}, .{});
    return .{
        .db = db,
        .alloc = alloc,
    };
}

pub fn deinit(self: *Self) void {
    self.rollback();
    if (self.stmts.begin_tx) |*stmt| stmt.deinit();
    if (self.stmts.commit_tx) |*stmt| stmt.deinit();
    if (self.stmts.rollback_tx) |*stmt| stmt.deinit();
    if (self.stmts.insert_mycelium) |*stmt| stmt.deinit();
    if (self.stmts.select_mycelium) |*stmt| stmt.deinit();
    if (self.stmts.insert_jobs) |*stmt| stmt.deinit();
    if (self.stmts.insert_jobs_jobs) |*stmt| stmt.deinit();
    if (self.stmts.insert_job_runs) |*stmt| stmt.deinit();
    if (self.stmts.insert_job_results) |*stmt| stmt.deinit();
    if (self.stmts.insert_job_log) |*stmt| stmt.deinit();
    if (self.stmts.insert_wantfs_seg) |*stmt| stmt.deinit();
    if (self.stmts.select_wantfs_seg) |*stmt| stmt.deinit();
    if (self.stmts.insert_wantfs_info) |*stmt| stmt.deinit();
    if (self.stmts.insert_wantfs_ext) |*stmt| stmt.deinit();
    if (self.stmts.insert_build) |*stmt| stmt.deinit();
    if (self.stmts.select_build) |*stmt| stmt.deinit();
    if (self.stmts.insert_build_sub) |*stmt| stmt.deinit();
    if (self.stmts.insert_build_target) |*stmt| stmt.deinit();
    if (self.stmts.insert_build_target_output) |*stmt| stmt.deinit();
}

/// prepared returns the cached statement for `slot`, preparing it on first
/// use. The sqlite driver has no statement cache: Db.exec and Db.one prepare
/// and finalize a statement on every call.
fn prepared(self: *Self, slot: *?sqlite.DynamicStatement, query: []const u8) !*sqlite.DynamicStatement {
    if (slot.*) |*stmt| {
        // A statement that has been stepped must be reset before it can be
        // bound and stepped again.
        stmt.reset();
        return stmt;
    }
    slot.* = try self.db.prepareDynamic(query);
    return if (slot.*) |*stmt| stmt else unreachable;
}

/// begin starts a transaction that batches subsequent writes. Methods called
/// while it is open join this transaction instead of starting their own.
pub fn begin(self: *Self) !void {
    if (self.tx_depth != 0) return error.TransactionAlreadyOpen;
    const begin_tx = try self.prepared(&self.stmts.begin_tx, "BEGIN IMMEDIATE");
    try begin_tx.exec(.{}, .{});
    self.tx_depth = 1;
}

/// commit ends the transaction opened by begin and makes its writes visible.
pub fn commit(self: *Self) !void {
    if (self.tx_depth == 0) return error.NoTransaction;
    const commit_tx = try self.prepared(&self.stmts.commit_tx, "COMMIT");
    try commit_tx.exec(.{}, .{});
    self.tx_depth = 0;
}

/// rollback discards the transaction opened by begin, if any.
pub fn rollback(self: *Self) void {
    if (self.tx_depth == 0) return;
    const rollback_tx = self.prepared(&self.stmts.rollback_tx, "ROLLBACK") catch return;
    rollback_tx.exec(.{}, .{}) catch {};
    self.tx_depth = 0;
}

fn beginAuto(self: *Self) !bool {
    if (self.tx_depth != 0) return false;
    try self.begin();
    return true;
}

/// open opens the export database at `dsn` read-write, creating it if it does
/// not exist. A DSN is either a path or a SQLite URI (`file:...`; the
/// connection enables SQLITE_OPEN_URI), or ":memory:" for a throwaway
/// database. The path is copied by SQLite, so the caller keeps ownership of
/// the DSN slice.
pub fn open(alloc: std.mem.Allocator, dsn: []const u8) !sqlite.Db {
    if (dsn.len == 0) return error.EmptyDsn;

    const open_flags: sqlite.Db.OpenFlags = .{ .write = true, .create = true };
    if (std.mem.eql(u8, dsn, ":memory:")) {
        return sqlite.Db.init(.{ .mode = .Memory, .open_flags = open_flags });
    }

    const path = try alloc.dupeSentinel(u8, dsn, 0);
    defer alloc.free(path);
    return sqlite.Db.init(.{
        .mode = .{ .File = path },
        .open_flags = open_flags,
    });
}

/// Exporter owns an opened database and its Writer. It is heap-allocated so
/// the Writer's pointer to the embedded Db stays stable for its lifetime.
pub const Exporter = struct {
    db: sqlite.Db,
    writer: Writer,
    alloc: std.mem.Allocator,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, dsn: []const u8) !*Exporter {
        const self = try alloc.create(Exporter);
        errdefer alloc.destroy(self);

        self.alloc = alloc;
        self.db = try open(alloc, dsn);
        errdefer self.db.deinit();
        self.writer = try Writer.init(&self.db, alloc);
        errdefer self.writer.deinit();

        if (try self.writer.isEmpty()) try self.writer.initTables(io);
        return self;
    }

    pub fn deinit(self: *Exporter) void {
        self.writer.deinit();
        self.db.deinit();
    }
};

/// isEmpty reports whether the database has no user tables. SQLite's own
/// tables (`sqlite_*`) do not count.
pub fn isEmpty(self: Self) !bool {
    const table_count = (try self.db.one(i64,
        \\SELECT count(*)
        \\FROM sqlite_master
        \\WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
    , .{}, .{})).?;
    return table_count == 0;
}

/// initTables always runs the init.sql setup. The caller decides whether the
/// database needs initialization (see isEmpty); this function does not skip.
pub fn initTables(self: Self, io: std.Io) !void {
    _ = io;
    // execMulti stops only at a NUL after a statement, not at whitespace, so
    // hand it a trimmed, sentinel-terminated copy of the schema.
    const alloc = self.alloc;
    const schema = try alloc.dupeSentinel(u8, std.mem.trim(u8, init_sql, " \t\r\n"), 0);
    defer alloc.free(schema);
    try self.db.execMulti(schema, .{});
}

/// jobCreated inserts the row for a job entering the spawned state. It also
/// stores the job's task bytes in mycelium_store, references them from the
/// jobs row, and records the job's parent relationship when it has one.
pub fn jobCreated(self: *Self, info: sys.JobInfo, job: *sys.Job) !void {
    const limits = job.limit;
    var task = info.task;
    const task_data = myc.asBytes(sys.Task, &task);
    const task_cid = stores.hash(0, task_data);

    const owned_tx = try self.beginAuto();
    errdefer if (owned_tx) self.rollback();
    try self.putRaw(task_cid, null, task_data);

    const id = jobIDBlob(info.fqid);
    const task_cid_blob = cidBlob(task_cid);
    const spawned_at = timeParts(spawnedAt(info.state).nanoseconds);
    const insert_jobs = try self.prepared(&self.stmts.insert_jobs,
        \\INSERT OR IGNORE INTO jobs (
        \\    id,
        \\    budget_cpu, budget_mem, budget_timeout,
        \\    task_cid, task_op,
        \\    created_at_sec, created_at_ns
        \\) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
    );
    try insert_jobs.exec(.{}, .{
        sqlite.Blob{ .data = &id },
        limits.cpu,
        limits.memory,
        limits.timeout,
        sqlite.Blob{ .data = &task_cid_blob },
        info.opName(),
        spawned_at.sec,
        spawned_at.ns,
    });

    if (job.parent) |parent| {
        const parent_id = jobIDBlob(parent.fqid);
        const insert_jobs_jobs = try self.prepared(
            &self.stmts.insert_jobs_jobs,
            "INSERT OR IGNORE INTO jobs_jobs(parent, slot, child) VALUES (?, ?, ?)",
        );
        try insert_jobs_jobs.exec(.{}, .{
            sqlite.Blob{ .data = &parent_id },
            job.parent_handle,
            sqlite.Blob{ .data = &id },
        });
    }
    // A build job also records the build itself (its srcfs) and, when it is a
    // submodule, its edge from the parent build.
    if (std.mem.eql(u8, info.opName(), exec.want_exec.OP_BUILD)) {
        try self.buildCreated(info, job);
    }
    if (owned_tx) try self.commit();
}

/// jobRunning inserts the row for a job entering the running state. A spawned
/// job has no running transition.
pub fn jobRunning(self: *Self, info: sys.JobInfo) !void {
    const running = switch (info.state) {
        .running => |r| Running{
            .running_at = r.running_at,
            .queued_acc = r.queued_acc,
            .queuing_since = r.queuing_since,
        },
        .done => |d| Running{
            .running_at = d.running_at,
            .queued_acc = d.queued_acc,
            .queuing_since = null,
        },
        .spawned => return error.JobNotRunning,
    };

    const id = jobIDBlob(info.fqid);
    const first_at = timeParts(running.running_at.nanoseconds);
    const queued_ns = if (running.queued_acc.nanoseconds < 0)
        @as(i96, 0)
    else
        running.queued_acc.nanoseconds;
    const queued = timeParts(queued_ns);
    const since: ?TimeParts = if (running.queuing_since) |ts| timeParts(ts.nanoseconds) else null;

    const owned_tx = try self.beginAuto();
    errdefer if (owned_tx) self.rollback();
    const insert_job_runs = try self.prepared(&self.stmts.insert_job_runs,
        \\INSERT OR IGNORE INTO job_runs (
        \\    job,
        \\    first_at_sec, first_at_ns,
        \\    queued_acc_sec, queued_acc_ns,
        \\    queuing_since_sec, queuing_since_ns
        \\) VALUES (?, ?, ?, ?, ?, ?, ?)
    );
    try insert_job_runs.exec(.{}, .{
        sqlite.Blob{ .data = &id },
        first_at.sec,
        first_at.ns,
        queued.sec,
        queued.ns,
        if (since) |p| p.sec else null,
        if (since) |p| p.ns else null,
    });
    if (owned_tx) try self.commit();
}

/// jobDone inserts the row for a finished job. A successful or
/// application-error result stores its AnyValue payload
/// in mycelium_store; a system error stores its name as an untyped value.
/// When `job` is supplied, a finished build job also records its targets and
/// per-target outputs, and every finished job records its log streams.
pub fn jobDone(self: *Self, io: std.Io, store: stores.RO, info: sys.JobInfo, job: ?*sys.Job) !void {
    const done = switch (info.state) {
        .done => |d| d,
        else => return error.JobNotDone,
    };

    const owned_tx = try self.beginAuto();
    errdefer if (owned_tx) self.rollback();
    var is_error: u8 = 0;
    var payload_cid: stores.CID = undefined;
    if (done.result) |result| {
        switch (result) {
            .ok => |ok| {
                payload_cid = ok.value.ref.cid;
                try self.putStored(io, store, payload_cid, ok.value._type.ref.cid);
            },
            .err => |value| {
                is_error = 1;
                payload_cid = value.ref.cid;
                try self.putStored(io, store, payload_cid, value._type.ref.cid);
            },
        }
    } else |err| {
        is_error = 1;
        const name = @errorName(err);
        payload_cid = stores.hash(0, name);
        try self.putRaw(payload_cid, null, name);
    }

    const id = jobIDBlob(info.fqid);
    const payload = cidBlob(payload_cid);
    const done_at = timeParts(done.done_at.nanoseconds);
    const insert_job_results = try self.prepared(&self.stmts.insert_job_results,
        \\INSERT OR IGNORE INTO job_results (
        \\    job, is_error, payload,
        \\    done_at_sec, done_at_ns
        \\) VALUES (?, ?, ?, ?, ?)
    );
    try insert_job_results.exec(.{}, .{
        sqlite.Blob{ .data = &id },
        is_error,
        sqlite.Blob{ .data = &payload },
        done_at.sec,
        done_at.ns,
    });

    if (job) |finished| {
        if (std.mem.eql(u8, info.opName(), exec.want_exec.OP_BUILD)) {
            try self.buildDone(io, store, info, finished);
        }
        try self.jobLogsDone(io, finished);
    }
    if (owned_tx) try self.commit();
}

/// WantfsRow is a wantfs_segs row: its synthetic id and the segment's opaque
/// ref content address.
const WantfsRow = struct { id: i64, cid: stores.CID };

/// insertWantfs copies `seg` into mycelium_store (the segment's opaque-ref
/// index and every extent blob it references), inserts its wantfs_segs row,
/// and indexes every info and extent entry. Repeated calls for the same
/// segment are idempotent, so a segment shared by many builds has one row.
fn insertWantfs(self: *Self, io: std.Io, ro: stores.RO, wo: stores.WO, seg: wantfs.Segment) !WantfsRow {
    // The segment's identity is the opaque ref its marshalling produces; that
    // is the same cid the build task and Output carry.
    const ref = try seg.myceliumMarshal(io, wo);
    const cid = ref.cid;
    const cid_bytes = cidBlob(cid);
    try self.putStored(io, ro, cid, null);

    const insert_seg = try self.prepared(&self.stmts.insert_wantfs_seg, "INSERT OR IGNORE INTO wantfs_segs(cid) VALUES (?)");
    try insert_seg.exec(.{}, .{sqlite.Blob{ .data = &cid_bytes }});
    const select_seg = try self.prepared(&self.stmts.select_wantfs_seg, "SELECT id FROM wantfs_segs WHERE cid = ?");
    const seg_id = (try select_seg.one(i64, .{}, .{sqlite.Blob{ .data = &cid_bytes }})).?;

    const alloc = self.alloc;
    var it = try wantfs.Iter.init(io, alloc, ro, seg, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        switch (entry.value) {
            .info => |info| {
                const insert_info = try self.prepared(&self.stmts.insert_wantfs_info, "INSERT OR IGNORE INTO wantfs_infos(seg, path, mode) VALUES (?, ?, ?)");
                try insert_info.exec(.{}, .{ seg_id, entry.key.path, info.mode });
            },
            .extent => |ext| {
                try self.putStored(io, ro, ext.ref, null);
                const ext_bytes = cidBlob(ext.ref);
                const insert_ext = try self.prepared(&self.stmts.insert_wantfs_ext, "INSERT OR IGNORE INTO wantfs_exts(seg, path, end_at, len, cid) VALUES (?, ?, ?, ?, ?)");
                try insert_ext.exec(.{}, .{
                    seg_id,
                    entry.key.path,
                    entry.key.end_at,
                    ext.len,
                    sqlite.Blob{ .data = &ext_bytes },
                });
            },
        }
    }
    return .{ .id = seg_id, .cid = cid };
}

/// insertBuild inserts the build identified by its srcfs (indexing the srcfs
/// wantfs segment) and returns its builds row. Repeated calls for the same
/// srcfs return the existing row.
fn insertBuild(self: *Self, io: std.Io, ro: stores.RO, wo: stores.WO, srcfs: wantfs.Segment) !WantfsRow {
    const seg = try self.insertWantfs(io, ro, wo, srcfs);
    const srcfs_bytes = cidBlob(seg.cid);
    const insert = try self.prepared(&self.stmts.insert_build, "INSERT OR IGNORE INTO builds(srcfs) VALUES (?)");
    try insert.exec(.{}, .{sqlite.Blob{ .data = &srcfs_bytes }});
    const select = try self.prepared(&self.stmts.select_build, "SELECT id FROM builds WHERE srcfs = ?");
    const id = (try select.one(i64, .{}, .{sqlite.Blob{ .data = &srcfs_bytes }})).?;
    return .{ .id = id, .cid = seg.cid };
}

/// buildCreated records a newly seen `want.build` job: its build row and, when
/// its parent is also a build, the build_subs edge between them.
fn buildCreated(self: *Self, info: sys.JobInfo, job: *sys.Job) !void {
    const io = job.system.io;
    const rw = job.system.store.rw();
    var arena = std.heap.ArenaAllocator.init(job.system.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    const task = try exec.task_marshaller.unwrapAnyValue(
        exec.want_exec.BuildTask,
        io,
        alloc,
        rw.ro(),
        info.task.input,
    );
    const build = try self.insertBuild(io, rw.ro(), rw.wo(), task.srcfs);

    const parent = job.parent orelse return;
    const parent_task = exec.task_marshaller.unwrapAnyValue(
        exec.want_exec.BuildTask,
        io,
        alloc,
        rw.ro(),
        parent.task.input,
    ) catch return;
    const super = try self.insertBuild(io, rw.ro(), rw.wo(), parent_task.srcfs);
    if (super.id == build.id) return;
    const insert = try self.prepared(&self.stmts.insert_build_sub, "INSERT OR IGNORE INTO build_subs(super, sub) VALUES (?, ?)");
    try insert.exec(.{}, .{ super.id, build.id });
}

/// buildDone records a finished `want.build` job's targets and per-target
/// outputs. Output.results is parallel to Output.targets: an ok result's FS is
/// indexed and linked to its build_targets slot. A system-error build (no
/// Output payload) records nothing here.
fn buildDone(self: *Self, io: std.Io, store: stores.RO, info: sys.JobInfo, job: *sys.Job) !void {
    const done = switch (info.state) {
        .done => |d| d,
        else => return,
    };
    const result = done.result catch return;
    const value = switch (result) {
        .ok => |ok| ok.value,
        .err => |val| val,
    };
    const rw = job.system.store.rw();
    var arena = std.heap.ArenaAllocator.init(job.system.alloc);
    defer arena.deinit();
    const out = try exec.task_marshaller.unwrapAnyValue(
        want.Output,
        io,
        arena.allocator(),
        store,
        value,
    );

    const build = try self.insertBuild(io, rw.ro(), rw.wo(), out.srcfs);
    _ = try self.insertWantfs(io, rw.ro(), rw.wo(), out.outfs);

    for (out.targets, 0..) |target, slot| {
        const insert_target = try self.prepared(&self.stmts.insert_build_target, "INSERT OR IGNORE INTO build_targets(build, slot, path) VALUES (?, ?, ?)");
        try insert_target.exec(.{}, .{ build.id, slot, target.defined_at.path });

        if (slot >= out.results.len) continue;
        switch (out.results[slot]) {
            .ok => |outfs| {
                const row = try self.insertWantfs(io, rw.ro(), rw.wo(), outfs);
                const outfs_bytes = cidBlob(row.cid);
                const insert_output = try self.prepared(&self.stmts.insert_build_target_output, "INSERT OR IGNORE INTO build_target_outputs(target_build, target_slot, outfs) VALUES (?, ?, ?)");
                try insert_output.exec(.{}, .{
                    build.id,
                    slot,
                    sqlite.Blob{ .data = &outfs_bytes },
                });
            },
            .err, .skipped => {},
        }
    }
}

/// jobLogsDone records every completed log stream of `job` in job_logs_done,
/// uncompressed (`compress = ""`). A job with no logs records nothing.
fn jobLogsDone(self: *Self, io: std.Io, job: *sys.Job) !void {
    const alloc = self.alloc;
    const names = job.logNames(alloc) catch return;
    defer {
        for (names) |name| alloc.free(name);
        alloc.free(names);
    }
    if (names.len == 0) return;

    const id = jobIDBlob(job.fqid);
    for (names) |name| {
        _ = job.flushLog(name);
        const reader = job.openLogReader(name) orelse continue;

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        var chunk: [16 * 1024]u8 = undefined;
        var offset: u64 = 0;
        while (true) {
            const got = reader.readPositional(io, &chunk, offset) catch break;
            if (got == 0) break;
            try buf.appendSlice(alloc, chunk[0..got]);
            offset += got;
        }

        const insert = try self.prepared(&self.stmts.insert_job_log, "INSERT OR REPLACE INTO job_logs_done(job, name, compress, data) VALUES (?, ?, ?, ?)");
        try insert.exec(.{}, .{
            sqlite.Blob{ .data = &id },
            name,
            "",
            sqlite.Blob{ .data = buf.items },
        });
    }
}

const Running = struct {
    running_at: std.Io.Timestamp,
    queued_acc: std.Io.Duration,
    queuing_since: ?std.Io.Timestamp,
};

const TimeParts = struct {
    sec: i64,
    ns: i64,
};

const JobState = @TypeOf(@as(sys.JobInfo, undefined).state);

fn spawnedAt(state: JobState) std.Io.Timestamp {
    return switch (state) {
        .spawned => |s| s.spawned_at,
        .running => |r| r.spawned_at,
        .done => |d| d.spawned_at,
    };
}

fn timeParts(nanoseconds: i96) TimeParts {
    return .{
        .sec = @intCast(@divFloor(nanoseconds, std.time.ns_per_s)),
        .ns = @intCast(@mod(nanoseconds, std.time.ns_per_s)),
    };
}

fn jobIDBlob(id: sys.FQJobID) [16]u8 {
    return @bitCast(id);
}

fn cidBlob(cid: stores.CID) [32]u8 {
    return @bitCast(cid);
}

fn putRaw(self: *Self, cid: stores.CID, type_cid: ?stores.CID, data: []const u8) !void {
    const cid_bytes = cidBlob(cid);
    var type_bytes: [32]u8 = undefined;
    const type_blob: ?sqlite.Blob = if (type_cid) |t| blk: {
        type_bytes = cidBlob(t);
        break :blk .{ .data = &type_bytes };
    } else null;
    const insert_mycelium = try self.prepared(
        &self.stmts.insert_mycelium,
        "INSERT OR IGNORE INTO mycelium_store(cid, data, type_cid) VALUES (?, ?, ?)",
    );
    try insert_mycelium.exec(.{}, .{
        sqlite.Blob{ .data = &cid_bytes },
        sqlite.Blob{ .data = data },
        type_blob,
    });
}

fn putStored(self: *Self, io: std.Io, store: stores.RO, cid: stores.CID, type_cid: ?stores.CID) !void {
    if (try self.hasValue(cid)) return;

    const alloc = self.alloc;
    const buf = try alloc.alloc(u8, stores.MAX_BLOB_SIZE);
    defer alloc.free(buf);
    const n = try store.get(io, cid, buf);
    try self.putRaw(cid, type_cid, buf[0..n]);
}

fn hasValue(self: *Self, cid: stores.CID) !bool {
    const cid_bytes = cidBlob(cid);
    const select_mycelium = try self.prepared(
        &self.stmts.select_mycelium,
        "SELECT 1 FROM mycelium_store WHERE cid = ?",
    );
    const row = try select_mycelium.one(i64, .{}, .{sqlite.Blob{ .data = &cid_bytes }});
    return row != null;
}

const Status = enum(u2) {
    spawned = 0,
    running = 1,
    done = 2,
};

fn statusOf(state: JobState) Status {
    return switch (state) {
        .spawned => .spawned,
        .running => .running,
        .done => .done,
    };
}

/// Reporter subscribes to sys.Monitor over a build's root job. It records each
/// observed lifecycle transition in an optional SQLite writer and optionally
/// prints each changed job id. Both outputs share this one Monitor. It mirrors
/// jsonout's first-sighting behavior: a job already running or done when first
/// observed is replayed through the transitions it has reached.
pub const Reporter = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    writer: ?*Writer,
    ids: ?std.Io.File,
    root: *sys.Job,
    seen: std.AutoHashMapUnmanaged(sys.FQJobID, Status) = .empty,
    monitor: ?*sys.Monitor = null,
    finished: std.atomic.Value(bool) = .init(false),
    failed: bool = false,

    pub fn start(
        alloc: std.mem.Allocator,
        io: std.Io,
        writer: ?*Writer,
        ids: ?std.Io.File,
        root: *sys.Job,
    ) !*Reporter {
        const self = try alloc.create(Reporter);
        errdefer alloc.destroy(self);
        self.* = .{
            .io = io,
            .alloc = alloc,
            .writer = writer,
            .ids = ids,
            .root = root,
        };

        const monitor = try alloc.create(sys.Monitor);
        errdefer alloc.destroy(monitor);
        monitor.* = sys.Monitor.init(io, std.heap.ArenaAllocator.init(alloc));
        errdefer monitor.deinit();
        try monitor.onChange(self, onMonitorChange);
        try monitor.addJob(root);
        self.monitor = monitor;
        return self;
    }

    pub fn finish(self: *Reporter) void {
        if (self.finished.swap(true, .acq_rel)) return;
        if (self.monitor) |monitor| monitor.deinit();
        self.sweep();
    }

    pub fn deinit(self: *Reporter) void {
        if (!self.finished.load(.acquire)) self.finish();
        if (self.monitor) |monitor| self.alloc.destroy(monitor);
        self.seen.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    fn onMonitorChange(userdata: *anyopaque, change: sys.Monitor.Change) void {
        const self: *Reporter = @ptrCast(@alignCast(userdata));
        sys.beginShield();
        defer sys.endShield();
        self.emitLive(change.job, change.info);
    }

    fn sweep(self: *Reporter) void {
        sys.beginShield();
        defer sys.endShield();

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        self.walkLive(arena.allocator(), self.root);
    }

    fn walkLive(self: *Reporter, alloc: std.mem.Allocator, job: *sys.Job) void {
        self.emitLive(job, job.info());
        const kids = childrenOf(alloc, job, self.io) catch return;
        for (kids) |child| self.walkLive(alloc, child);
    }

    fn emitLive(self: *Reporter, job: *sys.Job, info: sys.JobInfo) void {
        const current = statusOf(info.state);
        const last: ?Status = self.seen.get(info.fqid);
        if (last != null and last.? == current) return;

        self.writeID(info.fqid);
        if (last == null) {
            self.writeCreated(job, info);
            switch (info.state) {
                .spawned => {},
                .running => self.writeRunning(info),
                .done => |d| {
                    if (d.running_at.nanoseconds != 0) self.writeRunning(info);
                    self.writeDone(job, info);
                },
            }
        } else {
            switch (info.state) {
                .spawned => {},
                .running => self.writeRunning(info),
                .done => self.writeDone(job, info),
            }
        }
        self.seen.put(self.alloc, info.fqid, current) catch {};
    }

    fn writeID(self: *Reporter, id: sys.FQJobID) void {
        const file = self.ids orelse return;
        var buf: [64]u8 = undefined;
        var fw = std.Io.File.Writer.initStreaming(file, self.io, &buf);
        fw.interface.print("{x:0>16}-{x:0>16}\n", .{ id.created_at, id.random }) catch return;
        fw.interface.flush() catch {};
    }

    fn writeCreated(self: *Reporter, job: *sys.Job, info: sys.JobInfo) void {
        if (self.failed) return;
        const writer = self.writer orelse return;
        writer.jobCreated(info, job) catch |err| self.fail(err);
    }

    fn writeRunning(self: *Reporter, info: sys.JobInfo) void {
        if (self.failed) return;
        const writer = self.writer orelse return;
        writer.jobRunning(info) catch |err| self.fail(err);
    }

    fn writeDone(self: *Reporter, job: *sys.Job, info: sys.JobInfo) void {
        if (self.failed) return;
        const writer = self.writer orelse return;
        writer.jobDone(self.io, job.system.store.rw().ro(), info, job) catch |err| self.fail(err);
    }

    fn fail(self: *Reporter, err: anyerror) void {
        if (self.failed) return;
        self.failed = true;
        std.log.err("sqlite: cannot record build progress: {s}", .{@errorName(err)});
    }
};

fn childrenOf(alloc: std.mem.Allocator, job: *sys.Job, io: std.Io) ![]*sys.Job {
    job.children_lock.lockUncancelable(io);
    defer job.children_lock.unlock(io);
    const ch = job.children orelse return &.{};
    const n = ch.jobs.items.len;
    if (n == 0) return &.{};
    const kids = try alloc.alloc(*sys.Job, n);
    @memcpy(kids, ch.jobs.items);
    return kids;
}

test "lifecycle methods populate their tables" {
    var db = try open(std.testing.allocator, ":memory:");
    defer db.deinit();

    var out = try init(&db, std.testing.allocator);
    defer out.deinit();
    try out.initTables(std.testing.io);

    const io = std.testing.io;
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();

    const op = try myccanon.SmallString.init("test.op");
    const input = try myc.AnyValue.init(u32, io, store.wo(), 7);
    const task = sys.Task{ .op_name = op, .input = input };
    const parent_id = sys.FQJobID{ .created_at = 1, .random = 2 };
    const id = sys.FQJobID{ .created_at = 3, .random = 4 };
    const spawned_at = std.Io.Timestamp.fromNanoseconds(1 * std.time.ns_per_s);
    const running_at = std.Io.Timestamp.fromNanoseconds(2 * std.time.ns_per_s);
    const done_at = std.Io.Timestamp.fromNanoseconds(3 * std.time.ns_per_s);
    const queued_acc = std.Io.Duration.fromNanoseconds(250 * std.time.ns_per_ms);

    var parent_job: sys.Job = undefined;
    parent_job.fqid = parent_id;
    parent_job.limit = .{ .memory = 1 << 20, .cpu = 2_000_000, .timeout = 60 };
    parent_job.parent = null;
    parent_job.parent_handle = 0;
    try out.jobCreated(.{
        .task = task,
        .fqid = parent_id,
        .state = .{ .spawned = .{ .spawned_at = spawned_at } },
    }, &parent_job);

    var job: sys.Job = undefined;
    job.limit = .{ .memory = 1 << 20, .cpu = 2_000_000, .timeout = 60 };
    job.parent = &parent_job;
    job.parent_handle = 7;
    try out.begin();
    try out.jobCreated(.{
        .task = task,
        .fqid = id,
        .state = .{ .spawned = .{ .spawned_at = spawned_at } },
    }, &job);

    try out.jobRunning(.{
        .task = task,
        .fqid = id,
        .state = .{ .running = .{
            .spawned_at = spawned_at,
            .running_at = running_at,
            .queued_acc = queued_acc,
            .queuing_since = null,
        } },
    });

    const result_value = try myc.AnyValue.init(u32, io, store.wo(), 42);
    const done_result: anyerror!sys.Result = .{ .ok = .{ .value = result_value } };
    try out.jobDone(io, store.ro(), .{
        .task = task,
        .fqid = id,
        .state = .{ .done = .{
            .spawned_at = spawned_at,
            .running_at = running_at,
            .done_at = done_at,
            .queued_acc = queued_acc,
            .result = done_result,
        } },
    }, null);
    try out.commit();

    try std.testing.expectEqual(@as(?i64, 1), try db.one(i64, "SELECT count(*) FROM job_runs", .{}, .{}));
    try std.testing.expectEqual(@as(?i64, 1), try db.one(i64, "SELECT count(*) FROM job_results", .{}, .{}));
    try std.testing.expectEqual(@as(?i64, 1), try db.one(i64, "SELECT count(*) FROM jobs_jobs", .{}, .{}));
}

test "lifecycle writes join an explicit transaction and roll back" {
    var db = try open(std.testing.allocator, ":memory:");
    defer db.deinit();

    var out = try init(&db, std.testing.allocator);
    defer out.deinit();
    try out.initTables(std.testing.io);

    const op = try myccanon.SmallString.init("test.op");
    const input = try myc.AnyValue.init(u32, std.testing.io, stores.Null.wo(), 7);
    const task = sys.Task{ .op_name = op, .input = input };
    const id = sys.FQJobID{ .created_at = 1, .random = 2 };
    const spawned_at = std.Io.Timestamp.fromNanoseconds(1 * std.time.ns_per_s);
    const running_at = std.Io.Timestamp.fromNanoseconds(2 * std.time.ns_per_s);

    var job: sys.Job = undefined;
    job.fqid = id;
    job.limit = .{ .memory = 1 << 20, .cpu = 2_000_000, .timeout = 60 };
    job.parent = null;
    job.parent_handle = 0;
    const spawned_info = sys.JobInfo{
        .task = task,
        .fqid = id,
        .state = .{ .spawned = .{ .spawned_at = spawned_at } },
    };

    try out.begin();
    try out.jobCreated(spawned_info, &job);
    try out.jobRunning(.{
        .task = task,
        .fqid = id,
        .state = .{ .running = .{
            .spawned_at = spawned_at,
            .running_at = running_at,
            .queued_acc = .zero,
            .queuing_since = null,
        } },
    });
    out.rollback();

    try std.testing.expectEqual(@as(?i64, 0), try db.one(i64, "SELECT count(*) FROM jobs", .{}, .{}));
    try std.testing.expectEqual(@as(?i64, 0), try db.one(i64, "SELECT count(*) FROM job_runs", .{}, .{}));

    // Without an explicit transaction, each method owns and commits one.
    try out.jobCreated(spawned_info, &job);
    try std.testing.expectEqual(@as(?i64, 1), try db.one(i64, "SELECT count(*) FROM jobs", .{}, .{}));
}

test "initTables creates the export schema" {
    var db = try open(std.testing.allocator, ":memory:");
    defer db.deinit();

    var out = try init(&db, std.testing.allocator);
    defer out.deinit();
    try std.testing.expect(try out.isEmpty());
    try out.initTables(std.testing.io);
    try std.testing.expect(!try out.isEmpty());

    // Re-wrapping an already-initialized connection still enables foreign
    // keys, without touching its schema.
    try db.exec("PRAGMA foreign_keys = OFF", .{}, .{});
    _ = try init(&db, std.testing.allocator);
    const foreign_keys = (try db.one(i64, "PRAGMA foreign_keys", .{}, .{})).?;
    try std.testing.expectEqual(@as(i64, 1), foreign_keys);
}

test "insertWantfs indexes a segment's infos and extents" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var db = try open(alloc, ":memory:");
    defer db.deinit();
    var out = try init(&db, std.testing.allocator);
    defer out.deinit();
    try out.initTables(io);

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();
    const rw = system.store.rw();

    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.putFile(io, "b.txt", 0o100644, "world");
    try w.putFile(io, "dir/", 0o040000 | 0o755, "");
    try w.putFile(io, "dir/a.txt", 0o100644, "hello");
    const seg = try (try w.flush(io)).clone(alloc);
    defer seg.deinit(alloc);

    try out.begin();
    const row = try out.insertWantfs(io, rw.ro(), rw.wo(), seg);
    try out.commit();
    try std.testing.expect(row.id > 0);

    // One row each for the directory, two files; one extent per file.
    try std.testing.expectEqual(@as(?i64, 3), try db.one(i64, "SELECT count(*) FROM wantfs_infos", .{}, .{}));
    try std.testing.expectEqual(@as(?i64, 2), try db.one(i64, "SELECT count(*) FROM wantfs_exts", .{}, .{}));
    try std.testing.expectEqual(@as(?i64, 1), try db.one(i64, "SELECT count(*) FROM wantfs_segs", .{}, .{}));

    // Every extent's data is copied into the export's mycelium_store, and the
    // segment's own opaque-ref index too.
    const data_rows = try db.one(i64,
        \\SELECT count(*)
        \\FROM wantfs_exts JOIN mycelium_store ON wantfs_exts.cid = mycelium_store.cid
    , .{}, .{});
    try std.testing.expectEqual(@as(?i64, 2), data_rows);
    const seg_rows = try db.one(i64,
        \\SELECT count(*)
        \\FROM wantfs_segs JOIN mycelium_store ON wantfs_segs.cid = mycelium_store.cid
    , .{}, .{});
    try std.testing.expectEqual(@as(?i64, 1), seg_rows);

    // Indexing the same segment again is idempotent.
    try out.begin();
    const again = try out.insertWantfs(io, rw.ro(), rw.wo(), seg);
    try out.commit();
    try std.testing.expectEqual(row.id, again.id);
    try std.testing.expectEqual(@as(?i64, 1), try db.one(i64, "SELECT count(*) FROM wantfs_segs", .{}, .{}));
}

test "insertBuild records a build row and jobDone records logs" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var db = try open(alloc, ":memory:");
    defer db.deinit();
    var out = try init(&db, std.testing.allocator);
    defer out.deinit();
    try out.initTables(io);

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();
    const rw = system.store.rw();

    // A build row is keyed by its srcfs segment and is idempotent.
    const empty = blk: {
        var w = try wantfs.Writer.init(alloc, rw.wo());
        defer w.deinit();
        break :blk try (try w.flush(io)).clone(alloc);
    };
    defer empty.deinit(alloc);
    try out.begin();
    const build = try out.insertBuild(io, rw.ro(), rw.wo(), empty);
    const same = try out.insertBuild(io, rw.ro(), rw.wo(), empty);
    try out.commit();
    try std.testing.expectEqual(build.id, same.id);
    try std.testing.expectEqual(@as(?i64, 1), try db.one(i64, "SELECT count(*) FROM builds", .{}, .{}));

    // A real finished job's log streams are captured by jobDone.
    const op = try myccanon.SmallString.init("no.such.op");
    const input = try myc.AnyValue.init(u32, io, rw.wo(), 7);
    const spawned = try system.spawn(rw.ro(), .{ .op_name = op, .input = input });
    const job = spawned[1];
    _ = job.await() catch {};
    try job.openLog("stdout").file_writer.interface.writeAll("hello log\n");

    try out.begin();
    try out.jobCreated(job.info(), job);
    try out.jobDone(io, rw.ro(), job.info(), job);
    try out.commit();

    try std.testing.expectEqual(@as(?i64, 1), try db.one(i64, "SELECT count(*) FROM job_logs_done", .{}, .{}));
    const data = (try db.oneAlloc([]const u8, alloc, "SELECT data FROM job_logs_done WHERE name = 'stdout'", .{}, .{})).?;
    defer alloc.free(data);
    try std.testing.expectEqualStrings("hello log\n", data);
}
