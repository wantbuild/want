const std = @import("std");
const spore = @import("root.zig");

test "parser table" {
    const allocator = std.testing.allocator;
    var parser = spore.Parser.init(allocator);
    defer parser.deinit();

    const ASTTag = spore.AST.Node;
    const Case = struct {
        source: []const u8,
        expected: union(enum) {
            root_count: usize,
            tag: ASTTag,
            string: []const u8,
            err: anyerror,
        },
    };

    const cases = [_]Case{
        .{ .source = "", .expected = .{ .root_count = 0 } },
        .{ .source = "#eval", .expected = .{ .root_count = 1 } },
        .{ .source = "alpha 42 [1,2]", .expected = .{ .root_count = 3 } },
        .{ .source = "alpha\n\nbeta", .expected = .{ .root_count = 3 } },
        .{ .source = "alpha // note\nbeta", .expected = .{ .root_count = 3 } },

        .{ .source = "\"hello\"", .expected = .{ .string = "hello" } },
        .{ .source = "\"space ok\"", .expected = .{ .string = "space ok" } },
        .{ .source = "#", .expected = .{ .err = error.ExpectedSymbol } },
        .{ .source = "@00", .expected = .{ .err = error.InvalidRefLength } },
        .{ .source = "alpha.", .expected = .{ .err = error.InvalidSymbol } },

        .{ .source = "()", .expected = .{ .tag = .SExpr } },
        .{ .source = "\n\n", .expected = .{ .tag = .Newline } },
        .{ .source = "// note\n", .expected = .{ .tag = .Comment } },
        .{ .source = "{}", .expected = .{ .tag = .Body } },
        .{ .source = "{a, b}", .expected = .{ .tag = .Product } },
        .{ .source = "{a b}", .expected = .{ .tag = .Body } },
        .{ .source = "{key: value}", .expected = .{ .tag = .Table } },
        .{ .source = "[]", .expected = .{ .tag = .Array } },
        .{ .source = "\\{a: B32, b: B32} B32 {(bits.addB32 a b)}", .expected = .{ .tag = .Lambda } },
        .{ .source = "\\{} Unit {}", .expected = .{ .tag = .Lambda } },
        .{ .source = "@0000000000000000000000000000000000000000000000000000000000000000", .expected = .{ .tag = .Ref } },
        .{ .source = "42", .expected = .{ .tag = .Number } },
        .{ .source = "alpha.beta", .expected = .{ .tag = .Symbol } },
        .{ .source = "alpha_1", .expected = .{ .tag = .Symbol } },
    };

    for (cases) |case| {
        const parsed = parser.parseStr(case.source);
        switch (case.expected) {
            .err => |expected_err| try std.testing.expectError(expected_err, parsed),
            .root_count => |expected_count| {
                var ast = try parsed;
                defer ast.deinit(allocator);

                switch (ast.parsed) {
                    .SExpr => |nodes| try std.testing.expectEqual(expected_count, nodes.len),
                    else => return error.ExpectedSExpr,
                }
            },
            .tag => |expected_tag| {
                var ast = try parsed;
                defer ast.deinit(allocator);

                const nodes = switch (ast.parsed) {
                    .SExpr => |n| n,
                    else => return error.ExpectedSExpr,
                };
                try std.testing.expectEqual(@as(usize, 1), nodes.len);
                try std.testing.expectEqual(expected_tag, std.meta.activeTag(nodes[0].parsed));
            },
            .string => |expected_string| {
                var ast = try parsed;
                defer ast.deinit(allocator);

                const nodes = switch (ast.parsed) {
                    .SExpr => |n| n,
                    else => return error.ExpectedSExpr,
                };

                try std.testing.expectEqual(@as(usize, 1), nodes.len);
                switch (nodes[0].parsed) {
                    .String => |actual_string| try std.testing.expectEqualStrings(expected_string, actual_string),
                    else => return error.ExpectedString,
                }
            },
        }
    }
}
