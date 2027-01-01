const std = @import("std");
const stores = @import("stores");
const values = @import("values.zig");
const Ctx = @import("ctx.zig").Ctx;

/// Counting wraps a store's write view so a test can observe how many posts
/// actually reach it.
const Counting = struct {
    inner: stores.WO,
    posts: usize = 0,

    fn wo(self: *Counting) stores.WO {
        return .{ .ptr = self, .postFn = post, .hashFn = stores.hash, .existsFn = exists };
    }

    fn post(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const []const u8) anyerror!stores.CID {
        const self: *Counting = @ptrCast(@alignCast(ptr));
        self.posts += 1;
        return self.inner.postv(io, key, data);
    }

    fn exists(ptr: *anyopaque, io: std.Io, cids: []const stores.CID, dst: *stores.BitSet) anyerror!void {
        const self: *Counting = @ptrCast(@alignCast(ptr));
        for (cids, 0..) |cid, i| {
            const one = [_]stores.CID{cid};
            dst.setValue(i, try self.inner.existsAll(io, &one));
        }
    }
};

test "Ctx.post memoizes repeated posts" {
    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();
    var counting = Counting{ .inner = mem.wo() };
    var ctx = Ctx.init(.{ .wo = counting.wo() }, std.testing.allocator);
    defer ctx.deinit();

    const a = try ctx.post(std.testing.io, 0, "hello mycelium");
    const b = try ctx.post(std.testing.io, 0, "hello mycelium");
    try std.testing.expectEqual(a, b);
    try std.testing.expectEqual(@as(usize, 1), counting.posts);

    // The same bytes under a different key are a different blob.
    _ = try ctx.post(std.testing.io, 1, "hello mycelium");
    try std.testing.expectEqual(@as(usize, 2), counting.posts);
}

test "Ctx.postT and loadT round-trip" {
    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();
    var ctx = Ctx.init(.{ .rw = mem.rw() }, std.testing.allocator);
    defer ctx.deinit();

    const ref = try ctx.postT(std.testing.io, u32, 0xdeadbeef);
    const v = try ctx.loadT(std.testing.io, u32, ref);
    try std.testing.expectEqual(@as(u32, 0xdeadbeef), v);
}

test "Ctx.pull syncs a referenced value into the trusted store" {
    var src = stores.Mem.init(std.testing.allocator);
    defer src.deinit();
    var dst = stores.Mem.init(std.testing.allocator);
    defer dst.deinit();
    var ctx = Ctx.init(.{ .rw = dst.rw() }, std.testing.allocator);
    defer ctx.deinit();

    const s = try values.String.init(std.testing.io, src.wo(), "sync me");
    try ctx.pull(std.testing.io, src.ro(), values.String, s);
    var cids = [_]stores.CID{s.ref.cid};
    try std.testing.expect(try dst.ro().existsAll(std.testing.io, &cids));
}
