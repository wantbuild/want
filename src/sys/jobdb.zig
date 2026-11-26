// JobDB stores Job metadata in named LMDB databases in the System's shared
// environment. A Job's scratch directory holds only logs and executor scratch;
// the task, the done record (which carries the result), and the child
// relations all live here.
//
// Schema:
//   jobs          FQJobID                -> JobODF
//   job_children  parent FQJobID || handle:u32 -> child FQJobID
//   job_roots     FQJobID                -> (empty)
//
// Keys are big-endian so LMDB's lexicographic order equals the order we want:
// jobs/roots iterate chronologically by (created_at, random), and a parent's
// children iterate in numeric handle order. Values are little-endian.
const std = @import("std");
const lmdb = @import("lmdb");
const myc = @import("mycelium");

const sys = @import("sys.zig");
const job = @import("job.zig");
const resource = @import("resource.zig");

const FQJobID = sys.FQJobID;
const Task = job.Task;
const DoneRecord = job.DoneRecord;
const Cost = resource.Cost;

/// JobODF is a Job's on-disk form. It has no magic or version: state
/// directories are cleared regularly, so a foreign or stale record is only
/// caught by its size. `state` discriminates the running/done union; the
/// done-only fields and the outcome are valid only when state == 1.
///
/// The outcome lives here exactly once, as the payload of that union. There is
/// no separate result table and no duplicate copy.
const JobODF = packed struct {
    /// state is 0 while the job is running (or only spawned) and 1 once it is
    /// done.
    state: u8,
    task: Task,
    budget_memory: u64,
    budget_cpu: u64,
    budget_max_duration: u64,
    spawned_at: i96,
    running_at: i96,
    done_at: i96,
    queued_acc: i96,
    /// kind is the outcome tag: 0 ok, 1 err, 2 sys_error.
    kind: u8,
    do_not_cache: bool,
    computed_by: FQJobID,
    value: myc.AnyValue,
    err_len: u8,
    /// The sys_error name bytes as one 63-byte integer: packed structs cannot
    /// hold array fields (same trick as the old done record).
    err_buf: u504,
};

/// JobRecord is the in-memory form of a Job's metadata: the task, its spawn
/// ceiling and time, and its done record (null while it is still running).
pub const JobRecord = struct {
    task: Task,
    budget: Cost,
    spawned_at: std.Io.Timestamp,
    done: ?DoneRecord,
};

/// ChildRef is one entry of a job's child relation: the handle the parent
/// addresses the child by, and the child's FQJobID.
pub const ChildRef = struct {
    handle: u32,
    child: FQJobID,
};

/// JobDB owns the named database handles and the JobODF codec.
pub const JobDB = struct {
    env: lmdb.Environment,
    jobs_dbi: lmdb.Database.DBI,
    children_dbi: lmdb.Database.DBI,
    roots_dbi: lmdb.Database.DBI,

    const jobs_db = "jobs";
    const children_db = "job_children";
    const roots_db = "job_roots";

    /// init opens (creating if needed) the three named databases and commits
    /// their handles into the environment, like the wantfs caches do.
    pub fn init(env: lmdb.Environment) !JobDB {
        return .{
            .env = env,
            .jobs_dbi = try openDB(env, jobs_db),
            .children_dbi = try openDB(env, children_db),
            .roots_dbi = try openDB(env, roots_db),
        };
    }

    /// deinit is a no-op: the environment is caller-owned and shared.
    pub fn deinit(self: *JobDB) void {
        _ = self;
    }

    fn openDB(env: lmdb.Environment, name: [*:0]const u8) !lmdb.Database.DBI {
        const txn = try lmdb.Transaction.init(env, .{ .mode = .ReadWrite });
        errdefer txn.abort();
        const db = try txn.database(name, .{ .create = true });
        // A failed commit already aborted the txn; aborting again would end
        // the shared write txn twice.
        try txn.commit();
        return db.dbi;
    }

    /// putJob upserts a job's record. It overwrites the row written at spawn
    /// with the done record once the job finishes.
    pub fn putJob(self: *JobDB, io: std.Io, id: FQJobID, rec: JobRecord) !void {
        _ = io;
        var odf = toODF(rec);
        const key = fqidKey(id);
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadWrite });
        {
            errdefer txn.abort();
            const db = lmdb.Database{ .txn = txn, .dbi = self.jobs_dbi };
            try db.set(&key, std.mem.asBytes(&odf));
        }
        try txn.commit();
    }

    /// getJob returns a job's record, or null when it is absent (or its value
    /// has the wrong size, which reads as absent).
    pub fn getJob(self: *JobDB, io: std.Io, id: FQJobID) !?JobRecord {
        _ = io;
        const key = fqidKey(id);
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
        defer txn.abort();
        const db = lmdb.Database{ .txn = txn, .dbi = self.jobs_dbi };
        const value = (try db.get(&key)) orelse return null;
        if (value.len != @sizeOf(JobODF)) return null;
        var odf: JobODF = undefined;
        @memcpy(std.mem.asBytes(&odf), value);
        return fromODF(odf);
    }

    /// putChild records that `child` is `parent`'s child under `handle`.
    pub fn putChild(self: *JobDB, io: std.Io, parent: FQJobID, handle: u32, child: FQJobID) !void {
        _ = io;
        var key: [20]u8 = undefined;
        const pkey = fqidKey(parent);
        @memcpy(key[0..16], &pkey);
        std.mem.writeInt(u32, key[16..20], handle, .big);
        const value = fqidKey(child);
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadWrite });
        {
            errdefer txn.abort();
            const db = lmdb.Database{ .txn = txn, .dbi = self.children_dbi };
            try db.set(&key, &value);
        }
        try txn.commit();
    }

    /// children returns a parent's children in handle order. A relation whose
    /// child row is missing is still returned; the caller skips it (see
    /// loadChild) so later handles keep their recorded values.
    pub fn children(self: *JobDB, io: std.Io, alloc: std.mem.Allocator, parent: FQJobID) ![]ChildRef {
        _ = io;
        const prefix = fqidKey(parent);
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
        defer txn.abort();
        const db = lmdb.Database{ .txn = txn, .dbi = self.children_dbi };
        var cursor = try db.cursor();
        defer cursor.deinit();

        var list = std.ArrayList(ChildRef).empty;
        defer list.deinit(alloc);

        _ = (try cursor.seek(&prefix)) orelse return list.toOwnedSlice(alloc);
        while (true) {
            const entry = try cursor.getCurrentEntry();
            if (entry.key.len != 20 or !std.mem.eql(u8, entry.key[0..16], &prefix)) break;
            const handle = std.mem.readInt(u32, entry.key[16..20], .big);
            try list.append(alloc, .{ .handle = handle, .child = readFqid(entry.value[0..16]) });
            _ = (try cursor.goToNext()) orelse break;
        }
        return list.toOwnedSlice(alloc);
    }

    /// addRoot records `id` as a root job, so listRoots can enumerate them
    /// without scanning the whole jobs table.
    pub fn addRoot(self: *JobDB, io: std.Io, id: FQJobID) !void {
        _ = io;
        const key = fqidKey(id);
        const empty: [0]u8 = .{};
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadWrite });
        {
            errdefer txn.abort();
            const db = lmdb.Database{ .txn = txn, .dbi = self.roots_dbi };
            try db.set(&key, &empty);
        }
        try txn.commit();
    }

    /// listRoots returns every recorded root job, in chronological order.
    pub fn listRoots(self: *JobDB, io: std.Io, alloc: std.mem.Allocator) ![]FQJobID {
        _ = io;
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
        defer txn.abort();
        const db = lmdb.Database{ .txn = txn, .dbi = self.roots_dbi };
        var cursor = try db.cursor();
        defer cursor.deinit();

        var list = std.ArrayList(FQJobID).empty;
        defer list.deinit(alloc);

        var key = (try cursor.goToFirst()) orelse return list.toOwnedSlice(alloc);
        while (true) {
            if (key.len != 16) break;
            try list.append(alloc, readFqid(key[0..16]));
            key = (try cursor.goToNext()) orelse break;
        }
        return list.toOwnedSlice(alloc);
    }

    /// forEachJob calls `func(ctx, id, rec)` for every job row in the jobs
    /// table, in (created_at, random) order. The record is decoded into
    /// caller-owned storage (no allocation).
    pub fn forEachJob(self: *JobDB, io: std.Io, ctx: anytype, comptime func: fn (@TypeOf(ctx), FQJobID, JobRecord) anyerror!void) !void {
        _ = io;
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
        defer txn.abort();
        const db = lmdb.Database{ .txn = txn, .dbi = self.jobs_dbi };
        var cursor = try db.cursor();
        defer cursor.deinit();

        var key = (try cursor.goToFirst()) orelse return;
        while (true) {
            const ent = try cursor.getCurrentEntry();
            if (ent.key.len == 16 and ent.value.len == @sizeOf(JobODF)) {
                var odf: JobODF = undefined;
                @memcpy(std.mem.asBytes(&odf), ent.value[0..@sizeOf(JobODF)]);
                try func(ctx, readFqid(ent.key[0..16]), fromODF(odf));
            }
            key = (try cursor.goToNext()) orelse break;
        }
    }

    /// deleteJobs removes the jobs table rows, the job_roots rows, and every
    /// job_children row that names one of `ids` as its parent or its child.
    /// The whole removal is one write transaction. The jobs' scratch/log
    /// directories are the caller's responsibility.
    pub fn deleteJobs(self: *JobDB, io: std.Io, alloc: std.mem.Allocator, ids: []const FQJobID) !void {
        _ = io;
        if (ids.len == 0) return;

        var set: std.AutoHashMapUnmanaged(FQJobID, void) = .{};
        defer set.deinit(alloc);
        try set.ensureTotalCapacity(alloc, @intCast(ids.len));
        for (ids) |id| set.putAssumeCapacity(id, {});

        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadWrite });
        {
            errdefer txn.abort();
            const jobs_table = lmdb.Database{ .txn = txn, .dbi = self.jobs_dbi };
            const roots_table = lmdb.Database{ .txn = txn, .dbi = self.roots_dbi };
            for (ids) |id| {
                const key = fqidKey(id);
                jobs_table.delete(&key) catch |err| switch (err) {
                    error.MDB_NOTFOUND => {},
                    else => return err,
                };
                roots_table.delete(&key) catch |err| switch (err) {
                    error.MDB_NOTFOUND => {},
                    else => return err,
                };
            }

            // A child row is keyed by parent||handle and valued by the child
            // id: drop it when either endpoint is being removed.
            const db = lmdb.Database{ .txn = txn, .dbi = self.children_dbi };
            var cursor = try db.cursor();
            defer cursor.deinit();
            var key = (try cursor.goToFirst()) orelse null;
            while (key != null) {
                const ent = try cursor.getCurrentEntry();
                var remove = ent.key.len == 20 and set.contains(readFqid(ent.key[0..16]));
                if (!remove and ent.value.len == 16) {
                    remove = set.contains(readFqid(ent.value[0..16]));
                }
                if (remove) try cursor.deleteCurrentKey();
                key = (try cursor.goToNext()) orelse null;
            }
        }
        // A failed commit already aborted the txn; aborting again would end
        // the shared write txn twice.
        try txn.commit();
    }
};

fn fqidKey(id: FQJobID) [16]u8 {
    var buf: [16]u8 = undefined;
    std.mem.writeInt(u64, buf[0..8], id.created_at, .big);
    std.mem.writeInt(u64, buf[8..16], id.random, .big);
    return buf;
}

fn readFqid(bytes: []const u8) FQJobID {
    return .{
        .created_at = std.mem.readInt(u64, bytes[0..8], .big),
        .random = std.mem.readInt(u64, bytes[8..16], .big),
    };
}

fn toODF(rec: JobRecord) JobODF {
    var odf: JobODF = .{
        .state = if (rec.done == null) 0 else 1,
        .task = rec.task,
        .budget_memory = rec.budget.memory,
        .budget_cpu = rec.budget.cpu,
        .budget_max_duration = rec.budget.timeout,
        .spawned_at = rec.spawned_at.nanoseconds,
        .running_at = 0,
        .done_at = 0,
        .queued_acc = 0,
        .kind = 0,
        .do_not_cache = false,
        .computed_by = .{ .created_at = 0, .random = 0 },
        .value = std.mem.zeroes(myc.AnyValue),
        .err_len = 0,
        .err_buf = 0,
    };
    const done = rec.done orelse return odf;
    odf.running_at = done.running_at.nanoseconds;
    odf.done_at = done.done_at.nanoseconds;
    odf.queued_acc = done.queued_acc.nanoseconds;
    switch (done.outcome) {
        .ok => |ok| {
            odf.kind = 0;
            odf.do_not_cache = ok.do_not_cache;
            odf.computed_by = ok.computed_by orelse .{ .created_at = 0, .random = 0 };
            odf.value = ok.value;
        },
        .err => |av| {
            odf.kind = 1;
            odf.value = av;
        },
        .sys_error => |s| {
            odf.kind = 2;
            odf.err_len = s.len;
            odf.err_buf = @bitCast(s.buf);
        },
    }
    return odf;
}

fn fromODF(odf: JobODF) JobRecord {
    const budget = Cost{
        .memory = odf.budget_memory,
        .cpu = odf.budget_cpu,
        .timeout = odf.budget_max_duration,
    };
    const spawned_at = std.Io.Timestamp.fromNanoseconds(odf.spawned_at);
    var rec = JobRecord{
        .task = odf.task,
        .budget = budget,
        .spawned_at = spawned_at,
        .done = null,
    };
    if (odf.state != 1) return rec;
    const outcome: DoneRecord.Outcome = switch (odf.kind) {
        0 => .{ .ok = .{
            .value = odf.value,
            .computed_by = if (odf.computed_by.created_at == 0 and odf.computed_by.random == 0) null else odf.computed_by,
            .do_not_cache = odf.do_not_cache,
        } },
        1 => .{ .err = odf.value },
        2 => .{ .sys_error = .{ .len = odf.err_len, .buf = @bitCast(odf.err_buf) } },
        else => .{ .sys_error = .{ .len = 0, .buf = @splat(0) } },
    };
    rec.done = .{
        .budget = budget,
        .spawned_at = spawned_at,
        .running_at = .fromNanoseconds(odf.running_at),
        .done_at = .fromNanoseconds(odf.done_at),
        .queued_acc = .fromNanoseconds(odf.queued_acc),
        .outcome = outcome,
    };
    return rec;
}

test "JobODF round-trips an in-flight record" {
    const task = Task{
        .op_name = try @import("myccanon").SmallString.init("mvm.identity"),
        .input = .{ .ref = .{ .cid = 1 }, ._type = .{ .ref = .{ .cid = 2 }, .type2 = .AnyValue } },
    };
    const rec = JobRecord{
        .task = task,
        .budget = .{ .memory = 10, .cpu = 20, .timeout = 30 },
        .spawned_at = .fromNanoseconds(1234),
        .done = null,
    };
    const got = fromODF(toODF(rec));
    try std.testing.expectEqual(@as(?DoneRecord, null), got.done);
    try std.testing.expectEqual(rec.budget.memory, got.budget.memory);
    try std.testing.expectEqual(rec.spawned_at.nanoseconds, got.spawned_at.nanoseconds);
    try std.testing.expectEqual(task.input.ref.cid, got.task.input.ref.cid);
}

test "JobODF round-trips each outcome kind" {
    const task = Task{
        .op_name = try @import("myccanon").SmallString.init("mvm.identity"),
        .input = .{ .ref = .{ .cid = 7 }, ._type = .{ .ref = .{ .cid = 8 }, .type2 = .AnyValue } },
    };
    const base = JobRecord{
        .task = task,
        .budget = .{ .memory = 1, .cpu = 2, .timeout = 3 },
        .spawned_at = .fromNanoseconds(100),
        .done = null,
    };

    var err_name = DoneRecord.Outcome.SysErrorName{ .len = 0, .buf = @splat(0) };
    const name = "Canceled";
    err_name.len = name.len;
    @memcpy(err_name.buf[0..name.len], name);

    const outcomes = [_]DoneRecord.Outcome{
        .{ .ok = .{ .value = task.input, .computed_by = .{ .created_at = 4, .random = 5 }, .do_not_cache = true } },
        .{ .err = task.input },
        .{ .sys_error = err_name },
    };
    for (outcomes) |outcome| {
        var rec = base;
        rec.done = .{
            .budget = base.budget,
            .spawned_at = base.spawned_at,
            .running_at = .fromNanoseconds(200),
            .done_at = .fromNanoseconds(300),
            .queued_acc = .fromNanoseconds(50),
            .outcome = outcome,
        };
        const got = fromODF(toODF(rec)).done.?;
        try std.testing.expectEqual(outcome, got.outcome);
        try std.testing.expectEqual(rec.done.?.running_at.nanoseconds, got.running_at.nanoseconds);
        try std.testing.expectEqual(rec.done.?.done_at.nanoseconds, got.done_at.nanoseconds);
        try std.testing.expectEqual(rec.done.?.queued_acc.nanoseconds, got.queued_acc.nanoseconds);
    }
}
