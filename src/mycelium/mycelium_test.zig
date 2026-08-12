const std = @import("std");
const mycelium = @import("mycelium.zig");
const stores = @import("stores");

const PackedPair = packed struct {
    a: u8,
    b: u16,
};

const Choice = union(enum(u2)) {
    small: u8,
    large: u16,
    pair: PackedPair,
};

test "post/load roundtrip" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    const wo = rw.wo();
    const ro = rw.ro();

    const cases = .{
        .{ .value = @as(u8, 42), .type = u8 },
        .{ .value = @as(u32, 12345), .type = u32 },
        .{ .value = @as(u64, 0xDEADBEEF_CAFEBABE), .type = u64 },
        .{ .value = @as(u256, 0xDEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE), .type = u256 },
        .{ .value = mycelium.Ref{ .cid = 0xABCD }, .type = mycelium.Ref },
    };

    inline for (cases) |case| {
        const ref = try mycelium.post(case.type, std.testing.io, wo, case.value);
        const loaded = try mycelium.load(case.type, std.testing.io, ro, ref);
        try std.testing.expectEqual(case.value, loaded);
    }
}

test "marshal/unmarshal roundtrip" {
    const helper = struct {
        fn testCase(comptime T: type, value: T) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const allocator = arena.allocator();

            var mem = stores.Mem.init(allocator);
            defer mem.deinit();
            const rw = mem.rw();
            const wo = rw.wo();
            const ro = rw.ro();

            const marshaled = try mycelium.marshal(T, std.testing.io, wo, value);
            try std.testing.expect(mycelium.is_value(marshaled));
            const unmarshaled = try mycelium.unmarshal(T, allocator, std.testing.io, ro, marshaled);
            try std.testing.expectEqualDeep(value, unmarshaled);
        }
    };

    try helper.testCase(u8, 0x7F);
    try helper.testCase(u16, 0xABCD);
    try helper.testCase(u13, 0x1234);
    try helper.testCase(u32, 0x01020304);
    try helper.testCase(u64, 0xDEADBEEF_CAFEBABE);
    try helper.testCase([4]u8, .{ 1, 2, 3, 4 });
    try helper.testCase([2]u16, .{ 0x1122, 0x3344 });
    try helper.testCase([2][2]u8, .{ .{ 10, 20 }, .{ 30, 40 } });
    try helper.testCase(PackedPair, .{ .a = 0xA1, .b = 0x2233 });
    try helper.testCase(Choice, .{ .small = 0x2A });
    try helper.testCase(Choice, .{ .large = 0xBEEF });
    try helper.testCase(Choice, .{ .pair = .{ .a = 0x44, .b = 0x7788 } });
    try helper.testCase([]const u8, "mycelium");
    try helper.testCase([]const u8, "");
    try helper.testCase([]const u8, "pointer+list");

    var ptr_input: u32 = 0xFACEB00C;
    try helper.testCase(*u32, &ptr_input);
}

test "is_type and typeOf for strings" {
    try std.testing.expect(mycelium.is_type([]const u8));
    try std.testing.expect(mycelium.is_type(mycelium.List));
    const ty = comptime mycelium.typeOf(@as([]const u8, "x"));
    _ = ty;
}
