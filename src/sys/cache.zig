const std = @import("std");
const sys = @import("sys.zig");
const jobs = @import("job.zig");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const lmdb = @import("lmdb");

// Cache is a persistent, task-keyed cache backed by LMDB. It maps a Task to
// the product of the FQJobID that produced the entry and the successful
// result AnyValue. Only successful runs are cached; the Executor consults it
// for ops matched by shouldCache and stores their successful results.
pub const Cache = struct {
    env: lmdb.Environment,
    lock: std.Io.Mutex = .init,

    // Entry is the cached value: the FQJobID of the job that produced the
    // result, and the successful result itself.
    pub const Entry = struct {
        fqid: sys.FQJobID,
        result: myc.AnyValue,
    };

    pub fn init(env: lmdb.Environment) !Cache {
        return .{ .env = env };
    }

    pub fn deinit(self: *Cache) void {
        self.env.deinit();
    }

    // get returns the cached entry for `task`, or null if absent.
    pub fn get(self: *Cache, alloc: std.mem.Allocator, io: std.Io, task: jobs.Task) !?Entry {
        var t = task;
        const key = myc.asBytes(jobs.Task, &t);
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
        defer txn.abort();
        const value = (try txn.get(key)) orelse return null;
        return try deserialize(alloc, io, value);
    }

    /// contains reports whether `task` has a cache entry, without decoding
    /// the entry's value. It is the cheap probe `want prune` uses to keep the
    /// job records whose results the cache already preserves.
    pub fn contains(self: *Cache, io: std.Io, task: jobs.Task) !bool {
        _ = io;
        var t = task;
        const key = myc.asBytes(jobs.Task, &t);
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
        defer txn.abort();
        return (try txn.get(key)) != null;
    }

    /// Row is one decoded cache entry: the Task that keys it and the entry
    /// (producing job id plus result value) it holds. It is what the GC reads
    /// to root the store's reachability walk.
    pub const Row = struct { task: jobs.Task, entry: Entry };

    /// task_key_len is the on-disk key length of a Task: the packed byte size
    /// Mycelium uses (`@bitSizeOf` rounded up), not Zig's `@sizeOf`, which
    /// pads the struct to a larger byte count.
    const task_key_len = (@bitSizeOf(jobs.Task) + 7) / 8;

    /// purge removes every entry whose task op is rejected by `keep` and
    /// returns how many it removed. `keep` receives the op name (for example
    /// "download.file") and returns true when the entry must survive. Writes
    /// are serialized with `put`.
    pub fn purge(self: *Cache, io: std.Io, keep: *const fn (op: []const u8) bool) !usize {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);

        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadWrite });
        var removed: usize = 0;
        {
            errdefer txn.abort();
            const db = try txn.database(null, .{});
            var cursor = try db.cursor();
            defer cursor.deinit();
            var key = (try cursor.goToFirst()) orelse {
                try txn.commit();
                return 0;
            };
            while (true) {
                if (key.len == task_key_len) {
                    var task: jobs.Task = undefined;
                    @memcpy(std.mem.asBytes(&task)[0..task_key_len], key[0..task_key_len]);
                    const op_name = task.op_name;
                    if (!keep(op_name.str())) {
                        try cursor.deleteCurrentKey();
                        removed += 1;
                    }
                }
                key = (try cursor.goToNext()) orelse break;
            }
        }
        // A failed commit already aborted the txn; aborting again would end
        // the shared write txn twice.
        try txn.commit();
        return removed;
    }

    /// listRows returns every cache entry as a Row. The caller owns the slice
    /// and frees it with `alloc`.
    pub fn listRows(self: *Cache, io: std.Io, alloc: std.mem.Allocator) ![]Row {
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
        defer txn.abort();
        const db = try txn.database(null, .{});
        var cursor = try db.cursor();
        defer cursor.deinit();

        var out: std.ArrayList(Row) = .empty;
        errdefer out.deinit(alloc);
        var key = (try cursor.goToFirst()) orelse return out.toOwnedSlice(alloc);
        while (true) {
            if (key.len == task_key_len) {
                const raw = try cursor.getCurrentEntry();
                var task: jobs.Task = undefined;
                @memcpy(std.mem.asBytes(&task)[0..task_key_len], raw.key[0..task_key_len]);
                const entry = try deserialize(alloc, io, raw.value);
                try out.append(alloc, .{ .task = task, .entry = entry });
            }
            key = (try cursor.goToNext()) orelse break;
        }
        return out.toOwnedSlice(alloc);
    }

    // put stores the entry for `task`. Writes are serialized because LMDB
    // permits only one write transaction at a time.
    pub fn put(self: *Cache, io: std.Io, task: jobs.Task, fqid: sys.FQJobID, result: myc.AnyValue) !void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);

        var t = task;
        const key = myc.asBytes(jobs.Task, &t);
        var value_buf: [@sizeOf(zigcelium.typeOfMarshal(Entry))]u8 = undefined;
        const value = try serialize(io, .{ .fqid = fqid, .result = result }, &value_buf);

        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadWrite });
        {
            errdefer txn.abort();
            try txn.set(key, value);
        }
        // A failed commit already aborted the txn; aborting again would end
        // the shared write txn twice, freeing it while the environment still
        // points at it.
        try txn.commit();
    }

    // serialize marshals an Entry into its mycelium Product form and returns
    // the packed bytes. Entry's fields are stationary (FQJobID is a product of
    // two u64s, AnyValue is a ref+type), so marshal writes nothing to the
    // store and the Null store suffices.
    fn serialize(io: std.Io, entry: Entry, buf: []u8) ![]const u8 {
        const marshaled = try zigcelium.marshal(Entry, io, stores.Null.wo(), entry);
        const bytes = std.mem.asBytes(&marshaled);
        @memcpy(buf[0..bytes.len], bytes);
        return buf[0..bytes.len];
    }

    // deserialize unmarshals the packed Product bytes back into an Entry.
    // All fields are stationary, so unmarshal neither allocates nor reads the
    // store; a scratch Mem store satisfies the RO parameter.
    fn deserialize(alloc: std.mem.Allocator, io: std.Io, bytes: []const u8) !Entry {
        const MT = zigcelium.typeOfMarshal(Entry);
        if (bytes.len != @sizeOf(MT)) return error.InvalidCacheValue;
        var marshaled: MT = undefined;
        @memcpy(std.mem.asBytes(&marshaled), bytes);
        var mem = stores.Mem.init(alloc);
        defer mem.deinit();
        return zigcelium.unmarshal(Entry, alloc, io, mem.ro(), marshaled);
    }
};

// testCachePath builds the null-terminated absolute path of a "cache"
// subdirectory under `dir`, creating it first. `tmp.sub_path` is only the
// base64 name (not the full path), so the real path must be resolved.
fn testCachePath(io: std.Io, dir: std.Io.Dir, buf: []u8) ![*:0]const u8 {
    try dir.createDirPath(io, "cache");
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = try std.Io.Dir.realPath(dir, io, &real_buf);
    const real = real_buf[0..real_len];
    const path = try std.fmt.bufPrint(buf, "{s}/cache", .{real});
    buf[path.len] = 0;
    return @ptrCast(path.ptr);
}

test "put/get round-trips an entry" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try testCachePath(io, tmp.dir, &path_buf);

    const env = try lmdb.Environment.init(path, .{});
    var cache = try Cache.init(env);
    defer cache.deinit();

    const task = jobs.Task{
        .op_name = try myccanon.SmallString.init("get"),
        .input = .{ .ref = .{ .cid = 0x5678 }, ._type = .{ .ref = .{ .cid = 0x9abc }, .type2 = .AnyValue } },
    };
    const fqid = sys.FQJobID{ .created_at = 1, .random = 2 };
    const result = myc.AnyValue{ .ref = .{ .cid = 0xdead }, ._type = .{ .ref = .{ .cid = 0xbeef }, .type2 = .AnyValue } };

    try std.testing.expectEqual(@as(?Cache.Entry, null), try cache.get(std.testing.allocator, io, task));

    try cache.put(io, task, fqid, result);

    const got = (try cache.get(std.testing.allocator, io, task)).?;
    try std.testing.expectEqual(fqid, got.fqid);
    try std.testing.expectEqual(result, got.result);
}

test "get returns null for an absent task" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try testCachePath(io, tmp.dir, &path_buf);

    const env = try lmdb.Environment.init(path, .{});
    var cache = try Cache.init(env);
    defer cache.deinit();

    const task = jobs.Task{
        .op_name = try myccanon.SmallString.init(""),
        .input = .{ .ref = .{ .cid = 0x2 }, ._type = .{ .ref = .{ .cid = 0x3 }, .type2 = .AnyValue } },
    };
    try std.testing.expectEqual(@as(?Cache.Entry, null), try cache.get(std.testing.allocator, io, task));
}

test "entries persist across reopen" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try testCachePath(io, tmp.dir, &path_buf);

    const task = jobs.Task{
        .op_name = try myccanon.SmallString.init("a"),
        .input = .{ .ref = .{ .cid = 0xbbbb }, ._type = .{ .ref = .{ .cid = 0xcccc }, .type2 = .AnyValue } },
    };
    const fqid = sys.FQJobID{ .created_at = 42, .random = 43 };
    const result = myc.AnyValue{ .ref = .{ .cid = 0xdddd }, ._type = .{ .ref = .{ .cid = 0xeeee }, .type2 = .AnyValue } };

    {
        const env = try lmdb.Environment.init(path, .{});
        var cache = try Cache.init(env);
        defer cache.deinit();
        try cache.put(io, task, fqid, result);
    }

    {
        const env = try lmdb.Environment.init(path, .{});
        var cache = try Cache.init(env);
        defer cache.deinit();
        const got = (try cache.get(std.testing.allocator, io, task)).?;
        try std.testing.expectEqual(fqid, got.fqid);
        try std.testing.expectEqual(result, got.result);
    }
}
