const std = @import("std");
const spore = @import("root.zig");

test "parser table" {
    const allocator = std.testing.allocator;
    var parser = spore.Parser.init(std.heap.ArenaAllocator.init(allocator));
    defer parser.deinit();

    const ASTTag = spore.AST.Tag;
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
        .{ .source = "#Struct", .expected = .{ .root_count = 1 } },
        .{ .source = "#TaggedUnion", .expected = .{ .root_count = 1 } },
        .{ .source = "#macro", .expected = .{ .root_count = 1 } },
        .{ .source = "#add", .expected = .{ .root_count = 1 } },
        .{ .source = "#bogus", .expected = .{ .root_count = 1 } },
        .{ .source = "alpha 42 [1,2]", .expected = .{ .root_count = 3 } },
        .{ .source = "alpha\n\nbeta", .expected = .{ .root_count = 3 } },
        .{ .source = "alpha // note\nbeta", .expected = .{ .root_count = 3 } },

        .{ .source = "\"hello\"", .expected = .{ .string = "hello" } },
        .{ .source = "\"space ok\"", .expected = .{ .string = "space ok" } },
        .{ .source = "#", .expected = .{ .err = error.ExpectedSymbol } },
        .{ .source = "@00", .expected = .{ .err = error.InvalidCidLength } },
        .{ .source = "alpha.", .expected = .{ .err = error.InvalidSymbol } },

        .{ .source = "()", .expected = .{ .tag = .SExpr } },
        .{ .source = "\n\n", .expected = .{ .tag = .Newline } },
        .{ .source = "// note\n", .expected = .{ .tag = .Comment } },
        .{ .source = "{}", .expected = .{ .tag = .Tuple } },
        .{ .source = "{a, b}", .expected = .{ .tag = .Tuple } },
        .{ .source = "{a b}", .expected = .{ .tag = .Body } },
        .{ .source = "{x = 1 x}", .expected = .{ .tag = .Body } },
        .{ .source = "{key: value}", .expected = .{ .tag = .Table } },
        .{ .source = "[]", .expected = .{ .tag = .Array } },
        .{ .source = "\\(a: B32, b: B32) B32 {(bits.addB32 a b)}", .expected = .{ .tag = .Lambda } },
        .{ .source = "\\() Unit {}", .expected = .{ .tag = .Lambda } },
        .{ .source = "@0000000000000000000000000000000000000000000000000000000000000000", .expected = .{ .tag = .CID } },
        .{ .source = "42", .expected = .{ .tag = .Number } },
        .{ .source = "alpha.beta", .expected = .{ .tag = .QSymbol } },
        .{ .source = "alpha.beta.gamma", .expected = .{ .tag = .QSymbol } },
        .{ .source = "alpha..beta", .expected = .{ .err = error.InvalidQSymbol } },
        .{ .source = "alpha_1", .expected = .{ .tag = .Symbol } },
    };

    for (cases) |case| {
        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
        defer diags.deinit();
        const parsed = parser.parseStr(case.source, &diags);
        switch (case.expected) {
            .err => {
                // Recovery records the failure as a diagnostic rather than
                // aborting the whole parse, so parseStr still returns an AST.
                _ = try parsed;
                try std.testing.expect(diags.count() >= 1);
            },
            .root_count => |expected_count| {
                const ast = try parsed;

                const elems = switch (ast.parsed) {
                    .Body => |b| b,
                    else => return error.ExpectedBody,
                };
                try std.testing.expectEqual(expected_count, elems.len);
            },
            .tag => |expected_tag| {
                const ast = try parsed;

                const elems = switch (ast.parsed) {
                    .Body => |b| b,
                    else => return error.ExpectedBody,
                };
                try std.testing.expectEqual(@as(usize, 1), elems.len);
                const node = switch (elems[0]) {
                    .single => |n| n.*,
                    .assign => return error.ExpectedSingle,
                };
                try std.testing.expectEqual(expected_tag, std.meta.activeTag(node.parsed));
            },
            .string => |expected_string| {
                const ast = try parsed;

                const elems = switch (ast.parsed) {
                    .Body => |b| b,
                    else => return error.ExpectedBody,
                };

                try std.testing.expectEqual(@as(usize, 1), elems.len);
                const node = switch (elems[0]) {
                    .single => |n| n.*,
                    .assign => return error.ExpectedSingle,
                };
                switch (node.parsed) {
                    .String => |actual_string| try std.testing.expectEqualStrings(expected_string, actual_string),
                    else => return error.ExpectedString,
                }
            },
        }
    }
}

const Allocator = std.mem.Allocator;

fn parseCheckingErrors(allocator: Allocator, source: []const u8, want_errors: usize) !void {
    var parser = spore.Parser.init(std.heap.ArenaAllocator.init(allocator));
    defer parser.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();
    const parsed = parser.parseStr(source, &diags);
    _ = try parsed;
    try std.testing.expectEqual(want_errors, diags.count());
}

test "parser recovers multiple independent errors in one file" {
    const allocator = std.testing.allocator;
    try parseCheckingErrors(allocator, "#\n@00\nalpha.\n\"unterminated", 4);
}

test "parser recovers a bad value between two valid ones" {
    const allocator = std.testing.allocator;
    const source = "a @00 b";
    var parser = spore.Parser.init(std.heap.ArenaAllocator.init(allocator));
    defer parser.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();
    const ast = try parser.parseStr(source, &diags);

    try std.testing.expectEqual(@as(usize, 1), diags.count());
    try std.testing.expectEqualStrings("invalid cid: expected 64 hex digits", diags.items.items[0].msg);

    // Both valid siblings must still have been parsed.
    switch (ast.parsed) {
        .Body => |elems| {
            try std.testing.expectEqual(@as(usize, 2), elems.len);
            try std.testing.expectEqual(.Symbol, std.meta.activeTag(elems[0].single.parsed));
            try std.testing.expectEqual(.Symbol, std.meta.activeTag(elems[1].single.parsed));
        },
        else => return error.ExpectedBody,
    }
}

test "parser recovers inside a product" {
    const allocator = std.testing.allocator;
    const source = "{a, @0, b}";
    var parser = spore.Parser.init(std.heap.ArenaAllocator.init(allocator));
    defer parser.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();
    const ast = try parser.parseStr(source, &diags);

    try std.testing.expectEqual(@as(usize, 1), diags.count());
    switch (ast.parsed) {
        .Body => |elems| {
            // The bad `@0` is dropped, but `a` and `b` survive.
            try std.testing.expectEqual(@as(usize, 1), elems.len);
            const prod = elems[0].single;
            try std.testing.expectEqual(.Tuple, std.meta.activeTag(prod.parsed));
            try std.testing.expectEqual(@as(usize, 2), prod.parsed.Tuple.len);
        },
        else => return error.ExpectedBody,
    }
}

test "parser records a diagnostic for an unterminated string" {
    const allocator = std.testing.allocator;
    const source = "\"oops";
    var parser = spore.Parser.init(std.heap.ArenaAllocator.init(allocator));
    defer parser.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();
    _ = try parser.parseStr(source, &diags);

    try std.testing.expectEqual(@as(usize, 1), diags.count());
    try std.testing.expectEqualStrings("unterminated string", diags.items.items[0].msg);
    // The diagnostic's range covers the offending string.
    try std.testing.expect(diags.items.items[0].beg < diags.items.items[0].end);
}
