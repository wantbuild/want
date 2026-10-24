const std = @import("std");
const builtin = @import("builtin");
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

    /// fileName is the on-disk name of a blob: the low 128 bits of its CID as
    /// 32 lowercase hex digits. It runs on every store get/post/exists, so it
    /// encodes with vector bytes rather than the generic formatter.
    fn fileName(cid: stores.CID) [32]u8 {
        const v: u128 = @truncate(cid);
        const b: @Vector(16, u8) = @bitCast(v);
        // Most-significant byte first. On little-endian the u128's low byte is
        // element 0, so reverse; big-endian memory order is already MSB-first.
        const rev = if (comptime builtin.cpu.arch.endian() == .little)
            @shuffle(u8, b, undefined, reverse_mask)
        else
            b;
        const hi = hexChars((rev >> @as(@Vector(16, u3), @splat(4))) & @as(@Vector(16, u8), @splat(0x0f)));
        const lo = hexChars(rev & @as(@Vector(16, u8), @splat(0x0f)));
        return @bitCast(@shuffle(u8, hi, lo, interleave_mask));
    }

    inline fn hexChars(n: @Vector(16, u8)) @Vector(16, u8) {
        const gt9 = n > @as(@Vector(16, u8), @splat(9));
        const add = @select(u8, gt9, @as(@Vector(16, u8), @splat(39)), @as(@Vector(16, u8), @splat(0)));
        return n + @as(@Vector(16, u8), @splat('0')) + add;
    }

    const reverse_mask = blk: {
        var m: [16]i32 = undefined;
        for (0..16) |i| m[i] = @intCast(15 - i);
        break :blk m;
    };

    const interleave_mask = blk: {
        var m: [32]i32 = undefined;
        for (0..16) |j| {
            m[2 * j] = @intCast(j);
            m[2 * j + 1] = ~@as(i32, @intCast(j));
        }
        break :blk m;
    };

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

        // Enforce the read contract: a blob larger than `buf` is
        // error.ShortBuffer, not a silent truncation. The size probe is issued
        // alongside the read so the check adds no round trip.
        var stat_fut = std.Io.async(io, std.Io.File.stat, .{ file, io });
        const bufs: []const []u8 = &.{buf};
        var read_fut = std.Io.async(io, std.Io.File.readStreaming, .{ file, io, bufs });
        const st = stat_fut.await(io) catch |err| {
            // The read is already in flight into `buf`; cancellation (or any
            // stat failure) must reap it before returning or the future leaks
            // with a live io_uring read writing into a buffer the caller is
            // free to reuse, and the runtime has a task that never completes.
            _ = read_fut.cancel(io) catch {};
            return err;
        };
        // readStreaming signals end-of-stream with error.EndOfStream, including
        // on the first read of a zero-length blob. A blob that is present but
        // empty is a successful 0-byte read, not a miss: get's contract is to
        // return the byte count, and callers distinguish absence by
        // error.BlobNotFound (from the open above). Without this an empty blob
        // (an empty list's data, Bit's descriptor, a data-less prog) reads as
        // missing.
        const n = read_fut.await(io) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return err,
        };
        if (st.size > buf.len) return error.ShortBuffer;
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

test "fileName encodes the low 128 bits as 32 hex digits" {
    const cases = [_]struct { cid: stores.CID, want: []const u8 }{
        .{ .cid = 0, .want = "00000000000000000000000000000000" },
        .{ .cid = 0x00112233445566778899aabbccddeeff, .want = "00112233445566778899aabbccddeeff" },
        .{ .cid = std.math.maxInt(u256), .want = "ffffffffffffffffffffffffffffffff" },
        .{ .cid = 0xdeadbeefcafebabe_deadbeefcafebabe_1122334455667788, .want = "deadbeefcafebabe1122334455667788" },
    };
    for (cases) |c| {
        const got = FSStore.fileName(c.cid);
        try std.testing.expectEqualStrings(c.want, &got);
    }
}
