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

    pub fn compileStr(self: *Self, source: []const u8) !ast.AST {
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
            if (self.parseNewline(source, index)) |newline| {
                try nodes.append(self.allocator, newline);
                continue;
            }
            if (self.parseComment(source, index)) |comment| {
                try nodes.append(self.allocator, comment);
                continue;
            }
            self.skipWhitespace(source, index);
            if (index.* >= source.len) break;

            const node = try self.parseValue(source, index);
            try nodes.append(self.allocator, node);
            self.skipHorizontalWhitespace(source, index);
            _ = self.consumeIf(source, index, ',');
        }

        const owned = try nodes.toOwnedSlice(self.allocator);
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .tag = .{ .SExpr = owned },
        };
    }

    fn parseValue(self: *Self, source: []const u8, index: *usize) anyerror!ast.AST {
        self.skipWhitespace(source, index);
        if (index.* >= source.len) return error.UnexpectedEnd;

        const ch = source[index.*];
        if (ch == '{') {
            if (isMapLiteral(source, index.*)) {
                return self.parseMap(source, index);
            }
            return self.parseProduct(source, index);
        }

        if (ch == '(') return self.parseParenSExpr(source, index);

        if (ch == '[') return self.parseArray(source, index);
        if (ch == '"') return self.parseString(source, index);
        if (ch == '@') return self.parseRef(source, index);
        if (ch == '!') return self.parsePrim(source, index);
        if (self.isNumberStart(source, index.*)) return self.parseNumber(source, index);
        return self.parseSymbol(source, index);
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
                .tag = .{ .SExpr = empty },
            };
        }

        while (true) {
            self.skipHorizontalWhitespace(source, index);
            if (self.parseNewline(source, index)) |newline| {
                try nodes.append(self.allocator, newline);
                continue;
            }
            if (self.parseComment(source, index)) |comment| {
                try nodes.append(self.allocator, comment);
                continue;
            }
            self.skipWhitespace(source, index);
            if (self.consumeIf(source, index, ')')) break;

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
            .tag = .{ .SExpr = owned },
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
                .tag = .{ .Product = empty },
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
            .tag = .{ .Product = owned },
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
                .tag = .{ .Array = empty },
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
            .tag = .{ .Array = owned },
        };
    }

    fn parseMap(self: *Self, source: []const u8, index: *usize) anyerror!ast.AST {
        const start = index.*;
        try self.expectChar(source, index, '{');

        var entries = std.ArrayList(ast.AST.Pair).empty;
        defer entries.deinit(self.allocator);
        errdefer deinitPairSlice(self.allocator, entries.items);

        self.skipWhitespace(source, index);
        if (self.consumeIf(source, index, '}')) {
            const empty = try self.allocator.alloc(ast.AST.Pair, 0);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .tag = .{ .Table = empty },
            };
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
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .tag = .{ .Table = owned },
        };
    }

    fn parseSymbol(self: *Self, source: []const u8, index: *usize) !ast.AST {
        _ = self;
        const start = index.*;
        const symbol = try consumeSymbol(source, index);

        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .tag = .{ .Symbol = symbol },
        };
    }

    fn parsePrim(self: *Self, source: []const u8, index: *usize) !ast.AST {
        _ = self;
        const start = index.*;
        if (index.* >= source.len or source[index.*] != '!') return error.ExpectedPrim;
        index.* += 1;

        if (index.* >= source.len or !isSymbolStart(source[index.*])) return error.ExpectedSymbol;
        const prim_start = index.*;
        index.* += 1;
        while (index.* < source.len and isSymbolContinue(source[index.*])) {
            index.* += 1;
        }

        const has_bang_suffix = if (index.* < source.len and source[index.*] == '!') blk: {
            index.* += 1;
            break :blk true;
        } else false;

        if (index.* < source.len and !isDelimiter(source[index.*])) {
            return error.InvalidSymbol;
        }

        const prim_symbol = source[prim_start .. index.* - @intFromBool(has_bang_suffix)];
        const prim = if (std.mem.eql(u8, prim_symbol, "eval") and !has_bang_suffix)
            ast.AST.Prim.eval
        else if (std.mem.eql(u8, prim_symbol, "apply") and !has_bang_suffix)
            ast.AST.Prim.apply
        else if (std.mem.eql(u8, prim_symbol, "let") and !has_bang_suffix)
            ast.AST.Prim.let
        else if (std.mem.eql(u8, prim_symbol, "const") and !has_bang_suffix)
            ast.AST.Prim.@"const"
        else if (std.mem.eql(u8, prim_symbol, "interact") and !has_bang_suffix)
            ast.AST.Prim.interact
        else if (std.mem.eql(u8, prim_symbol, "post") and !has_bang_suffix)
            ast.AST.Prim.post
        else if (std.mem.eql(u8, prim_symbol, "load") and !has_bang_suffix)
            ast.AST.Prim.load
        else if (std.mem.eql(u8, prim_symbol, "proc") and has_bang_suffix)
            ast.AST.Prim._proc
        else if (std.mem.eql(u8, prim_symbol, "List") and !has_bang_suffix)
            ast.AST.Prim.List
        else if (std.mem.eql(u8, prim_symbol, "Array") and !has_bang_suffix)
            ast.AST.Prim.Array
        else if (std.mem.eql(u8, prim_symbol, "Product") and !has_bang_suffix)
            ast.AST.Prim.Product
        else if (std.mem.eql(u8, prim_symbol, "Sum") and !has_bang_suffix)
            ast.AST.Prim.Sum
        else
            return error.UnknownPrim;

        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .tag = .{ .Prim = prim },
        };
    }

    fn parseString(self: *Self, source: []const u8, index: *usize) !ast.AST {
        _ = self;
        const start = index.*;
        try expectQuotedString(source, index);

        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .tag = .{ .String = source[start + 1 .. index.* - 1] },
        };
    }

    fn parseRef(self: *Self, source: []const u8, index: *usize) !ast.AST {
        _ = self;
        const start = index.*;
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

        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .tag = .{ .Ref = .{ .cid = cid } },
        };
    }

    fn parseNumber(self: *Self, source: []const u8, index: *usize) !ast.AST {
        _ = self;
        const start = index.*;
        try consumeNumber(source, index);
        const number_slice = source[start..index.*];
        const number_value = try std.fmt.parseFloat(f64, number_slice);

        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .tag = .{ .Number = number_value },
        };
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

    fn parseNewline(self: *Self, source: []const u8, index: *usize) ?ast.AST {
        _ = self;
        if (index.* + 1 >= source.len) return null;
        if (source[index.*] != '\n' or source[index.* + 1] != '\n') return null;

        const start = index.*;
        while (index.* < source.len and source[index.*] == '\n') {
            index.* += 1;
        }

        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .tag = .Newline,
        };
    }

    fn parseComment(self: *Self, source: []const u8, index: *usize) ?ast.AST {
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

        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .tag = .{ .Comment = source[start..index.*] },
        };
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

fn isMapLiteral(source: []const u8, brace_index: usize) bool {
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
                    return false;
                }
                depth -= 1;
            },
            ':' => {
                if (depth == 0) {
                    return true;
                }
            },
            else => {},
        }
    }

    return false;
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
