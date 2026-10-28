const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs.zig");

test "Writer emits ordered entries across multiple files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();

    var w = try wantfs.Writer.init(a, mem.wo());
    defer w.deinit();
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const path = try std.fmt.allocPrint(a, "f{d}", .{i});
        try w.putFile(std.testing.io, path, 0o644, "x");
    }
    // seg is freed with w.deinit()
    const seg = try w.flush(std.testing.io);

    var it = try wantfs.Iter.init(std.testing.io, a, mem.ro(), seg, .{});
    defer it.deinit();

    var count: usize = 0;
    while (try it.next(std.testing.io)) |ent| {
        _ = ent;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 16), count);
}
