const std = @import("std");
const mycelium = @import("mycelium.zig");
const stores = @import("stores.zig");

test "post/load roundtrip" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    const wo = rw.asWO();
    const ro = rw.asRO();

    const cases = .{
        .{ .value = @as(u8, 42), .type = u8 },
        .{ .value = @as(u32, 12345), .type = u32 },
        .{ .value = @as(u64, 0xDEADBEEF_CAFEBABE), .type = u64 },
        .{ .value = @as(u256, 0xDEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE), .type = u256 },
        .{ .value = mycelium.Ref{ .cid = 0xABCD }, .type = mycelium.Ref },
    };

    inline for (cases) |case| {
        const ref = try mycelium.post(case.type, wo, case.value);
        const loaded = try mycelium.load(case.type, ro, ref);
        try std.testing.expectEqual(case.value, loaded);
    }
}