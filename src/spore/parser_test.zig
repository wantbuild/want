const std = @import("std");
const ast = @import("ast.zig");
const astx = @import("compiler/astx.zig");
const parser = @import("parser.zig");
const Diagnostic = @import("diag.zig").Diagnostic;

const Allocator = std.mem.Allocator;

const Parsed = struct {
    buf: []const u8,
    nodes: std.ArrayList(ast.Node),
    diags: std.ArrayList(Diagnostic),

    fn deinit(self: *Parsed, gpa: Allocator) void {
        self.nodes.deinit(gpa);
        self.diags.deinit(gpa);
    }

    fn root(self: *const Parsed) ast.Node {
        return self.nodes.items[self.nodes.items.len - 1];
    }

    fn tree(self: *const Parsed) astx.Tree {
        return .{ .buf = self.buf, .nodes = self.nodes.items };
    }

    fn elements(self: *const Parsed, alloc: Allocator) ![]ast.Spore.Element {
        const t = self.tree();
        const body = t.spore(self.root());
        var out: std.ArrayList(ast.Spore.Element) = .empty;
        errdefer out.deinit(alloc);
        var it = astx.ElementIterator{ .tree = t, .spore = body };
        while (it.next()) |elem| try out.append(alloc, elem);
        return out.toOwnedSlice(alloc);
    }
};

fn parse(gpa: Allocator, source: []const u8) !Parsed {
    var parsed = Parsed{
        .buf = source,
        .nodes = .empty,
        .diags = .empty,
    };
    try parser.parse(gpa, source, &parsed.nodes, &parsed.diags);
    return parsed;
}

test "parser values" {
    const allocator = std.testing.allocator;

    const ASTTag = ast.Tag;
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
        .{ .source = "#Enum", .expected = .{ .root_count = 1 } },
        .{ .source = "#fnr", .expected = .{ .root_count = 1 } },
        .{ .source = "#macro", .expected = .{ .root_count = 1 } },
        .{ .source = "#add", .expected = .{ .root_count = 1 } },
        .{ .source = "#bogus", .expected = .{ .root_count = 1 } },
        .{ .source = "#=>", .expected = .{ .root_count = 1 } },
        .{ .source = "(#=> 1 f)", .expected = .{ .tag = .SExpr } },
        .{ .source = "alpha 42 [1,2]", .expected = .{ .root_count = 3 } },
        .{ .source = "alpha\n\nbeta", .expected = .{ .root_count = 3 } },
        .{ .source = "alpha // note\nbeta", .expected = .{ .root_count = 3 } },

        .{ .source = "\"hello\"", .expected = .{ .string = "hello" } },
        .{ .source = "\"space ok\"", .expected = .{ .string = "space ok" } },
        // Escape sequences stay raw in the AST; consumers decode them.
        .{ .source = "\"a\\nb\"", .expected = .{ .string = "a\\nb" } },
        .{ .source = "\"a\\\"b\"", .expected = .{ .string = "a\\\"b" } },
        .{ .source = "\"\\x41\"", .expected = .{ .string = "\\x41" } },
        // Backtick strings are raw: backslashes, quotes and newlines are
        // contents, not syntax.
        .{ .source = "`a\\nb`", .expected = .{ .string = "a\\nb" } },
        .{ .source = "`a\"b`", .expected = .{ .string = "a\"b" } },
        .{ .source = "`a\nb`", .expected = .{ .string = "a\nb" } },
        // An unknown escape is diagnosed, not a hard parse stop.
        .{ .source = "\"\\q\"", .expected = .{ .err = error.InvalidStringEscape } },
        .{ .source = "\"\\x1\"", .expected = .{ .err = error.InvalidStringEscape } },
        .{ .source = "`unterminated", .expected = .{ .err = error.UnterminatedString } },
        .{ .source = "#", .expected = .{ .err = error.ExpectedSymbol } },
        .{ .source = "@00", .expected = .{ .err = error.InvalidCidLength } },
        .{ .source = "alpha.", .expected = .{ .err = error.InvalidSymbol } },

        .{ .source = "()", .expected = .{ .tag = .SExpr } },
        .{ .source = "\n\n", .expected = .{ .tag = .Newline } },
        .{ .source = "// note\n", .expected = .{ .tag = .Comment } },
        .{ .source = "{}", .expected = .{ .tag = .Tuple } },
        .{ .source = "{a, b}", .expected = .{ .tag = .Tuple } },
        .{ .source = "{a b}", .expected = .{ .tag = .Spore } },
        .{ .source = "{x = 1 x}", .expected = .{ .tag = .Spore } },
        .{ .source = "{key: value}", .expected = .{ .tag = .Spore } },
        .{ .source = "a: b", .expected = .{ .tag = .ColonPair } },
        .{ .source = "a: b: c", .expected = .{ .tag = .ColonPair } },
        .{ .source = "{key => value}", .expected = .{ .tag = .LUT } },
        .{ .source = "{a => b, c => d}", .expected = .{ .tag = .LUT } },
        .{ .source = "{a => b,}", .expected = .{ .tag = .LUT } },
        // A `=>` inside a comment or a string's contents is opaque to the
        // kind scan, and a bare `=` is still an assignment.
        .{ .source = "{a // =>\nb}", .expected = .{ .tag = .Spore } },
        .{ .source = "{\"a=>b\"}", .expected = .{ .tag = .Spore } },
        .{ .source = "{`a=>b`}", .expected = .{ .tag = .Spore } },
        .{ .source = "{a => }", .expected = .{ .err = error.ExpectedSymbol } },
        // A `:` or `,` inside a comment is not pair/tuple syntax, and a
        // string's contents are opaque to the kind scan.
        .{ .source = "{a // x: y\nb}", .expected = .{ .tag = .Spore } },
        .{ .source = "{a // x, y\nb}", .expected = .{ .tag = .Spore } },
        .{ .source = "{\"a:b\"}", .expected = .{ .tag = .Spore } },
        .{ .source = "{`a, b`}", .expected = .{ .tag = .Spore } },
        .{ .source = "[]", .expected = .{ .tag = .Array } },
        .{ .source = "\\(a: B32, b: B32) B32 {(bits.addB32 a b)}", .expected = .{ .tag = .Lambda } },
        .{ .source = "\\() Unit {}", .expected = .{ .tag = .Lambda } },
        // A lambda body may be a bare single expression instead of a {}-block.
        .{ .source = "\\(x: B8) B8 x", .expected = .{ .tag = .Lambda } },
        .{ .source = "\\(_: Ctx) FS LATEST", .expected = .{ .tag = .Lambda } },
        .{ .source = "{\"want\", \\(_: Ctx) FS LATEST}", .expected = .{ .tag = .Tuple } },
        .{ .source = "@0000000000000000000000000000000000000000000000000000000000000000", .expected = .{ .tag = .CID } },
        .{ .source = "42", .expected = .{ .tag = .Number } },
        // Underscores are digit separators in numbers.
        .{ .source = "1_000_000", .expected = .{ .tag = .Number } },
        .{ .source = "1_000.25e1_0", .expected = .{ .tag = .Number } },
        // Binary, hexadecimal, and octal integers use the `0b`, `0x`, and
        // `0o` prefixes.
        .{ .source = "0b1010", .expected = .{ .tag = .Number } },
        .{ .source = "0B1010", .expected = .{ .tag = .Number } },
        .{ .source = "0x2A", .expected = .{ .tag = .Number } },
        .{ .source = "0X2a", .expected = .{ .tag = .Number } },
        .{ .source = "0o52", .expected = .{ .tag = .Number } },
        .{ .source = "0O52", .expected = .{ .tag = .Number } },
        .{ .source = "0xFF_FF", .expected = .{ .tag = .Number } },
        .{ .source = "-0x10", .expected = .{ .tag = .Number } },
        .{ .source = "alpha.beta", .expected = .{ .tag = .DotPair } },
        .{ .source = "alpha.beta.gamma", .expected = .{ .tag = .DotPair } },
        .{ .source = "alpha..beta", .expected = .{ .err = error.InvalidQSymbol } },
        .{ .source = "alpha_1", .expected = .{ .tag = .Symbol } },

        .{ .source = "'alpha", .expected = .{ .tag = .Quote } },
        .{ .source = "'(a b)", .expected = .{ .tag = .Quote } },
        .{ .source = "''x", .expected = .{ .tag = .Quote } },
        .{ .source = "'{x = 1 x}", .expected = .{ .tag = .Quote } },
        // `'` delimits tokens: `a'b` is the symbol `a` then the quote of `b`.
        .{ .source = "a'b", .expected = .{ .root_count = 2 } },
        .{ .source = "'", .expected = .{ .err = error.UnexpectedEnd } },
    };

    for (cases) |case| {
        var parsed = try parse(allocator, case.source);
        defer parsed.deinit(allocator);
        const elems = try parsed.elements(allocator);
        defer allocator.free(elems);

        switch (case.expected) {
            .err => {
                // Recovery records the failure as a diagnostic rather than
                // aborting the whole parse; the root is still produced.
                try std.testing.expect(parsed.diags.items.len >= 1);
            },
            .root_count => |expected_count| {
                try std.testing.expectEqual(expected_count, elems.len);
            },
            .tag => |expected_tag| {
                try std.testing.expectEqual(@as(usize, 1), elems.len);
                const node = switch (elems[0]) {
                    .loose => |n| n,
                    .bind => return error.ExpectedSingle,
                };
                try std.testing.expectEqual(expected_tag, node.tag);
            },
            .string => |expected_string| {
                try std.testing.expectEqual(@as(usize, 1), elems.len);
                const node = switch (elems[0]) {
                    .loose => |n| n,
                    .bind => return error.ExpectedSingle,
                };
                switch (node.asUnion(parsed.buf, parsed.nodes.items)) {
                    .String => |actual_string| try std.testing.expectEqualStrings(expected_string, actual_string),
                    else => return error.ExpectedString,
                }
            },
        }
    }
}

fn parseCheckingErrors(allocator: Allocator, source: []const u8, want_errors: usize) !void {
    var parsed = try parse(allocator, source);
    defer parsed.deinit(allocator);
    try std.testing.expectEqual(want_errors, parsed.diags.items.len);
}

test "backtick strings take their contents literally and are flagged" {
    const allocator = std.testing.allocator;
    var parsed = try parse(allocator, "`a\\nb` `a\nb` \"a\\nb\"");
    defer parsed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), parsed.diags.items.len);

    const elems = try parsed.elements(allocator);
    defer allocator.free(elems);
    try std.testing.expectEqual(@as(usize, 3), elems.len);

    const expected = [_]struct { want: []const u8, backticks: bool }{
        .{ .want = "a\\nb", .backticks = true },
        .{ .want = "a\nb", .backticks = true },
        .{ .want = "a\\nb", .backticks = false },
    };
    for (elems, expected) |elem, want| {
        const node = elem.loose;
        try std.testing.expectEqual(ast.Tag.String, node.tag);
        try std.testing.expectEqual(want.backticks, node.backticks);
        try std.testing.expectEqualStrings(want.want, node.asUnion(parsed.buf, parsed.nodes.items).String);
    }
}

test "quotes nest and wrap the following value" {
    const allocator = std.testing.allocator;
    var parsed = try parse(allocator, "''x '(a b) '42");
    defer parsed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), parsed.diags.items.len);

    const elems = try parsed.elements(allocator);
    defer allocator.free(elems);
    try std.testing.expectEqual(@as(usize, 3), elems.len);

    // ''x is Quote(Quote(Symbol x)).
    const outer = elems[0].loose.asUnion(parsed.buf, parsed.nodes.items).Quote;
    const inner = outer.body.asUnion(parsed.buf, parsed.nodes.items).Quote;
    try std.testing.expectEqual(ast.Tag.Symbol, inner.body.tag);

    // '(a b) is Quote(SExpr).
    const quoted = elems[1].loose.asUnion(parsed.buf, parsed.nodes.items).Quote;
    try std.testing.expectEqual(ast.Tag.SExpr, quoted.body.tag);

    // '42 is Quote(Number).
    const num = elems[2].loose.asUnion(parsed.buf, parsed.nodes.items).Quote;
    try std.testing.expectEqual(ast.Tag.Number, num.body.tag);
}

test "an invalid escape is diagnosed and leaves the string contents intact" {
    const allocator = std.testing.allocator;
    var parsed = try parse(allocator, "\"a\\qb\"");
    defer parsed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), parsed.diags.items.len);
    try std.testing.expectEqualStrings(
        "invalid escape sequence in a string; use \\n, \\t, \\r, \\0, \\\\, \\\", \\xHH, or a backtick string for literal bytes",
        parsed.diags.items[0].msg,
    );

    const elems = try parsed.elements(allocator);
    defer allocator.free(elems);
    try std.testing.expectEqual(@as(usize, 1), elems.len);
    const node = elems[0].loose;
    try std.testing.expectEqual(ast.Tag.String, node.tag);
    try std.testing.expect(!node.backticks);
    try std.testing.expectEqualStrings("a\\qb", node.asUnion(parsed.buf, parsed.nodes.items).String);
}

test "parser recovers multiple independent errors in one file" {
    const allocator = std.testing.allocator;
    try parseCheckingErrors(allocator, "#\n@00\nalpha.\n\"unterminated", 4);
}

test "parser recovers a bad value between two valid ones" {
    const allocator = std.testing.allocator;
    const source = "a @00 b";
    var parsed = try parse(allocator, source);
    defer parsed.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), parsed.diags.items.len);
    try std.testing.expectEqualStrings("invalid cid: expected 64 hex digits", parsed.diags.items[0].msg);

    // Both valid siblings must still have been parsed.
    const elems = try parsed.elements(allocator);
    defer allocator.free(elems);
    try std.testing.expectEqual(@as(usize, 2), elems.len);
    try std.testing.expectEqual(ast.Tag.Symbol, elems[0].loose.tag);
    try std.testing.expectEqual(ast.Tag.Symbol, elems[1].loose.tag);
}

test "parser recovers inside a product" {
    const allocator = std.testing.allocator;
    const source = "{a, @0, b}";
    var parsed = try parse(allocator, source);
    defer parsed.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), parsed.diags.items.len);
    const elems = try parsed.elements(allocator);
    defer allocator.free(elems);
    // The bad `@0` is dropped, but `a` and `b` survive.
    try std.testing.expectEqual(@as(usize, 1), elems.len);
    const prod_node = elems[0].loose;
    try std.testing.expectEqual(ast.Tag.Tuple, prod_node.tag);
    const prod = prod_node.asUnion(parsed.buf, parsed.nodes.items).Tuple;
    try std.testing.expectEqual(@as(usize, 2), prod.len);
}

test "parser records a diagnostic for an unterminated string" {
    const allocator = std.testing.allocator;
    const source = "\"oops";
    var parsed = try parse(allocator, source);
    defer parsed.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), parsed.diags.items.len);
    try std.testing.expectEqualStrings("unterminated string", parsed.diags.items[0].msg);
    // The diagnostic's range covers the offending string, with resolved
    // source positions.
    try std.testing.expect(parsed.diags.items[0].beg < parsed.diags.items[0].end);
    try std.testing.expectEqual(@as(u32, 1), parsed.diags.items[0].line_beg);
    try std.testing.expectEqual(@as(u32, 1), parsed.diags.items[0].col_beg);
    try std.testing.expectEqual(@as(u32, 1), parsed.diags.items[0].line_end);
    try std.testing.expectEqual(@as(u32, 6), parsed.diags.items[0].col_end);
}

test "parser keeps comments in nested bodies and pairs" {
    const allocator = std.testing.allocator;

    // A lambda body keeps its comment as a loose (layout) element, so the
    // printer can put it back where it was.
    var parsed = try parse(allocator, "x = \\(a: B32) B32 {\n    // note\n    (a)\n}");
    defer parsed.deinit(allocator);
    const elems = try parsed.elements(allocator);
    defer allocator.free(elems);
    try std.testing.expectEqual(@as(usize, 1), elems.len);
    const value = switch (elems[0]) {
        .bind => |b| b.value,
        .loose => return error.ExpectedBind,
    };
    const lambda = value.asUnion(parsed.buf, parsed.nodes.items).Lambda;
    const body = lambda.body.asUnion(parsed.buf, parsed.nodes.items).Spore;
    var it = astx.ElementIterator{ .tree = parsed.tree(), .spore = body };
    const first = it.next() orelse return error.ExpectedElement;
    try std.testing.expectEqual(ast.Tag.Comment, first.loose.tag);
    const second = it.next() orelse return error.ExpectedElement;
    try std.testing.expectEqual(ast.Tag.SExpr, second.loose.tag);
    try std.testing.expect(it.next() == null);

    // A colon pair decodes to a ColonPair node with its two value sides in
    // order.
    var parsed_pair = try parse(allocator, "x = a: 1");
    defer parsed_pair.deinit(allocator);
    const pair_elems = try parsed_pair.elements(allocator);
    defer allocator.free(pair_elems);
    const pair_value = switch (pair_elems[0]) {
        .bind => |b| b.value,
        .loose => return error.ExpectedBind,
    };
    const pair = pair_value.asUnion(parsed_pair.buf, parsed_pair.nodes.items).ColonPair;
    try std.testing.expectEqual(ast.Tag.Symbol, pair[0].tag);
    try std.testing.expectEqual(ast.Tag.Number, pair[1].tag);
}

test "colon pairs fold right and stay on one line" {
    const allocator = std.testing.allocator;
    var parsed = try parse(allocator, "a: b: c");
    defer parsed.deinit(allocator);
    const elems = try parsed.elements(allocator);
    defer allocator.free(elems);
    const root = switch (elems[0]) {
        .loose => |n| n,
        .bind => return error.ExpectedLoose,
    };
    const outer = root.asUnion(parsed.buf, parsed.nodes.items).ColonPair;
    try std.testing.expectEqual(ast.Tag.Symbol, outer[0].tag);
    const inner = outer[1].asUnion(parsed.buf, parsed.nodes.items).ColonPair;
    try std.testing.expectEqual(ast.Tag.Symbol, inner[0].tag);
    try std.testing.expectEqual(ast.Tag.Symbol, inner[1].tag);

    // A `:` starting the next line is not a pair separator; it is a stray
    // token and the parser records a diagnostic.
    var bad = try parse(allocator, "a\n: b");
    defer bad.deinit(allocator);
    try std.testing.expect(bad.diags.items.len >= 1);
}

test "parser decodes LUT cases" {
    const allocator = std.testing.allocator;
    var parsed = try parse(allocator, "x = {\n    // note\n    \"a\" => 1,\n    \"b\" => {2, 3},\n}");
    defer parsed.deinit(allocator);
    const elems = try parsed.elements(allocator);
    defer allocator.free(elems);

    const value = switch (elems[0]) {
        .bind => |b| b.value,
        .loose => return error.ExpectedBind,
    };
    const cases = value.asUnion(parsed.buf, parsed.nodes.items).LUT;
    try std.testing.expectEqual(@as(usize, 3), cases.len);
    // The first case is the comment layout row (both members the comment).
    try std.testing.expectEqual(ast.Tag.Comment, cases[0][0].tag);
    try std.testing.expectEqual(ast.Tag.Comment, cases[0][1].tag);
    try std.testing.expectEqual(ast.Tag.String, cases[1][0].tag);
    try std.testing.expectEqual(ast.Tag.Number, cases[1][1].tag);
    try std.testing.expectEqual(ast.Tag.String, cases[2][0].tag);
    try std.testing.expectEqual(ast.Tag.Tuple, cases[2][1].tag);
    // The trailing comma after the last case is recorded for the printer.
    try std.testing.expect(value.trailing_comma);
}

test "parser decodes a lookup table as a lambda body" {
    const allocator = std.testing.allocator;
    // A `{...}` after the return type is a LUT body when its top-level
    // separator is `=>` (a table-defined proc), not a Spore block.
    var parsed = try parse(allocator, ".and = \\(a: #Bit, b: #Bit) #Bit {\n    {0, 0} => 0,\n    _ => 1,\n}");
    defer parsed.deinit(allocator);
    const elems = try parsed.elements(allocator);
    defer allocator.free(elems);

    const value = switch (elems[0]) {
        .bind => |b| b.value,
        .loose => return error.ExpectedBind,
    };
    const lambda = value.asUnion(parsed.buf, parsed.nodes.items).Lambda;
    try std.testing.expectEqual(ast.Tag.LUT, lambda.body.tag);
    const cases = lambda.body.asUnion(parsed.buf, parsed.nodes.items).LUT;
    const kept = for (cases) |case| {
        if (case[0].tag != .Comment and case[0].tag != .Newline) break case;
    } else null;
    try std.testing.expect(kept != null);
    try std.testing.expectEqual(ast.Tag.Tuple, kept.?[0].tag);

    // A brace body with no `=>` stays a Spore block.
    var spore_body = try parse(allocator, ".f = \\(x: B8) B8 { x }");
    defer spore_body.deinit(allocator);
    const spore_elems = try spore_body.elements(allocator);
    defer allocator.free(spore_elems);
    const spore_value = switch (spore_elems[0]) {
        .bind => |b| b.value,
        .loose => return error.ExpectedBind,
    };
    const spore_lambda = spore_value.asUnion(spore_body.buf, spore_body.nodes.items).Lambda;
    try std.testing.expectEqual(ast.Tag.Spore, spore_lambda.body.tag);
}
