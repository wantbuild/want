const std = @import("std");
const ast = @import("ast.zig");

pub const Parser = struct {
    const Self = @This();
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        _ = self;
    }

    pub fn parseStr(self: *Self, source: []const u8) !ast.AST {
        var index: usize = 0;
        return self.parseSExpr(source, &index);
    }

    fn parseSExpr(self: *Self, source: []const u8, index: *usize) !ast.AST {
        const start = index.*;
        var nodes = std.ArrayList(ast.AST).empty;
        defer nodes.deinit(self.allocator);
        errdefer deinitNodeSlice(self.allocator, nodes.items);

        while (index.* < source.len) {
            self.skipHorizontalWhitespace(source, index);
            const pos = index.*;
            if (self.parseNewline(source, index)) {
                try nodes.append(self.allocator, .{
                    .beg = @as(u32, @intCast(pos)),
                    .end = @as(u32, @intCast(index.*)),
                    .parsed = .Newline,
                });
                continue;
            }
            self.skipWhitespace(source, index);
            if (index.* >= source.len) break;
            // Comments are checked after whitespace so a blank line between a
            // comment and the next comment does not strand the parser on the
            // `//` (the comment itself consumes its trailing newline).
            if (self.parseComment(source, index)) |comment_text| {
                try nodes.append(self.allocator, .{
                    .beg = @as(u32, @intCast(pos)),
                    .end = @as(u32, @intCast(index.*)),
                    .parsed = .{ .Comment = comment_text },
                });
                continue;
            }

            const node = try self.parseValue(source, index);
            try nodes.append(self.allocator, node);
            self.skipHorizontalWhitespace(source, index);
            _ = self.consumeIf(source, index, ',');
        }

        const owned = try nodes.toOwnedSlice(self.allocator);
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .SExpr = owned },
        };
    }

    fn parseValue(self: *Self, source: []const u8, index: *usize) anyerror!ast.AST {
        self.skipWhitespace(source, index);
        if (index.* >= source.len) return error.UnexpectedEnd;

        const start = index.*;
        const ch = source[index.*];
        if (ch == '{') {
            // The three brace-delimited types are distinguished by their
            // top-level content: a `:` makes a Table, a `,` makes a Product
            // (tuple), and neither makes a Body.
            return switch (braceKind(source, index.*)) {
                .table => blk: {
                    const table = try self.parseTable(source, index);
                    break :blk .{
                        .beg = @as(u32, @intCast(start)),
                        .end = @as(u32, @intCast(index.*)),
                        .parsed = .{ .Table = table },
                    };
                },
                .product => self.parseProduct(source, index),
                .body => self.parseBody(source, index),
            };
        }

        if (ch == '(') return self.parseParenSExpr(source, index);

        if (ch == '[') return self.parseArray(source, index);
        if (ch == '"') {
            const string = try self.parseString(source, index);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .String = string },
            };
        }
        if (ch == '@') {
            const ref = try self.parseRef(source, index);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Ref = ref },
            };
        }
        if (ch == '#') {
            const prim = try self.parsePrim(source, index);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Prim = prim },
            };
        }
        if (ch == '\\') {
            const lambda = try self.parseLambda(source, index);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Lambda = lambda },
            };
        }
        if (self.isNumberStart(source, index.*)) {
            const number = try self.parseNumber(source, index);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Number = number },
            };
        }
        const symbol = try self.parseSymbol(source, index);
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .Symbol = symbol },
        };
    }

    fn parseParenSExpr(self: *Self, source: []const u8, index: *usize) !ast.AST {
        const start = index.*;
        try self.expectChar(source, index, '(');

        var nodes = std.ArrayList(ast.AST).empty;
        defer nodes.deinit(self.allocator);
        errdefer deinitNodeSlice(self.allocator, nodes.items);

        self.skipHorizontalWhitespace(source, index);
        if (self.consumeIf(source, index, ')')) {
            const empty = try self.allocator.alloc(ast.AST, 0);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .SExpr = empty },
            };
        }

        while (true) {
            self.skipHorizontalWhitespace(source, index);
            const pos = index.*;
            if (self.parseNewline(source, index)) {
                try nodes.append(self.allocator, .{
                    .beg = @as(u32, @intCast(pos)),
                    .end = @as(u32, @intCast(index.*)),
                    .parsed = .Newline,
                });
                continue;
            }
            self.skipWhitespace(source, index);
            if (self.consumeIf(source, index, ')')) break;
            if (self.parseComment(source, index)) |comment_text| {
                try nodes.append(self.allocator, .{
                    .beg = @as(u32, @intCast(pos)),
                    .end = @as(u32, @intCast(index.*)),
                    .parsed = .{ .Comment = comment_text },
                });
                continue;
            }

            const value = try self.parseValue(source, index);
            try nodes.append(self.allocator, value);
            self.skipHorizontalWhitespace(source, index);

            if (self.consumeIf(source, index, ',')) {
                self.skipHorizontalWhitespace(source, index);
                if (self.consumeIf(source, index, ')')) break;
                continue;
            }

            if (self.consumeIf(source, index, ')')) break;
        }

        const owned = try nodes.toOwnedSlice(self.allocator);
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .SExpr = owned },
        };
    }

    fn parseProduct(self: *Self, source: []const u8, index: *usize) !ast.AST {
        const start = index.*;
        try self.expectChar(source, index, '{');

        var nodes = std.ArrayList(ast.AST).empty;
        defer nodes.deinit(self.allocator);
        errdefer deinitNodeSlice(self.allocator, nodes.items);

        self.skipWhitespace(source, index);
        if (self.consumeIf(source, index, '}')) {
            const empty = try self.allocator.alloc(ast.AST, 0);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Product = empty },
            };
        }

        while (true) {
            const value = try self.parseValue(source, index);
            try nodes.append(self.allocator, value);
            self.skipWhitespace(source, index);

            if (self.consumeIf(source, index, ',')) {
                self.skipWhitespace(source, index);
                if (self.consumeIf(source, index, '}')) break;
                continue;
            }

            if (self.consumeIf(source, index, '}')) break;
        }

        const owned = try nodes.toOwnedSlice(self.allocator);
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .Product = owned },
        };
    }

    /// parseBody parses a `{expr...}` Body node: a sequence of expressions
    /// separated only by whitespace. Unlike a Product (tuple), a Body has no
    /// commas.
    fn parseBody(self: *Self, source: []const u8, index: *usize) !ast.AST {
        const start = index.*;
        try self.expectChar(source, index, '{');

        var nodes = std.ArrayList(ast.AST).empty;
        defer nodes.deinit(self.allocator);
        errdefer deinitNodeSlice(self.allocator, nodes.items);

        self.skipWhitespace(source, index);
        if (self.consumeIf(source, index, '}')) {
            const empty = try self.allocator.alloc(ast.AST, 0);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Body = empty },
            };
        }

        while (true) {
            const value = try self.parseValue(source, index);
            try nodes.append(self.allocator, value);
            self.skipWhitespace(source, index);

            // A Body has no commas; a top-level comma would make it a Product.
            if (self.consumeIf(source, index, ',')) return error.UnexpectedCommaInBody;

            if (self.consumeIf(source, index, '}')) break;
        }

        const owned = try nodes.toOwnedSlice(self.allocator);
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .Body = owned },
        };
    }

    fn parseArray(self: *Self, source: []const u8, index: *usize) !ast.AST {
        const start = index.*;
        try self.expectChar(source, index, '[');

        var nodes = std.ArrayList(ast.AST).empty;
        defer nodes.deinit(self.allocator);
        errdefer deinitNodeSlice(self.allocator, nodes.items);

        self.skipWhitespace(source, index);
        if (self.consumeIf(source, index, ']')) {
            const empty = try self.allocator.alloc(ast.AST, 0);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Array = empty },
            };
        }

        while (true) {
            const value = try self.parseValue(source, index);
            try nodes.append(self.allocator, value);
            self.skipWhitespace(source, index);

            if (self.consumeIf(source, index, ',')) {
                self.skipWhitespace(source, index);
                if (self.consumeIf(source, index, ']')) break;
                continue;
            }

            if (self.consumeIf(source, index, ']')) break;
        }

        const owned = try nodes.toOwnedSlice(self.allocator);
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .Array = owned },
        };
    }

    fn parseTable(self: *Self, source: []const u8, index: *usize) anyerror![]ast.AST.Pair {
        try self.expectChar(source, index, '{');

        var entries = std.ArrayList(ast.AST.Pair).empty;
        defer entries.deinit(self.allocator);
        errdefer deinitPairSlice(self.allocator, entries.items);

        self.skipWhitespace(source, index);
        if (self.consumeIf(source, index, '}')) {
            return try self.allocator.alloc(ast.AST.Pair, 0);
        }

        while (true) {
            const key = try self.parseValue(source, index);
            self.skipWhitespace(source, index);
            try self.expectChar(source, index, ':');
            self.skipWhitespace(source, index);

            const value = try self.parseValue(source, index);
            try entries.append(self.allocator, .{
                .left = key,
                .right = value,
            });
            self.skipWhitespace(source, index);

            if (self.consumeIf(source, index, ',')) {
                self.skipWhitespace(source, index);
                if (self.consumeIf(source, index, '}')) break;
                continue;
            }

            if (self.consumeIf(source, index, '}')) break;
        }

        const owned = try entries.toOwnedSlice(self.allocator);
        return owned;
    }

    fn parseSymbol(self: *Self, source: []const u8, index: *usize) ![]const u8 {
        _ = self;
        return try consumeSymbol(source, index);
    }

    fn parsePrim(self: *Self, source: []const u8, index: *usize) !ast.AST.Prim {
        _ = self;
        if (index.* >= source.len or source[index.*] != '#') return error.ExpectedPrim;
        index.* += 1;

        if (index.* >= source.len or !isSymbolStart(source[index.*])) return error.ExpectedSymbol;
        const prim_start = index.*;
        index.* += 1;
        while (index.* < source.len and isSymbolContinue(source[index.*])) {
            index.* += 1;
        }

        if (index.* < source.len and !isDelimiter(source[index.*])) {
            return error.InvalidSymbol;
        }

        const prim_symbol = source[prim_start..index.*];
        return ast.AST.primFromName(prim_symbol) orelse error.UnknownPrim;
    }

    /// parseLambda reads a `\` token followed by three nodes: the arguments
    /// table, the return type expression, and the body Body. The arguments
    /// are forced to a Table and the body to a Body, so an empty `{}`
    /// arguments list still parses as a table.
    fn parseLambda(self: *Self, source: []const u8, index: *usize) !ast.AST.Lambda {
        if (index.* >= source.len or source[index.*] != '\\') return error.ExpectedLambda;
        index.* += 1;

        self.skipWhitespace(source, index);
        const args = try self.parseLambdaArgs(source, index);

        self.skipWhitespace(source, index);
        const ret = try self.parseValue(source, index);

        self.skipWhitespace(source, index);
        const body = try self.parseBody(source, index);

        const children = try self.allocator.alloc(ast.AST, 3);
        children[0] = args;
        children[1] = ret;
        children[2] = body;
        return children;
    }

    /// parseLambdaArgs parses the arguments table of a Lambda, always as a
    /// Table node (even when empty, where `{}` would otherwise parse as an
    /// empty Product).
    fn parseLambdaArgs(self: *Self, source: []const u8, index: *usize) !ast.AST {
        const start = index.*;
        const pairs = try self.parseTable(source, index);
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .Table = pairs },
        };
    }

    fn parseString(self: *Self, source: []const u8, index: *usize) ![]const u8 {
        _ = self;
        const start = index.*;
        try expectQuotedString(source, index);

        return source[start + 1 .. index.* - 1];
    }

    fn parseRef(self: *Self, source: []const u8, index: *usize) !ast.AST.Ref {
        _ = self;
        if (index.* >= source.len or source[index.*] != '@') return error.ExpectedRef;
        index.* += 1;

        const hex_start = index.*;
        while (index.* < source.len and isHex(source[index.*])) {
            index.* += 1;
        }

        const hex = source[hex_start..index.*];
        if (hex.len != 64) return error.InvalidRefLength;
        if (index.* < source.len and !isDelimiter(source[index.*])) {
            return error.InvalidRef;
        }

        var cid: [32]u8 = undefined;
        var out_i: usize = 0;
        while (out_i < cid.len) : (out_i += 1) {
            const hi = hexNibble(hex[out_i * 2]) orelse return error.InvalidRef;
            const lo = hexNibble(hex[out_i * 2 + 1]) orelse return error.InvalidRef;
            cid[out_i] = (hi << 4) | lo;
        }

        return .{ .cid = cid };
    }

    fn parseNumber(self: *Self, source: []const u8, index: *usize) ![]const u8 {
        _ = self;
        const start = index.*;
        try consumeNumber(source, index);
        return source[start..index.*];
    }

    fn skipWhitespace(self: *Self, source: []const u8, index: *usize) void {
        _ = self;
        while (index.* < source.len) {
            switch (source[index.*]) {
                ' ', '\t', '\n', '\r' => index.* += 1,
                else => return,
            }
        }
    }

    fn skipHorizontalWhitespace(self: *Self, source: []const u8, index: *usize) void {
        _ = self;
        while (index.* < source.len) {
            switch (source[index.*]) {
                ' ', '\t', '\r' => index.* += 1,
                else => return,
            }
        }
    }

    fn parseNewline(self: *Self, source: []const u8, index: *usize) bool {
        _ = self;
        if (index.* + 1 >= source.len) return false;
        if (source[index.*] != '\n' or source[index.* + 1] != '\n') return false;

        while (index.* < source.len and source[index.*] == '\n') {
            index.* += 1;
        }

        return true;
    }

    fn parseComment(self: *Self, source: []const u8, index: *usize) ?[]const u8 {
        _ = self;
        if (index.* + 1 >= source.len) return null;
        if (source[index.*] != '/' or source[index.* + 1] != '/') return null;

        const start = index.*;
        index.* += 2;
        while (index.* < source.len and source[index.*] != '\n') {
            index.* += 1;
        }
        if (index.* < source.len and source[index.*] == '\n') {
            index.* += 1;
        }

        return source[start..index.*];
    }

    fn consumeIf(self: *Self, source: []const u8, index: *usize, ch: u8) bool {
        _ = self;
        if (index.* >= source.len) return false;
        if (source[index.*] != ch) return false;
        index.* += 1;
        return true;
    }

    fn expectChar(self: *Self, source: []const u8, index: *usize, ch: u8) !void {
        _ = self;
        if (index.* >= source.len) return error.UnexpectedEnd;
        if (source[index.*] != ch) return error.UnexpectedToken;
        index.* += 1;
    }

    fn isNumberStart(self: *Self, source: []const u8, index: usize) bool {
        _ = self;
        if (index >= source.len) return false;
        const ch = source[index];
        if (std.ascii.isDigit(ch)) return true;
        if (ch == '-' or ch == '+') {
            return index + 1 < source.len and std.ascii.isDigit(source[index + 1]);
        }
        return false;
    }
};

fn deinitNodeSlice(allocator: std.mem.Allocator, nodes: []ast.AST) void {
    for (nodes) |*node| {
        node.deinit(allocator);
    }
}

fn deinitPairSlice(allocator: std.mem.Allocator, pairs: []ast.AST.Pair) void {
    for (pairs) |*pair| {
        pair.left.deinit(allocator);
        pair.right.deinit(allocator);
    }
}

/// braceKind classifies a `{`-delimited literal by its top-level content: a
/// `:` at depth 0 makes a Table, a `,` at depth 0 makes a Product (tuple),
/// and neither makes a Body.
const BraceKind = enum { table, product, body };

fn braceKind(source: []const u8, brace_index: usize) BraceKind {
    var i = brace_index + 1;
    var depth: usize = 0;
    var in_string = false;

    while (i < source.len) : (i += 1) {
        const ch = source[i];

        if (in_string) {
            if (ch == '\\') {
                if (i + 1 < source.len) {
                    i += 1;
                }
                continue;
            }
            if (ch == '"') {
                in_string = false;
            }
            continue;
        }

        switch (ch) {
            '"' => in_string = true,
            '{', '[', '(' => depth += 1,
            '}', ']', ')' => {
                if (depth == 0) {
                    return .body;
                }
                depth -= 1;
            },
            ':' => {
                if (depth == 0) {
                    return .table;
                }
            },
            ',' => {
                if (depth == 0) {
                    return .product;
                }
            },
            else => {},
        }
    }

    return .body;
}

fn isDelimiter(ch: u8) bool {
    return switch (ch) {
        ' ', '\t', '\n', '\r', ',', '{', '}', '[', ']', '(', ')', ':' => true,
        else => false,
    };
}

fn isHex(ch: u8) bool {
    return std.ascii.isHex(ch);
}

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

fn consumeSymbol(source: []const u8, index: *usize) ![]const u8 {
    if (index.* >= source.len or !isSymbolStart(source[index.*])) {
        return error.ExpectedSymbol;
    }

    const start = index.*;
    index.* += 1;
    while (index.* < source.len and isSymbolContinue(source[index.*])) {
        index.* += 1;
    }

    if (source[index.* - 1] == '.') {
        return error.InvalidSymbol;
    }

    if (index.* < source.len and !isDelimiter(source[index.*])) {
        return error.InvalidSymbol;
    }

    return source[start..index.*];
}

fn isSymbolStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch);
}

fn isSymbolContinue(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.';
}

fn expectQuotedString(source: []const u8, index: *usize) !void {
    if (index.* >= source.len or source[index.*] != '"') return error.ExpectedString;
    index.* += 1;

    while (index.* < source.len) {
        const ch = source[index.*];
        if (ch == '\\') {
            index.* += 1;
            if (index.* >= source.len) return error.UnterminatedString;
            index.* += 1;
            continue;
        }

        if (ch == '"') {
            index.* += 1;
            return;
        }

        index.* += 1;
    }

    return error.UnterminatedString;
}

fn consumeNumber(source: []const u8, index: *usize) !void {
    if (index.* >= source.len) return error.ExpectedNumber;

    if (source[index.*] == '-' or source[index.*] == '+') {
        index.* += 1;
    }

    var saw_digit = false;
    while (index.* < source.len and std.ascii.isDigit(source[index.*])) {
        saw_digit = true;
        index.* += 1;
    }

    if (index.* < source.len and source[index.*] == '.') {
        index.* += 1;
        while (index.* < source.len and std.ascii.isDigit(source[index.*])) {
            saw_digit = true;
            index.* += 1;
        }
    }

    if (!saw_digit) return error.ExpectedNumber;

    if (index.* < source.len and (source[index.*] == 'e' or source[index.*] == 'E')) {
        index.* += 1;
        if (index.* < source.len and (source[index.*] == '+' or source[index.*] == '-')) {
            index.* += 1;
        }

        var saw_exp_digit = false;
        while (index.* < source.len and std.ascii.isDigit(source[index.*])) {
            saw_exp_digit = true;
            index.* += 1;
        }

        if (!saw_exp_digit) return error.ExpectedNumber;
    }
}
