const std = @import("std");
const ast = @import("ast.zig");
const Diagnostics = @import("compiler/compiler.zig").Diagnostics;

/// ParseError is the error set returned by the parser. It is also extended
/// with the allocator's error so OOM can propagate out of any parse function.
pub const ParseError = std.mem.Allocator.Error || error{
    UnexpectedEnd,
    UnexpectedToken,
    ExpectedSymbol,
    InvalidSymbol,
    InvalidQSymbol,
    ExpectedPrim,
    ExpectedString,
    ExpectedLambda,
    /// ExpectedInputs is raised when a lambda's `\` is not followed by the
    /// paren-delimited input list, e.g. `\name: Type) Ret {..}`.
    ExpectedInputs,
    /// RemovedLambdaInputs is raised when a lambda's inputs use the removed
    /// brace form `\{name: Type} Ret {..}`; the replacement is the
    /// paren-delimited `\(name: Type, ...)`.
    RemovedLambdaInputs,
    /// MissingCommaInInputs is raised when two lambda inputs are not
    /// separated by the required comma: `\(a: A b: B)`.
    MissingCommaInInputs,
    /// AssignmentNotInBody is raised when an assignment appears inside a
    /// product, array, or s-expr, where only values are allowed.
    AssignmentNotInBody,
    InvalidCidLength,
    InvalidCid,
    ExpectedCid,
    UnterminatedString,
    ExpectedNumber,
    UnexpectedCommaInBody,
};

/// The Parser serves as an arena for ASTs.
/// Parsers should typically be created 1 per file, in parallel if possible.
/// Each parser is single threaded.
pub const Parser = struct {
    const Self = @This();
    allocator: std.heap.ArenaAllocator,

    pub fn init(allocator: std.heap.ArenaAllocator) Self {
        return .{
            .allocator = allocator,
        };
    }

    /// gpa returns the allocation interface of the parser's arena: AST nodes
    /// are allocated in the arena and freed all at once by deinit.
    fn gpa(self: *Self) std.mem.Allocator {
        return self.allocator.allocator();
    }

    pub fn deinit(self: *Self) void {
        self.allocator.deinit();
    }

    /// parseStr parses `source` into a Body AST: a file is a sequence of
    /// statements, each either an assignment (`label = expr`) or a single
    /// expression. Blank-line Newline nodes and Comment nodes are kept as
    /// single statements so the AST can round-trip. Multiple independent
    /// errors are collected into `diags`; the parse is not aborted by the
    /// first one, so a single file can yield several diagnostics. Only
    /// genuine failures that prevent further parsing (OOM) are returned.
    pub fn parseStr(self: *Self, source: []const u8, diags: *Diagnostics) ParseError!ast.AST {
        var index: usize = 0;
        return self.parseFileBody(source, &index, diags);
    }

    fn parseFileBody(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError!ast.AST {
        const start = index.*;
        var elems = std.ArrayList(ast.AST.BodyElem).empty;
        defer elems.deinit(self.gpa());
        while (index.* < source.len) {
            self.skipHorizontalWhitespace(source, index);
            const pos = index.*;
            if (self.parseNewline(source, index)) {
                try elems.append(self.gpa(), .{ .single = try self.singleNode(.{
                    .beg = @as(u32, @intCast(pos)),
                    .end = @as(u32, @intCast(index.*)),
                    .parsed = .Newline,
                }) });
                continue;
            }
            self.skipWhitespace(source, index);
            if (index.* >= source.len) break;
            const item_beg = index.*;
            // Comments are checked after whitespace so a blank line between a
            // comment and the next comment does not strand the parser on the
            // `//` (the comment itself consumes its trailing newline).
            if (self.parseComment(source, index)) |comment_text| {
                try elems.append(self.gpa(), .{ .single = try self.singleNode(.{
                    .beg = @as(u32, @intCast(pos)),
                    .end = @as(u32, @intCast(index.*)),
                    .parsed = .{ .Comment = comment_text },
                }) });
                continue;
            }

            const elem = self.parseBodyElem(source, index, diags) catch |err| {
                try self.record(diags, err, @intCast(item_beg), @intCast(index.*));
                self.resync(source, index);
                if (index.* <= item_beg) break;
                continue;
            };
            try elems.append(self.gpa(), elem);
            self.skipHorizontalWhitespace(source, index);
            _ = self.consumeIf(source, index, ',');
        }

        const owned = try elems.toOwnedSlice(self.gpa());
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .Body = owned },
        };
    }

    /// singleNode boxes an AST as a Body `single` statement.
    fn singleNode(self: *Self, node: ast.AST) ParseError!*ast.AST {
        const boxed = try self.gpa().create(ast.AST);
        boxed.* = node;
        return boxed;
    }

    /// parseBodyElem parses one Body statement: an assignment when a symbol
    /// or qualified symbol is followed by `=`, otherwise a single expression.
    /// A QSymbol label with an empty qualifier (`.sym`) writes to the body's
    /// exports; the compiler validates qualifiers and the `_` label.
    fn parseBodyElem(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError!ast.AST.BodyElem {
        const value = try self.parseValue(source, index, diags);
        const label: ?ast.AST.AssignLabel = switch (value.parsed) {
            .Symbol => |s| .{ .sym = s },
            .QSymbol => |q| .{ .qsym = q },
            else => null,
        };
        if (label != null) {
            const save = index.*;
            self.skipWhitespace(source, index);
            if (self.consumeIf(source, index, '=')) {
                self.skipWhitespace(source, index);
                const bound = try self.parseValue(source, index, diags);
                return .{ .assign = .{
                    .beg = @intCast(value.beg),
                    .end = @intCast(bound.end),
                    .label = label.?,
                    .value = bound,
                } };
            }
            index.* = save;
        }
        return .{ .single = try self.singleNode(value) };
    }

    fn parseValue(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError!ast.AST {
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
                    const table = try self.parseTable(source, index, diags);
                    break :blk .{
                        .beg = @as(u32, @intCast(start)),
                        .end = @as(u32, @intCast(index.*)),
                        .parsed = .{ .Table = table },
                    };
                },
                .product => self.parseProduct(source, index, diags),
                .body => self.parseBody(source, index, diags),
            };
        }

        if (ch == '(') return self.parseParenSExpr(source, index, diags);

        if (ch == '[') return self.parseArray(source, index, diags);
        if (ch == '"') {
            const string = try self.parseString(source, index, diags);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .String = string },
            };
        }
        if (ch == '@') {
            const cid = try self.parseCid(source, index, diags);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .CID = cid },
            };
        }
        if (ch == '#') {
            const prim = try self.parsePrim(source, index, diags);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Prim = prim },
            };
        }
        if (ch == '\\') {
            const lambda = try self.parseLambda(source, index, diags);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Lambda = lambda },
            };
        }
        if (self.isNumberStart(source, index.*)) {
            const number = try self.parseNumber(source, index, diags);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Number = number },
            };
        }
        // A leading `.` is a DotPair with an empty first segment: as an
        // assignment label it writes to the body's exports (`.sym = v`).
        // Any other position is a read, which the compiler rejects.
        if (ch == '.') {
            index.* += 1;
            const sym = try consumeSymbol(source, index);
            const parts = try self.splitDots(sym, true);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .QSymbol = parts },
            };
        }
        const symbol = try self.parseSymbol(source, index, diags);
        if (std.mem.indexOfScalar(u8, symbol, '.') != null) {
            const parts = try self.splitDots(symbol, false);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .QSymbol = parts },
            };
        }
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .Symbol = symbol },
        };
    }

    /// splitDots splits a symbol on `.` into a DotPair. When `leading_empty`
    /// is set the symbol followed a leading `.`, so an empty first segment is
    /// prepended (the export form `.sym`). Empty interior segments (e.g.
    /// `a..b`) are rejected.
    fn splitDots(self: *Self, symbol: []const u8, leading_empty: bool) ParseError!ast.AST.DotPair {
        var parts = std.ArrayList([]const u8).empty;
        defer parts.deinit(self.gpa());
        if (leading_empty) try parts.append(self.gpa(), "");
        var it = std.mem.splitScalar(u8, symbol, '.');
        while (it.next()) |seg| {
            if (seg.len == 0) return error.InvalidQSymbol;
            try parts.append(self.gpa(), seg);
        }
        return parts.toOwnedSlice(self.gpa());
    }

    fn parseParenSExpr(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError!ast.AST {
        const start = index.*;
        try self.expectChar(source, index, '(');

        var nodes = std.ArrayList(ast.AST).empty;
        defer nodes.deinit(self.gpa());
        self.skipHorizontalWhitespace(source, index);
        if (self.consumeIf(source, index, ')')) {
            const empty = try self.gpa().alloc(ast.AST, 0);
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
                try nodes.append(self.gpa(), .{
                    .beg = @as(u32, @intCast(pos)),
                    .end = @as(u32, @intCast(index.*)),
                    .parsed = .Newline,
                });
                continue;
            }
            self.skipWhitespace(source, index);
            if (self.consumeIf(source, index, ')')) break;
            const item_beg = index.*;
            if (self.parseComment(source, index)) |comment_text| {
                try nodes.append(self.gpa(), .{
                    .beg = @as(u32, @intCast(item_beg)),
                    .end = @as(u32, @intCast(index.*)),
                    .parsed = .{ .Comment = comment_text },
                });
                continue;
            }

            const value = self.parseValue(source, index, diags);
            if (value) |node| {
                try nodes.append(self.gpa(), node);
            } else |err| {
                try self.record(diags, err, @intCast(item_beg), @intCast(index.*));
                self.resync(source, index);
                if (index.* <= item_beg) break;
            }
            self.skipHorizontalWhitespace(source, index);

            _ = try self.checkStrayAssign(source, index, diags);
            if (self.consumeIf(source, index, ',')) {
                self.skipHorizontalWhitespace(source, index);
                if (self.consumeIf(source, index, ')')) break;
                continue;
            }

            if (self.consumeIf(source, index, ')')) break;
        }

        const owned = try nodes.toOwnedSlice(self.gpa());
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .SExpr = owned },
        };
    }

    fn parseProduct(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError!ast.AST {
        const start = index.*;
        try self.expectChar(source, index, '{');

        var nodes = std.ArrayList(ast.AST).empty;
        defer nodes.deinit(self.gpa());
        self.skipWhitespace(source, index);
        if (self.consumeIf(source, index, '}')) {
            const empty = try self.gpa().alloc(ast.AST, 0);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Tuple = empty },
            };
        }

        while (true) {
            self.skipHorizontalWhitespace(source, index);
            const pos = index.*;
            if (self.parseNewline(source, index)) {
                try nodes.append(self.gpa(), .{
                    .beg = @as(u32, @intCast(pos)),
                    .end = @as(u32, @intCast(index.*)),
                    .parsed = .Newline,
                });
                continue;
            }
            self.skipWhitespace(source, index);
            if (self.consumeIf(source, index, '}')) break;
            const item_beg = index.*;
            if (self.parseComment(source, index)) |comment_text| {
                try nodes.append(self.gpa(), .{
                    .beg = @as(u32, @intCast(item_beg)),
                    .end = @as(u32, @intCast(index.*)),
                    .parsed = .{ .Comment = comment_text },
                });
                continue;
            }

            const value = self.parseValue(source, index, diags);
            if (value) |node| {
                try nodes.append(self.gpa(), node);
            } else |err| {
                try self.record(diags, err, @intCast(item_beg), @intCast(index.*));
                self.resync(source, index);
                if (index.* <= item_beg) break;
            }
            self.skipWhitespace(source, index);

            _ = try self.checkStrayAssign(source, index, diags);
            if (self.consumeIf(source, index, ',')) {
                self.skipWhitespace(source, index);
                if (self.consumeIf(source, index, '}')) break;
                continue;
            }

            if (self.consumeIf(source, index, '}')) break;
        }

        const owned = try nodes.toOwnedSlice(self.gpa());
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .Tuple = owned },
        };
    }

    /// parseBody parses a `{stmt...}` Body node: a sequence of statements
    /// (assignments and single expressions) separated only by whitespace.
    /// Unlike a Product (tuple), a Body has no commas.
    fn parseBody(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError!ast.AST {
        const start = index.*;
        try self.expectChar(source, index, '{');

        var elems = std.ArrayList(ast.AST.BodyElem).empty;
        defer elems.deinit(self.gpa());
        self.skipWhitespace(source, index);
        if (self.consumeIf(source, index, '}')) {
            const empty = try self.gpa().alloc(ast.AST.BodyElem, 0);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Body = empty },
            };
        }

        while (true) {
            self.skipWhitespace(source, index);
            // Comments are layout between statements (a Body's elements
            // carry no comment nodes, unlike the whole-file Body).
            if (self.parseComment(source, index)) |_| continue;
            const item_beg = index.*;
            const elem = self.parseBodyElem(source, index, diags) catch |err| {
                try self.record(diags, err, @intCast(item_beg), @intCast(index.*));
                self.resync(source, index);
                if (index.* <= item_beg) break;
                self.skipWhitespace(source, index);
                if (self.consumeIf(source, index, ',')) return error.UnexpectedCommaInBody;
                if (self.consumeIf(source, index, '}')) break;
                continue;
            };
            try elems.append(self.gpa(), elem);
            self.skipWhitespace(source, index);

            // A Body has no commas; a top-level comma would make it a Product.
            if (self.consumeIf(source, index, ',')) return error.UnexpectedCommaInBody;

            if (self.consumeIf(source, index, '}')) break;
        }

        const owned = try elems.toOwnedSlice(self.gpa());
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .Body = owned },
        };
    }

    fn parseArray(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError!ast.AST {
        const start = index.*;
        try self.expectChar(source, index, '[');

        var nodes = std.ArrayList(ast.AST).empty;
        defer nodes.deinit(self.gpa());
        self.skipWhitespace(source, index);
        if (self.consumeIf(source, index, ']')) {
            const empty = try self.gpa().alloc(ast.AST, 0);
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Array = empty },
            };
        }

        while (true) {
            self.skipHorizontalWhitespace(source, index);
            const pos = index.*;
            if (self.parseNewline(source, index)) {
                try nodes.append(self.gpa(), .{
                    .beg = @as(u32, @intCast(pos)),
                    .end = @as(u32, @intCast(index.*)),
                    .parsed = .Newline,
                });
                continue;
            }
            self.skipWhitespace(source, index);
            if (self.consumeIf(source, index, ']')) break;
            const item_beg = index.*;
            if (self.parseComment(source, index)) |comment_text| {
                try nodes.append(self.gpa(), .{
                    .beg = @as(u32, @intCast(item_beg)),
                    .end = @as(u32, @intCast(index.*)),
                    .parsed = .{ .Comment = comment_text },
                });
                continue;
            }

            const value = self.parseValue(source, index, diags);
            if (value) |node| {
                try nodes.append(self.gpa(), node);
            } else |err| {
                try self.record(diags, err, @intCast(item_beg), @intCast(index.*));
                self.resync(source, index);
                if (index.* <= item_beg) break;
            }
            self.skipWhitespace(source, index);

            _ = try self.checkStrayAssign(source, index, diags);
            if (self.consumeIf(source, index, ',')) {
                self.skipWhitespace(source, index);
                if (self.consumeIf(source, index, ']')) break;
                continue;
            }

            if (self.consumeIf(source, index, ']')) break;
        }

        const owned = try nodes.toOwnedSlice(self.gpa());
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .Array = owned },
        };
    }

    fn parseTable(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError!ast.AST.Table {
        try self.expectChar(source, index, '{');

        var entries = std.ArrayList(ast.AST.Pair).empty;
        defer entries.deinit(self.gpa());

        var trailing_comma = false;
        while (true) {
            self.skipWhitespace(source, index);
            // Comments are layout between rows (a Table's rows carry no
            // comment nodes, unlike arrays and products).
            if (self.parseComment(source, index)) |_| continue;
            if (self.consumeIf(source, index, '}')) break;

            const key_beg = index.*;
            const key = self.parseValue(source, index, diags);
            if (key) |k| {
                self.skipWhitespace(source, index);
                try self.expectChar(source, index, ':');

                self.skipWhitespace(source, index);
                const val_beg = index.*;
                const value = self.parseValue(source, index, diags);
                if (value) |v| {
                    try entries.append(self.gpa(), .{ .left = k, .right = v });
                } else |err| {
                    try self.record(diags, err, @intCast(val_beg), @intCast(index.*));
                    self.resync(source, index);
                    if (index.* <= val_beg) break;
                }
                self.skipWhitespace(source, index);
            } else |err| {
                try self.record(diags, err, @intCast(key_beg), @intCast(index.*));
                self.resync(source, index);
                if (index.* <= key_beg) break;
            }

            if (self.consumeIf(source, index, ',')) {
                trailing_comma = true;
                continue;
            }
            trailing_comma = false;
        }

        const rows = try entries.toOwnedSlice(self.gpa());
        return .{ .rows = rows, .trailing_comma = trailing_comma };
    }

    fn parseSymbol(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError![]const u8 {
        _ = self;
        _ = diags;
        return try consumeSymbol(source, index);
    }

    fn parsePrim(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError![]const u8 {
        _ = self;
        _ = diags;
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

        // The primitive is stored by name only: whether it denotes a real
        // primitive is a semantic concern of the compiler, not the parse, so
        // any symbol name is accepted here.
        return source[prim_start..index.*];
    }

    /// checkStrayAssign diagnoses an assignment appearing where only values
    /// are allowed (products, arrays, s-exprs): those forms hold values, so
    /// `{.a = 1, .b = 2}` produces one clear message instead of a cascade.
    /// Returns true when a stray `=` was found (and the index resynced past
    /// the statement's remainder).
    fn checkStrayAssign(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError!bool {
        const save = index.*;
        self.skipHorizontalWhitespace(source, index);
        if (index.* < source.len and source[index.*] == '=') {
            try self.record(diags, error.AssignmentNotInBody, @intCast(index.*), @intCast(index.* + 1));
            self.resync(source, index);
            return true;
        }
        index.* = save;
        return false;
    }

    /// parseLambda reads a `\` token followed by three nodes: the inputs
    /// list `(name: Type, ...)`, the return type expression, and the body
    /// Body.
    fn parseLambda(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError!ast.AST.Lambda {
        if (index.* >= source.len or source[index.*] != '\\') return error.ExpectedLambda;
        index.* += 1;

        self.skipWhitespace(source, index);
        const args = try self.parseLambdaInputs(source, index, diags);

        self.skipWhitespace(source, index);
        const ret = try self.parseValue(source, index, diags);

        self.skipWhitespace(source, index);
        const body = try self.parseBody(source, index, diags);

        const children = try self.gpa().alloc(ast.AST, 3);
        children[0] = args;
        children[1] = ret;
        children[2] = body;
        return children[0..3];
    }

    /// parseLambdaInputs parses a lambda's input list: `(name: Type, ...)`.
    /// Inputs are `name: Type` pairs separated by required commas, with an
    /// optional trailing comma; an empty list is `()`. The removed brace
    /// form `\{name: Type}` is diagnosed with a pointer to the replacement.
    fn parseLambdaInputs(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError!ast.AST {
        const start = index.*;
        if (index.* >= source.len) return error.ExpectedInputs;
        if (source[index.*] == '{') {
            try self.record(diags, error.RemovedLambdaInputs, @intCast(index.*), @intCast(index.* + 1));
            return error.RemovedLambdaInputs;
        }
        try self.expectChar(source, index, '(');

        var pairs = std.ArrayList(ast.AST.Pair).empty;
        defer pairs.deinit(self.gpa());
        self.skipWhitespace(source, index);
        if (self.consumeIf(source, index, ')')) {
            const owned = try pairs.toOwnedSlice(self.gpa());
            return .{
                .beg = @as(u32, @intCast(start)),
                .end = @as(u32, @intCast(index.*)),
                .parsed = .{ .Inputs = owned },
            };
        }

        while (true) {
            const item_beg = index.*;
            const name = self.parseValue(source, index, diags) catch |err| {
                try self.record(diags, err, @intCast(item_beg), @intCast(index.*));
                self.resync(source, index);
                if (index.* <= item_beg) break;
                self.skipWhitespace(source, index);
                if (self.consumeIf(source, index, ',')) continue;
                if (self.consumeIf(source, index, ')')) break;
                continue;
            };
            self.skipWhitespace(source, index);
            self.expectChar(source, index, ':') catch |err| {
                try self.record(diags, err, @intCast(index.*), @intCast(index.* + 1));
                return err;
            };
            self.skipWhitespace(source, index);
            const ty = self.parseValue(source, index, diags) catch |err| {
                try self.record(diags, err, @intCast(index.*), @intCast(index.*));
                return err;
            };
            try pairs.append(self.gpa(), .{ .left = name, .right = ty });
            self.skipWhitespace(source, index);

            // Commas are required between inputs; a trailing comma is
            // allowed.
            if (self.consumeIf(source, index, ',')) {
                self.skipWhitespace(source, index);
                if (self.consumeIf(source, index, ')')) break;
                continue;
            }
            if (self.consumeIf(source, index, ')')) break;
            try self.record(diags, error.MissingCommaInInputs, @intCast(index.*), @intCast(index.* + 1));
            return error.ExpectedInputs;
        }

        const owned = try pairs.toOwnedSlice(self.gpa());
        return .{
            .beg = @as(u32, @intCast(start)),
            .end = @as(u32, @intCast(index.*)),
            .parsed = .{ .Inputs = owned },
        };
    }

    fn parseString(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError![]const u8 {
        _ = self;
        _ = diags;
        const start = index.*;
        try expectQuotedString(source, index);

        return source[start + 1 .. index.* - 1];
    }

    fn parseCid(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError!ast.AST.CID {
        _ = self;
        _ = diags;
        if (index.* >= source.len or source[index.*] != '@') return error.ExpectedCid;
        index.* += 1;

        const hex_start = index.*;
        while (index.* < source.len and isHex(source[index.*])) {
            index.* += 1;
        }

        const hex = source[hex_start..index.*];
        if (hex.len != 64) return error.InvalidCidLength;
        if (index.* < source.len and !isDelimiter(source[index.*])) {
            return error.InvalidCid;
        }

        var cid: [32]u8 = undefined;
        var out_i: usize = 0;
        while (out_i < cid.len) : (out_i += 1) {
            const hi = hexNibble(hex[out_i * 2]) orelse return error.InvalidCid;
            const lo = hexNibble(hex[out_i * 2 + 1]) orelse return error.InvalidCid;
            cid[out_i] = (hi << 4) | lo;
        }

        return .{ .cid = cid };
    }

    fn parseNumber(self: *Self, source: []const u8, index: *usize, diags: *Diagnostics) ParseError![]const u8 {
        _ = self;
        _ = diags;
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
        // The line ending is left for the caller: an enclosing body needs to
        // see it so a following blank line is preserved as a break.
        return source[start..index.*];
    }

    fn consumeIf(self: *Self, source: []const u8, index: *usize, ch: u8) bool {
        _ = self;
        if (index.* >= source.len) return false;
        if (source[index.*] != ch) return false;
        index.* += 1;
        return true;
    }

    fn expectChar(self: *Self, source: []const u8, index: *usize, ch: u8) ParseError!void {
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

    /// record appends a Diagnostic describing `err` at the given source range.
    /// OOM is re-raised rather than converted into a diagnostic.
    fn record(self: *Self, diags: *Diagnostics, err: anyerror, beg: u32, end: u32) ParseError!void {
        _ = self;
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const msg = switch (err) {
            error.UnexpectedEnd => "unexpected end of input",
            error.UnexpectedToken => "unexpected token",
            error.ExpectedSymbol => "expected a symbol",
            error.InvalidSymbol => "invalid symbol",
            error.InvalidQSymbol => "a dot-separated name may not contain empty segments",
            error.ExpectedPrim => "expected a primitive",
            error.InvalidCidLength => "invalid cid: expected 64 hex digits",
            error.InvalidCid => "invalid cid",
            error.ExpectedCid => "expected a cid",
            error.ExpectedString => "expected a string",
            error.UnterminatedString => "unterminated string",
            error.ExpectedNumber => "expected a number",
            error.UnexpectedCommaInBody => "unexpected comma in a body",
            error.ExpectedInputs => "expected lambda inputs like (name: Type, ...)",
            error.RemovedLambdaInputs => "lambda inputs use (name: Type, ...); the {name: Type} form was removed",
            error.MissingCommaInInputs => "expected ',' between lambda inputs",
            error.AssignmentNotInBody => "assignments belong in a body: use newline-separated statements",
            else => "parse error",
        };
        try diags.append(msg, beg, end);
    }

    /// resync advances `index` past the malformed remainder of a value after a
    /// parse error, stopping at a natural resume point: a comma, the closing
    /// delimiter at the current nesting depth, or a newline. This lets the
    /// enclosing collection loop recover and go on to record further
    /// independent errors in the same file.
    fn resync(self: *Self, source: []const u8, index: *usize) void {
        _ = self;
        var depth: usize = 0;
        while (index.* < source.len) : (index.* += 1) {
            const ch = source[index.*];
            switch (ch) {
                '{', '[', '(' => depth += 1,
                '}', ']', ')' => {
                    if (depth == 0) return;
                    depth -= 1;
                },
                // Whitespace and commas separate tokens at the current depth;
                // newlines end the current line.
                ' ', '\t', '\r', '\n', ',' => {
                    if (depth == 0) return;
                },
                else => {},
            }
        }
    }
};

/// braceKind classifies a `{`-delimited literal by its top-level content: a
/// `:` at depth 0 makes a Table, a `,` at depth 0 makes a Product (tuple), an
/// immediately-closed `{}` makes an empty Product, and any other content
/// makes a Body.
const BraceKind = enum { table, product, body };

fn braceKind(source: []const u8, brace_index: usize) BraceKind {
    var i = brace_index + 1;
    var depth: usize = 0;
    var in_string = false;
    var saw_content = false;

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
            '"' => {
                in_string = true;
                saw_content = true;
            },
            '{', '[', '(' => {
                depth += 1;
                saw_content = true;
            },
            '}', ']', ')' => {
                if (depth == 0) {
                    // An immediately-closed brace is the empty Product; any
                    // content makes it a Body.
                    return if (saw_content) .body else .product;
                }
                depth -= 1;
            },
            ':' => {
                if (depth == 0) {
                    return .table;
                }
                saw_content = true;
            },
            ',' => {
                if (depth == 0) {
                    return .product;
                }
                saw_content = true;
            },
            ' ', '\t', '\r', '\n' => {},
            else => saw_content = true,
        }
    }

    return .body;
}

fn isDelimiter(ch: u8) bool {
    return switch (ch) {
        ' ', '\t', '\n', '\r', ',', '{', '}', '[', ']', '(', ')', ':', '=' => true,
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

fn consumeSymbol(source: []const u8, index: *usize) ParseError![]const u8 {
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
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isSymbolContinue(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.';
}

fn expectQuotedString(source: []const u8, index: *usize) ParseError!void {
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

fn consumeNumber(source: []const u8, index: *usize) ParseError!void {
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
