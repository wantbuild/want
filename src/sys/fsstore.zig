const std = @import("std");
const stores = @import("stores");

pub const FSStore = struct {
    dir: std.Io.Dir,
    alloc: std.mem.Allocator,
    /// known holds every blob this process has confirmed present in `dir`:
    /// posted, written, or stat'ed. It shortcuts `post`/`exists`, which
    /// otherwise `statFile` the blob on every call. A blob enters the set only
    /// after a successful post or a successful stat, so a truncated or absent
    /// file is never trusted. Content-addressed blobs are immutable, so an
    /// entry never goes stale while the process lives.
    known: std.AutoHashMapUnmanaged(stores.CID, void) = .{},
    /// lock guards `known`. It is held only for map operations, never across
    /// file I/O, so posts and exists checks do not serialize.
    lock: std.Io.Mutex = .init,

    pub fn init(alloc: std.mem.Allocator, dir: std.Io.Dir) FSStore {
        return .{ .dir = dir, .alloc = alloc };
    }

    pub fn deinit(self: *FSStore, io: std.Io) void {
        self.known.deinit(self.alloc);
        self.dir.close(io);
    }

    pub fn rw(self: *FSStore) stores.RW {
        return stores.RW{
            .ptr = self,
            .getFn = get,
            .postFn = post,
            .hashFn = hash,
            .existsFn = exists,
        };
    }

    fn fileName(cid: stores.CID) [32]u8 {
        const truncated: u128 = @truncate(cid);
        var buf: [33]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "{x:0>32}", .{truncated}) catch unreachable;
        var out: [32]u8 = undefined;
        @memcpy(&out, name);
        return out;
    }

    /// isKnown reports whether this process has confirmed `cid` present.
    fn isKnown(self: *FSStore, io: std.Io, cid: stores.CID) bool {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.known.contains(cid);
    }

    /// remember marks `cid` present. A duplicate insert is a no-op.
    fn remember(self: *FSStore, io: std.Io, cid: stores.CID) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.known.put(self.alloc, cid, {}) catch {};
    }

    fn get(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        const self: *FSStore = @ptrCast(@alignCast(ptr));
        // A zero-length request (e.g. an empty descriptor blob like Bit's)
        // cannot read anyway; readStreaming asserts on an empty read buffer.
        if (buf.len == 0) return 0;
        const name = fileName(cid);
        const file = self.dir.openFile(io, name[0..], .{}) catch |err| {
            if (err == error.FileNotFound) return stores.BlobNotFound;
            return err;
        };
        defer file.close(io);
        // readStreaming signals end-of-stream with error.EndOfStream, including
        // on the first read of a zero-length blob. A blob that is present but
        // empty is a successful 0-byte read, not a miss: get's contract is to
        // return the byte count, and callers distinguish absence by
        // error.BlobNotFound (from the open above). Without this an empty blob
        // (an empty list's data, Bit's descriptor, a data-less prog) reads as
        // missing.
        const n = file.readStreaming(io, &.{buf}) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return err,
        };
        self.remember(io, cid);
        return @intCast(n);
    }

    fn post(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const u8) anyerror!stores.CID {
        const self: *FSStore = @ptrCast(@alignCast(ptr));
        const cid = stores.hash(key, data);
        if (self.isKnown(io, cid)) return cid;
        const name = fileName(cid);

        // Blobs are content-addressed and immutable, so an already-present
        // blob of the expected size already holds exactly `data`; never
        // rewrite it. `writeFile` would truncate the destination first,
        // letting a concurrent reader observe a short or empty read of a blob
        // it depends on. A size mismatch means a stale truncated blob (e.g.
        // left by an interrupted writer), which the atomic write below heals.
        if (self.dir.statFile(io, name[0..], .{})) |st| {
            if (st.size == data.len) {
                self.remember(io, cid);
                return cid;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        // Create the blob out-of-place and atomically rename it, so a reader
        // sees either the previous complete blob or the new one, never a
        // partially-written file.
        var af = try self.dir.createFileAtomic(io, name[0..], .{ .replace = true });
        errdefer af.deinit(io);
        try af.file.writeStreamingAll(io, data);
        try af.replace(io);
        self.remember(io, cid);
        return cid;
    }

    fn exists(ptr: *anyopaque, io: std.Io, cids: []const stores.CID) anyerror!bool {
        const self: *FSStore = @ptrCast(@alignCast(ptr));
        for (cids) |cid| {
            if (self.isKnown(io, cid)) continue;
            const name = fileName(cid);
            _ = self.dir.statFile(io, name[0..], .{}) catch |err| {
                if (err == error.FileNotFound) return false;
                return err;
            };
            self.remember(io, cid);
        }
        return true;
    }

    fn hash(salt: stores.CID, data: []const u8) stores.CID {
        return stores.hash(salt, data);
    }
};
