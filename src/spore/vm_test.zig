const std = @import("std");
const spore = @import("root.zig");

test "vm eval table" {
    const allocator = std.testing.allocator;

    const Case = struct {
        source: []const u8,
        needs_port_env: bool = false,
        expected: union(enum) {
            string: []const u8,
            ref: [32]u8,
            list_len: usize,
            proc_cid_0: u8,
        },
    };

    const cases = [_]Case{
        .{ .source = "\"hello\"", .expected = .{ .string = "hello" } },
        .{ .source = "@0000000000000000000000000000000000000000000000000000000000000000", .expected = .{ .ref = [_]u8{0} ** 32 } },
        .{ .source = "[]", .expected = .{ .list_len = 0 } },
        .{ .source = "!eval", .expected = .{ .proc_cid_0 = 1 } },
        .{ .source = "(!proc! {x: String} String)", .expected = .{ .proc_cid_0 = 7 } },
        .{ .source = "(!interact p \"ping\")", .needs_port_env = true, .expected = .{ .string = "ping" } },
    };

    for (cases) |case| {
        var parser = spore.Parser.init(allocator);
        defer parser.deinit();

        var ast = try parser.compileStr(case.source);
        defer ast.deinit(allocator);

        const node = switch (ast.tag) {
            .SExpr => |nodes| blk: {
                try std.testing.expectEqual(@as(usize, 1), nodes.len);
                break :blk nodes[0];
            },
            else => return error.ExpectedSExpr,
        };

        var vm = spore.VM.init(allocator);
        defer vm.deinit();

        var env: spore.Scope = .{};
        defer env.deinit(allocator);
        var port_data: u8 = 0;

        if (case.needs_port_env) {
            try env.put(allocator, "p", .{ .Port = spore.portFromFunc(@ptrCast(&port_data), echoPort) });
        }

        const value = try vm.eval(env, case.source, node);

        switch (case.expected) {
            .string => |expected| switch (value) {
                .String => |actual| try std.testing.expectEqualStrings(expected, actual),
                else => return error.ExpectedString,
            },
            .ref => |expected| switch (value) {
                .Ref => |actual| try std.testing.expectEqualSlices(u8, expected[0..], actual.cid[0..]),
                else => return error.ExpectedRef,
            },
            .list_len => |expected| switch (value) {
                .List => |actual| try std.testing.expectEqual(expected, actual.len),
                else => return error.ExpectedList,
            },
            .proc_cid_0 => |expected| switch (value) {
                .Proc => |actual| try std.testing.expectEqual(expected, actual.cid[0]),
                else => return error.ExpectedProc,
            },
        }
    }
}

fn echoPort(data: *anyopaque, vm: *spore.VM, value: spore.Value) anyerror!spore.Value {
    _ = data;
    _ = vm;
    return value;
}

test "vm let table" {
    const allocator = std.testing.allocator;

    const Case = struct {
        map_source: []const u8,
        body_source: []const u8,
        expected: union(enum) {
            string: []const u8,
            err: anyerror,
        },
    };

    const cases = [_]Case{
        .{
            .map_source = "{x: \"hello\", y: \"world\"}",
            .body_source = "x",
            .expected = .{ .string = "hello" },
        },
        .{
            .map_source = "{\"bad\": \"value\"}",
            .body_source = "x",
            .expected = .{ .err = error.ExpectedSymbolKey },
        },
    };

    for (cases) |case| {
        var parser = spore.Parser.init(allocator);
        defer parser.deinit();

        var map_root = try parser.compileStr(case.map_source);
        defer map_root.deinit(allocator);
        const map_node = switch (map_root.tag) {
            .SExpr => |nodes| blk: {
                try std.testing.expectEqual(@as(usize, 1), nodes.len);
                break :blk nodes[0];
            },
            else => return error.ExpectedSExpr,
        };

        var body_root = try parser.compileStr(case.body_source);
        defer body_root.deinit(allocator);
        const body_node = switch (body_root.tag) {
            .SExpr => |nodes| blk: {
                try std.testing.expectEqual(@as(usize, 1), nodes.len);
                break :blk nodes[0];
            },
            else => return error.ExpectedSExpr,
        };

        const map_ast = switch (map_node.tag) {
            .Table => |table| table,
            else => return error.ExpectedMap,
        };

        var vm = spore.VM.init(allocator);
        defer vm.deinit();

        const result = vm.let(case.map_source, map_ast, body_node);
        switch (case.expected) {
            .err => |expected_err| try std.testing.expectError(expected_err, result),
            .string => |expected_string| {
                const value = try result;
                switch (value) {
                    .String => |actual| try std.testing.expectEqualStrings(expected_string, actual),
                    else => return error.ExpectedString,
                }
            },
        }
    }
}
