const std = @import("std");
const spore = @import("root.zig");

test "mycelium relations table" {
    const t_string: spore.Type = .String;
    const t_ref_string: spore.Type = .{ .Ref = .{ .element = &t_string } };
    const t_list_string: spore.Type = .{ .List = .{ .element = &t_string } };
    const t_product_ss_members = [_]spore.Type{ t_string, t_string };
    const t_product_ss: spore.Type = .{ .Product = t_product_ss_members[0..] };
    const t_sum_members = [_]spore.Type{ t_string, t_ref_string };
    const t_sum: spore.Type = .{ .Sum = t_sum_members[0..] };

    try std.testing.expect(spore.supersets(t_ref_string, t_ref_string));
    try std.testing.expect(!spore.supersets(t_ref_string, t_string));
    try std.testing.expect(spore.supersets(t_list_string, t_list_string));
    try std.testing.expect(spore.supersets(t_product_ss, t_product_ss));
    try std.testing.expect(spore.supersets(t_sum, t_string));
    try std.testing.expect(spore.supersets(t_sum, t_ref_string));

    const v_string: spore.Value = .{ .String = "hello" };
    const v_ref: spore.Value = .{ .Ref = .{ .cid = [_]u8{0} ** 32 } };
    var product_values = [_]spore.Value{ v_string, v_string };
    const v_product: spore.Value = .{ .Product = product_values[0..] };
    var list_values = [_]spore.Value{ v_string };
    const v_list: spore.Value = .{ .List = list_values[0..] };

    try std.testing.expect(spore.contains(t_string, v_string));
    try std.testing.expect(spore.contains(t_ref_string, v_ref));
    try std.testing.expect(spore.contains(t_product_ss, v_product));
    try std.testing.expect(spore.contains(t_list_string, v_list));
    try std.testing.expect(!spore.contains(t_string, v_ref));
}

test "mycelium port equality compares function and data" {
    var data_a: u8 = 1;
    var data_b: u8 = 1;

    const port_type: spore.PortType = .{ .req = &string_type, .resp = &string_type };

    const v1: spore.Value = .{ .Port = .{ .data = @ptrCast(&data_a), .func = testPortFuncA, .type = port_type } };
    const v2: spore.Value = .{ .Port = .{ .data = @ptrCast(&data_a), .func = testPortFuncA, .type = port_type } };
    const v3: spore.Value = .{ .Port = .{ .data = @ptrCast(&data_b), .func = testPortFuncA, .type = port_type } };
    const v4: spore.Value = .{ .Port = .{ .data = @ptrCast(&data_a), .func = testPortFuncB, .type = port_type } };

    try std.testing.expect(spore.equals(v1, v2));
    try std.testing.expect(!spore.equals(v1, v3));
    try std.testing.expect(!spore.equals(v1, v4));
}

const string_type: spore.Type = .String;

fn testPortFuncA(data: *anyopaque, vm: *anyopaque, value: spore.Value) anyerror!spore.Value {
    _ = data;
    _ = vm;
    return value;
}

fn testPortFuncB(data: *anyopaque, vm: *anyopaque, value: spore.Value) anyerror!spore.Value {
    _ = data;
    _ = vm;
    return value;
}
