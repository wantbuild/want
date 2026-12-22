const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const Diagnostic = diag.Diagnostic;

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
    /// ExpectedColonPairValue is raised when a `:` is not followed by the
    /// right-hand value of a colon pair on the same line.
    ExpectedColonPairValue,
    InvalidCidLength,
    InvalidCid,
    ExpectedCid,
    UnterminatedString,
    /// InvalidStringEscape is raised when a double-quoted string contains an
    /// escape sequence outside the language's set (`\n`, `\t`, `\r`, `\0`,
    /// `\\`, `\"`, `\xHH`). It is recorded as a diagnostic and the scan
    /// continues; a backtick string takes the bytes literally.
    InvalidStringEscape,
    ExpectedNumber,
    UnexpectedCommaInBody,
    /// ExpectedFatArrow is raised when a lookup table case's key is not
    /// followed by the required `=>`.
    ExpectedFatArrow,
};

/// parse parses `buf` and appends the resulting ast.Nodes to `nodes`. The
/// parser owns no memory and keeps no state: it reads `buf` and appends to
/// the caller's lists through `gpa`. The root node (a Spore spanning the
/// whole buffer) is the last element appended to `nodes`.
///
/// Diagnostics are appended to `diags` with messages that are static
/// strings. The parse is not aborted by the first error: independent errors
/// are collected and parsing resynchronizes.
pub fn parse(
    gpa: std.mem.Allocator,
    buf: []const u8,
    nodes: *std.ArrayList(ast.Node),
    diags: *std.ArrayList(Diagnostic),
) ParseError!void {
    var c = Ctx{ .gpa = gpa, .buf = buf, .nodes = nodes, .diags = diags };
    var index: usize = 0;
    const root = try parseFileSpore(&c, &index);
    try c.append(root);
}

/// Ctx bundles the caller-owned storage the parse helpers share. It owns
/// nothing: `gpa` is borrowed and `buf`, `nodes`, and `diags` outlive it.
const Ctx = struct {
    gpa: std.mem.Allocator,
    buf: []const u8,
    nodes: *std.ArrayList(ast.Node),
    diags: *std.ArrayList(Diagnostic),

    fn append(self: *Ctx, n: ast.Node) ParseError!void {
        try self.nodes.append(self.gpa, n);
    }
};

/// Statement is one element of a Spore before layout: an assignment or a
/// single expression.
const Statement = union(enum) {
    bind: ast.Bind,
    loose: ast.Node,
};

/// parseFileSpore parses a whole file as a Spore: statements separated by
/// whitespace, with blank-line Newline nodes and Comment nodes kept as
/// elements so the AST round-trips. Returns the Spore Node unappended.
fn parseFileSpore(c: *Ctx, index: *usize) ParseError!ast.Node {
    var elems = std.ArrayList(ast.Node).empty;
    defer elems.deinit(c.gpa);

    while (index.* < c.buf.len) {
        skipHorizontalWhitespace(c.buf, index);
        if (parseNewlineNode(c.buf, index)) |n| {
            try elems.append(c.gpa, n);
            continue;
        }
        skipWhitespace(c.buf, index);
        if (index.* >= c.buf.len) break;
        const item_beg = index.*;
        // Comments are checked after whitespace so a blank line between a
        // comment and the next comment does not strand the parser on the
        // `//` (the comment's newline is left for the blank-line check).
        if (parseCommentNode(c.buf, index)) |n| {
            try elems.append(c.gpa, n);
            continue;
        }

        const stmt = parseStatement(c, index) catch |err| {
            try record(c, err, item_beg, index.*);
            resync(c.buf, index);
            if (index.* <= item_beg) break;
            continue;
        };
        try appendStatement(c, &elems, stmt);
        skipHorizontalWhitespace(c.buf, index);
        _ = consumeIf(c.buf, index, ',');
    }

    return finishSpore(c, elems.items);
}

/// parseSpore parses a `{stmt...}` Spore: statements separated only by
/// whitespace. Unlike a Tuple, a Spore has no commas; comments are kept as
/// loose elements (layout) so the printer can place them back where they
/// were. Returns the Spore Node unappended.
fn parseSpore(c: *Ctx, index: *usize) ParseError!ast.Node {
    return parseBody(c, index, '{', '}');
}

/// parseBody parses a delimited statement block: `{...}` for a Spore and
/// `(...)` for the parenthesized body form (see parenKind). Statements are
/// separated only by whitespace; comments are kept as loose elements
/// (layout) so the printer can place them back where they were. Returns the
/// Spore Node unappended.
fn parseBody(c: *Ctx, index: *usize, open: u8, close: u8) ParseError!ast.Node {
    try expectChar(c.buf, index, open);

    var elems = std.ArrayList(ast.Node).empty;
    defer elems.deinit(c.gpa);

    while (true) {
        skipWhitespace(c.buf, index);
        if (parseCommentNode(c.buf, index)) |n| {
            try elems.append(c.gpa, n);
            continue;
        }
        if (consumeIf(c.buf, index, close)) break;

        const item_beg = index.*;
        const stmt = parseStatement(c, index) catch |err| {
            try record(c, err, item_beg, index.*);
            resync(c.buf, index);
            if (index.* <= item_beg) break;
            skipWhitespace(c.buf, index);
            if (consumeIf(c.buf, index, ',')) return error.UnexpectedCommaInBody;
            if (consumeIf(c.buf, index, close)) break;
            continue;
        };
        try appendStatement(c, &elems, stmt);
        skipWhitespace(c.buf, index);

        // A body has no commas; a top-level comma would make it a Tuple.
        if (consumeIf(c.buf, index, ',')) return error.UnexpectedCommaInBody;

        if (consumeIf(c.buf, index, close)) break;
    }

    return finishSpore(c, elems.items);
}

/// parseStatement parses one Spore statement: an assignment when a symbol or
/// qualified symbol is followed by `=`, otherwise a single expression. A
/// DotPair label with an empty first segment (`.sym`) writes to the Spore's
/// exports; the compiler validates qualifiers and the `_` label.
fn parseStatement(c: *Ctx, index: *usize) ParseError!Statement {
    const value = try parseExpr(c, index);
    const label: ?ast.Node = switch (value.tag) {
        .Symbol, .DotPair => value,
        else => null,
    };
    if (label != null) {
        const save = index.*;
        skipWhitespace(c.buf, index);
        if (consumeIf(c.buf, index, '=')) {
            skipWhitespace(c.buf, index);
            const bound = try parseExpr(c, index);
            return .{ .bind = .{ .label = label.?, .value = bound } };
        }
        index.* = save;
    }
    return .{ .loose = value };
}

/// appendStatement lays one statement out in a Spore's child range. A Bind
/// occupies three Nodes: the .Bind node, then its label and value. The Bind
/// node's beg/end are relative to the Spore's child range (that is what
/// Spore.get reads); the label and value Nodes reference absolute positions
/// as usual.
fn appendStatement(c: *Ctx, elems: *std.ArrayList(ast.Node), stmt: Statement) ParseError!void {
    switch (stmt) {
        .loose => |value| try elems.append(c.gpa, value),
        .bind => |b| {
            const rel: u32 = @intCast(elems.items.len);
            try elems.append(c.gpa, .{
                .beg = rel + 1,
                .end = rel + 3,
                .tag = .Bind,
                .trailing_comma = false,
                .backticks = false,
            });
            try elems.append(c.gpa, b.label);
            try elems.append(c.gpa, b.value);
        },
    }
}

/// finishSpore appends a Spore's laid-out elements and returns the Spore
/// Node referencing them, unappended.
fn finishSpore(c: *Ctx, elems: []const ast.Node) ParseError!ast.Node {
    const beg = c.nodes.items.len;
    try c.nodes.appendSlice(c.gpa, elems);
    return mkNode(.Spore, beg, c.nodes.items.len, false);
}

/// finishList appends a composite's children and returns the composite Node
/// referencing them, unappended.
fn finishList(
    c: *Ctx,
    tag: ast.Tag,
    children: []const ast.Node,
    trailing_comma: bool,
) ParseError!ast.Node {
    const beg = c.nodes.items.len;
    try c.nodes.appendSlice(c.gpa, children);
    return mkNode(tag, beg, c.nodes.items.len, trailing_comma);
}

/// parseValue parses one value and returns its Node descriptor. All of the
/// value's descendant Nodes are appended to the node list, but the returned
/// Node itself is not: composites append their direct children contiguously
/// when they complete, so a parent's range covers exactly its children.
fn parseValue(c: *Ctx, index: *usize) ParseError!ast.Node {
    skipWhitespace(c.buf, index);
    if (index.* >= c.buf.len) return error.UnexpectedEnd;

    const start = index.*;
    const ch = c.buf[index.*];
    // A leading `'` quotes the next value: the parser wraps it in a Quote
    // node, and the compiler turns the quoted AST into a #AST value without
    // compiling it.
    if (ch == '\'') {
        index.* += 1;
        const body = try parseValue(c, index);
        const beg = c.nodes.items.len;
        try c.append(body);
        return mkNode(.Quote, beg, c.nodes.items.len, false);
    }
    if (ch == '{') {
        // The three brace-delimited literal forms are distinguished by their
        // top-level content: a `=>` makes a LUT, a `,` makes a Tuple, and
        // none makes a Spore.
        return switch (braceKind(c.buf, index.*)) {
            .lut => parseLut(c, index),
            .product => parseTuple(c, index),
            .body => parseSpore(c, index),
        };
    }

    if (ch == '(') {
        // A parenthesized group with a top-level assignment is a body, not a
        // call: `(y = v y)` in a `#match` arm is a multi-statement body. Any
        // other group is an SExpr (a call or tuple).
        return switch (parenKind(c.buf, index.*)) {
            .body => parseBody(c, index, '(', ')'),
            .call => parseSExpr(c, index),
        };
    }
    if (ch == '[') return parseArray(c, index);
    if (ch == '"') return parseString(c, index);
    if (ch == '`') return parseBacktickString(c, index);
    if (ch == '@') return parseCid(c, index);
    if (ch == '#') return parsePrim(c, index);
    if (ch == '\\') return parseLambda(c, index);
    if (isNumberStart(c.buf, index.*)) return parseNumber(c, index);

    // A leading `.` is a DotPair with an empty first segment: as an
    // assignment label it writes to the Spore's exports (`.sym = v`).
    // Any other position is a read, which the compiler rejects.
    if (ch == '.') {
        index.* += 1;
        const sym_start = index.*;
        _ = try consumeSymbol(c.buf, index);
        return parseDotPair(c, sym_start, index.*, true);
    }

    const symbol = try consumeSymbol(c.buf, index);
    if (std.mem.indexOfScalar(u8, symbol, '.') != null) {
        return parseDotPair(c, start, index.*, false);
    }
    return mkNode(.Symbol, start, index.*, false);
}

/// parseExpr parses one value followed, on the same line, by `: value`
/// pairs. Pairs fold right (`a: b: c` is `a: (b: c)`), like a cons list; only
/// horizontal whitespace may separate a value from its `:`, and a `:` not
/// followed by a value on the same line is an error. Lambda input lists do
/// not use parseExpr, so their `name: Type` separator keeps its meaning.
fn parseExpr(c: *Ctx, index: *usize) ParseError!ast.Node {
    const left = try parseValue(c, index);
    const after_left = index.*;
    skipHorizontalWhitespace(c.buf, index);
    if (index.* >= c.buf.len or c.buf[index.*] != ':') {
        index.* = after_left;
        return left;
    }
    index.* += 1;
    skipHorizontalWhitespace(c.buf, index);
    if (index.* >= c.buf.len or c.buf[index.*] == '\n' or c.buf[index.*] == '\r') {
        return error.ExpectedColonPairValue;
    }
    const right = try parseExpr(c, index);
    const beg = c.nodes.items.len;
    try c.append(left);
    try c.append(right);
    return mkNode(.ColonPair, beg, c.nodes.items.len, false);
}

/// parseDotPair folds a dotted symbol into binary DotPairs: `a.b.c` becomes
/// `((a.b).c)`. When `leading_empty` is set the symbol followed a leading
/// `.`, so an empty Symbol segment is prepended (the export form `.sym`).
/// The pair children are appended contiguously; the outer DotPair Node is
/// returned unappended.
fn parseDotPair(c: *Ctx, token_beg: usize, token_end: usize, leading_empty: bool) ParseError!ast.Node {
    var segs = std.ArrayList(ast.Node).empty;
    defer segs.deinit(c.gpa);

    if (leading_empty) {
        const pos = if (token_beg > 0) token_beg - 1 else token_beg;
        try segs.append(c.gpa, mkNode(.Symbol, pos, pos, false));
    }
    var i = token_beg;
    while (i < token_end) {
        var j = i;
        while (j < token_end and c.buf[j] != '.') j += 1;
        if (j == i) return error.InvalidQSymbol;
        try segs.append(c.gpa, mkNode(.Symbol, i, j, false));
        i = j + 1;
    }

    var current = segs.items[0];
    var k: usize = 1;
    while (k < segs.items.len) : (k += 1) {
        const beg = c.nodes.items.len;
        try c.append(current);
        try c.append(segs.items[k]);
        current = mkNode(.DotPair, beg, c.nodes.items.len, false);
    }
    return current;
}

fn parseSExpr(c: *Ctx, index: *usize) ParseError!ast.Node {
    try expectChar(c.buf, index, '(');

    var children = std.ArrayList(ast.Node).empty;
    defer children.deinit(c.gpa);

    skipHorizontalWhitespace(c.buf, index);
    if (consumeIf(c.buf, index, ')')) {
        return finishList(c, .SExpr, children.items, false);
    }

    while (true) {
        skipHorizontalWhitespace(c.buf, index);
        if (parseNewlineNode(c.buf, index)) |n| {
            try children.append(c.gpa, n);
            continue;
        }
        skipWhitespace(c.buf, index);
        if (consumeIf(c.buf, index, ')')) break;
        const item_beg = index.*;
        if (parseCommentNode(c.buf, index)) |n| {
            try children.append(c.gpa, n);
            continue;
        }

        const value = parseExpr(c, index);
        if (value) |node| {
            try children.append(c.gpa, node);
        } else |err| {
            try record(c, err, item_beg, index.*);
            resync(c.buf, index);
            if (index.* <= item_beg) break;
        }
        skipHorizontalWhitespace(c.buf, index);

        _ = try checkStrayAssign(c, index);
        if (consumeIf(c.buf, index, ',')) {
            skipHorizontalWhitespace(c.buf, index);
            if (consumeIf(c.buf, index, ')')) break;
            continue;
        }

        if (consumeIf(c.buf, index, ')')) break;
    }

    return finishList(c, .SExpr, children.items, false);
}

fn parseTuple(c: *Ctx, index: *usize) ParseError!ast.Node {
    try expectChar(c.buf, index, '{');

    var children = std.ArrayList(ast.Node).empty;
    defer children.deinit(c.gpa);

    var trailing_comma = false;

    skipWhitespace(c.buf, index);
    if (consumeIf(c.buf, index, '}')) {
        return finishList(c, .Tuple, children.items, false);
    }

    while (true) {
        skipHorizontalWhitespace(c.buf, index);
        if (parseNewlineNode(c.buf, index)) |n| {
            try children.append(c.gpa, n);
            continue;
        }
        skipWhitespace(c.buf, index);
        if (consumeIf(c.buf, index, '}')) break;
        const item_beg = index.*;
        if (parseCommentNode(c.buf, index)) |n| {
            try children.append(c.gpa, n);
            continue;
        }

        const value = parseExpr(c, index);
        if (value) |node| {
            try children.append(c.gpa, node);
        } else |err| {
            try record(c, err, item_beg, index.*);
            resync(c.buf, index);
            if (index.* <= item_beg) break;
        }
        skipWhitespace(c.buf, index);

        _ = try checkStrayAssign(c, index);
        if (consumeIf(c.buf, index, ',')) {
            trailing_comma = true;
            skipWhitespace(c.buf, index);
            if (consumeIf(c.buf, index, '}')) break;
            continue;
        }
        trailing_comma = false;

        if (consumeIf(c.buf, index, '}')) break;
    }

    return finishList(c, .Tuple, children.items, trailing_comma);
}

fn parseArray(c: *Ctx, index: *usize) ParseError!ast.Node {
    try expectChar(c.buf, index, '[');

    var children = std.ArrayList(ast.Node).empty;
    defer children.deinit(c.gpa);

    var trailing_comma = false;

    skipWhitespace(c.buf, index);
    if (consumeIf(c.buf, index, ']')) {
        return finishList(c, .Array, children.items, false);
    }

    while (true) {
        skipHorizontalWhitespace(c.buf, index);
        if (parseNewlineNode(c.buf, index)) |n| {
            try children.append(c.gpa, n);
            continue;
        }
        skipWhitespace(c.buf, index);
        if (consumeIf(c.buf, index, ']')) break;
        const item_beg = index.*;
        if (parseCommentNode(c.buf, index)) |n| {
            try children.append(c.gpa, n);
            continue;
        }

        const value = parseExpr(c, index);
        if (value) |node| {
            try children.append(c.gpa, node);
        } else |err| {
            try record(c, err, item_beg, index.*);
            resync(c.buf, index);
            if (index.* <= item_beg) break;
        }
        skipWhitespace(c.buf, index);

        _ = try checkStrayAssign(c, index);
        if (consumeIf(c.buf, index, ',')) {
            trailing_comma = true;
            skipWhitespace(c.buf, index);
            if (consumeIf(c.buf, index, ']')) break;
            continue;
        }
        trailing_comma = false;

        if (consumeIf(c.buf, index, ']')) break;
    }

    return finishList(c, .Array, children.items, trailing_comma);
}

/// parseLut parses a `{key => value, ...}` LUT. Cases are stored as
/// adjacent Node pairs; a comment is layout between cases and is stored as a
/// case whose two members are the same Comment node, so the printer can put
/// it back. Consumers that want values skip cases with a layout member.
fn parseLut(c: *Ctx, index: *usize) ParseError!ast.Node {
    try expectChar(c.buf, index, '{');

    var entries = std.ArrayList(ast.Case).empty;
    defer entries.deinit(c.gpa);

    var trailing_comma = false;
    while (true) {
        skipWhitespace(c.buf, index);
        if (parseCommentNode(c.buf, index)) |n| {
            try entries.append(c.gpa, .{ n, n });
            continue;
        }
        if (consumeIf(c.buf, index, '}')) break;

        const key_beg = index.*;
        const key = parseExpr(c, index);
        if (key) |k| {
            skipWhitespace(c.buf, index);
            try expectFatArrow(c.buf, index);

            skipWhitespace(c.buf, index);
            const val_beg = index.*;
            const value = parseExpr(c, index);
            if (value) |v| {
                try entries.append(c.gpa, .{ k, v });
            } else |err| {
                try record(c, err, val_beg, index.*);
                resync(c.buf, index);
                if (index.* <= val_beg) break;
            }
            skipWhitespace(c.buf, index);
        } else |err| {
            try record(c, err, key_beg, index.*);
            resync(c.buf, index);
            if (index.* <= key_beg) break;
        }

        if (consumeIf(c.buf, index, ',')) {
            trailing_comma = true;
            continue;
        }
        trailing_comma = false;
    }

    const beg = c.nodes.items.len;
    for (entries.items) |pair| {
        try c.append(pair[0]);
        try c.append(pair[1]);
    }
    return mkNode(.LUT, beg, c.nodes.items.len, trailing_comma);
}

/// parseLambda reads a `\` token. When the next value is an inputs list
/// `(name: Type, ...)` it is a Lambda: inputs, return type, body. Otherwise it
/// is a Lazy: an output type and a body (e.g. `\B32 { 1234 }`).
fn parseLambda(c: *Ctx, index: *usize) ParseError!ast.Node {
    if (index.* >= c.buf.len or c.buf[index.*] != '\\') return error.ExpectedLambda;
    index.* += 1;

    skipWhitespace(c.buf, index);
    // The removed brace form `\{name: Type}` is diagnosed with a pointer to
    // the replacement; a Lazy's output type never starts with `{`.
    if (index.* < c.buf.len and c.buf[index.*] == '{') {
        try record(c, error.RemovedLambdaInputs, index.*, index.* + 1);
        return error.RemovedLambdaInputs;
    }
    // A leading `(` is a lambda's inputs list; anything else is a Lazy's
    // output type.
    if (index.* >= c.buf.len or c.buf[index.*] != '(') {
        const out_type = try parseExpr(c, index);
        skipWhitespace(c.buf, index);
        const body = try parseLambdaBody(c, index);
        const beg = c.nodes.items.len;
        try c.append(out_type);
        try c.append(body);
        return mkNode(.Lazy, beg, c.nodes.items.len, false);
    }

    const input = try parseLambdaInputs(c, index);
    skipWhitespace(c.buf, index);
    const out_type = try parseExpr(c, index);
    skipWhitespace(c.buf, index);
    const body = try parseLambdaBody(c, index);

    const beg = c.nodes.items.len;
    try c.append(input);
    try c.append(out_type);
    try c.append(body);
    return mkNode(.Lambda, beg, c.nodes.items.len, false);
}

/// parseLambdaBody parses the body shared by Lambda and Lazy nodes. A
/// `{`-delimited body is a Spore block, except that a table with top-level
/// `=>` cases is a LUT body (a table-defined proc). Any other value is a bare
/// single-expression body, e.g. `\(x: B8) B8 x`.
fn parseLambdaBody(c: *Ctx, index: *usize) ParseError!ast.Node {
    if (index.* < c.buf.len and c.buf[index.*] == '{') {
        return switch (braceKind(c.buf, index.*)) {
            .lut => try parseLut(c, index),
            else => try parseSpore(c, index),
        };
    }
    return try parseExpr(c, index);
}

/// parseLambdaInputs parses a lambda's input list: `(name: Type, ...)`.
/// Inputs are `name: Type` pairs separated by required commas, with an
/// optional trailing comma; an empty list is `()`. The removed brace form
/// `\{name: Type}` is diagnosed with a pointer to the replacement.
fn parseLambdaInputs(c: *Ctx, index: *usize) ParseError!ast.Node {
    if (index.* >= c.buf.len) return error.ExpectedInputs;
    if (c.buf[index.*] == '{') {
        try record(c, error.RemovedLambdaInputs, index.*, index.* + 1);
        return error.RemovedLambdaInputs;
    }
    try expectChar(c.buf, index, '(');

    var pairs = std.ArrayList(ast.Input).empty;
    defer pairs.deinit(c.gpa);

    skipWhitespace(c.buf, index);
    if (consumeIf(c.buf, index, ')')) return finishInputs(c, pairs.items);

    while (true) {
        const item_beg = index.*;
        const name = parseValue(c, index) catch |err| {
            try record(c, err, item_beg, index.*);
            resync(c.buf, index);
            if (index.* <= item_beg) break;
            skipWhitespace(c.buf, index);
            if (consumeIf(c.buf, index, ',')) continue;
            if (consumeIf(c.buf, index, ')')) break;
            continue;
        };
        skipWhitespace(c.buf, index);
        expectChar(c.buf, index, ':') catch |err| {
            try record(c, err, index.*, index.* + 1);
            return err;
        };
        skipWhitespace(c.buf, index);
        const ty = parseValue(c, index) catch |err| {
            try record(c, err, index.*, index.*);
            return err;
        };
        try pairs.append(c.gpa, .{ name, ty });
        skipWhitespace(c.buf, index);

        // Commas are required between inputs; a trailing comma is allowed.
        if (consumeIf(c.buf, index, ',')) {
            skipWhitespace(c.buf, index);
            if (consumeIf(c.buf, index, ')')) break;
            continue;
        }
        if (consumeIf(c.buf, index, ')')) break;
        try record(c, error.MissingCommaInInputs, index.*, index.* + 1);
        return error.ExpectedInputs;
    }

    return finishInputs(c, pairs.items);
}

/// finishInputs appends an Inputs block's name/type nodes contiguously and
/// returns the Inputs Node referencing them, unappended.
fn finishInputs(c: *Ctx, pairs: []const ast.Input) ParseError!ast.Node {
    const beg = c.nodes.items.len;
    for (pairs) |pair| {
        try c.append(pair[0]);
        try c.append(pair[1]);
    }
    return mkNode(.Inputs, beg, c.nodes.items.len, false);
}

fn parseString(c: *Ctx, index: *usize) ParseError!ast.Node {
    const start = index.*;
    try expectQuotedString(c, index);
    return mkStringNode(start, index.*, false);
}

/// parseBacktickString parses a `` `...` `` raw string: every byte between
/// the backticks is the value, newlines and backslashes included. There is no
/// escape sequence, so a backtick cannot appear in the contents.
fn parseBacktickString(c: *Ctx, index: *usize) ParseError!ast.Node {
    const start = index.*;
    try expectBacktickString(c.buf, index);
    return mkStringNode(start, index.*, true);
}

fn parseCid(c: *Ctx, index: *usize) ParseError!ast.Node {
    const start = index.*;
    if (index.* >= c.buf.len or c.buf[index.*] != '@') return error.ExpectedCid;
    index.* += 1;

    const hex_start = index.*;
    while (index.* < c.buf.len and isHex(c.buf[index.*])) {
        index.* += 1;
    }

    const hex = c.buf[hex_start..index.*];
    if (hex.len != 64) return error.InvalidCidLength;
    if (index.* < c.buf.len and !isDelimiter(c.buf[index.*])) {
        return error.InvalidCid;
    }
    // The digits stay in the buffer; Union.CID decodes them.
    return mkNode(.CID, start, index.*, false);
}

/// parsePrim parses a `#name` primitive token. The AST makes no judgement
/// about whether the name denotes a real primitive; that is a semantic
/// concern (the compiler resolves names to its own Prim enum), so an unknown
/// `#name` parses fine and fails only when it is compiled.
fn parsePrim(c: *Ctx, index: *usize) ParseError!ast.Node {
    const start = index.*;
    if (index.* >= c.buf.len or c.buf[index.*] != '#') return error.ExpectedPrim;
    index.* += 1;

    // `#=>` is the pipeline primitive: a primitive whose name starts with a
    // non-symbol character. The token is consumed whole so the `=` and `>`
    // cannot be mistaken for an assignment or a LUT's fat arrow.
    if (index.* + 1 < c.buf.len and c.buf[index.*] == '=' and c.buf[index.* + 1] == '>') {
        index.* += 2;
        if (index.* < c.buf.len and !isDelimiter(c.buf[index.*])) return error.InvalidSymbol;
        return mkNode(.Prim, start, index.*, false);
    }

    if (index.* >= c.buf.len or !isSymbolStart(c.buf[index.*])) return error.ExpectedSymbol;
    index.* += 1;
    while (index.* < c.buf.len and isSymbolContinue(c.buf[index.*])) {
        index.* += 1;
    }

    if (index.* < c.buf.len and !isDelimiter(c.buf[index.*])) {
        return error.InvalidSymbol;
    }
    return mkNode(.Prim, start, index.*, false);
}

fn parseNumber(c: *Ctx, index: *usize) ParseError!ast.Node {
    const start = index.*;
    try consumeNumber(c.buf, index);
    return mkNode(.Number, start, index.*, false);
}

/// checkStrayAssign diagnoses an assignment appearing where only values
/// are allowed (tuples, arrays, s-exprs): those forms hold values, so
/// `{.a = 1, .b = 2}` produces one clear message instead of a cascade.
/// Returns true when a stray `=` was found (and the index resynced past
/// the statement's remainder).
fn checkStrayAssign(c: *Ctx, index: *usize) ParseError!bool {
    const save = index.*;
    skipHorizontalWhitespace(c.buf, index);
    if (index.* < c.buf.len and c.buf[index.*] == '=') {
        try record(c, error.AssignmentNotInBody, index.*, index.* + 1);
        resync(c.buf, index);
        return true;
    }
    index.* = save;
    return false;
}

fn skipWhitespace(buf: []const u8, index: *usize) void {
    while (index.* < buf.len) {
        switch (buf[index.*]) {
            ' ', '\t', '\n', '\r' => index.* += 1,
            else => return,
        }
    }
}

fn skipHorizontalWhitespace(buf: []const u8, index: *usize) void {
    while (index.* < buf.len) {
        switch (buf[index.*]) {
            ' ', '\t', '\r' => index.* += 1,
            else => return,
        }
    }
}

/// parseNewlineNode consumes a run of two or more newlines as a Newline
/// Node. Union.Newline is the length of the run.
fn parseNewlineNode(buf: []const u8, index: *usize) ?ast.Node {
    if (index.* + 1 >= buf.len) return null;
    if (buf[index.*] != '\n' or buf[index.* + 1] != '\n') return null;

    const start = index.*;
    while (index.* < buf.len and buf[index.*] == '\n') {
        index.* += 1;
    }
    return mkNode(.Newline, start, index.*, false);
}

/// parseCommentNode consumes a `//` comment and returns a Comment Node. The
/// Node's span includes the leading `//` and, when present, the trailing
/// newline; the newline byte is left unconsumed so an enclosing body can
/// still see it as a break between statements.
fn parseCommentNode(buf: []const u8, index: *usize) ?ast.Node {
    if (index.* + 1 >= buf.len) return null;
    if (buf[index.*] != '/' or buf[index.* + 1] != '/') return null;

    const start = index.*;
    index.* += 2;
    while (index.* < buf.len and buf[index.*] != '\n') {
        index.* += 1;
    }
    const end = if (index.* < buf.len) index.* + 1 else index.*;
    return mkNode(.Comment, start, end, false);
}

fn consumeIf(buf: []const u8, index: *usize, ch: u8) bool {
    if (index.* >= buf.len) return false;
    if (buf[index.*] != ch) return false;
    index.* += 1;
    return true;
}

fn expectChar(buf: []const u8, index: *usize, ch: u8) ParseError!void {
    if (index.* >= buf.len) return error.UnexpectedEnd;
    if (buf[index.*] != ch) return error.UnexpectedToken;
    index.* += 1;
}

/// expectFatArrow consumes the `=>` that joins a LUT case's key and value.
fn expectFatArrow(buf: []const u8, index: *usize) ParseError!void {
    if (index.* + 1 >= buf.len or buf[index.*] != '=' or buf[index.* + 1] != '>') {
        return error.ExpectedFatArrow;
    }
    index.* += 2;
}

fn isNumberStart(buf: []const u8, index: usize) bool {
    if (index >= buf.len) return false;
    const ch = buf[index];
    if (std.ascii.isDigit(ch)) return true;
    if (ch == '-' or ch == '+') {
        return index + 1 < buf.len and std.ascii.isDigit(buf[index + 1]);
    }
    return false;
}

/// record appends a Diagnostic describing `err` at the given source range.
/// OOM is re-raised rather than converted into a diagnostic.
fn record(c: *Ctx, err: anyerror, beg: usize, end: usize) ParseError!void {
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
        error.InvalidStringEscape => "invalid escape sequence in a string; use \\n, \\t, \\r, \\0, \\\\, \\\", \\xHH, or a backtick string for literal bytes",
        error.ExpectedNumber => "expected a number",
        error.UnexpectedCommaInBody => "unexpected comma in a body",
        error.ExpectedFatArrow => "expected '=>' between a lookup table's key and value",
        error.ExpectedInputs => "expected lambda inputs like (name: Type, ...)",
        error.RemovedLambdaInputs => "lambda inputs use (name: Type, ...); the {name: Type} form was removed",
        error.MissingCommaInInputs => "expected ',' between lambda inputs",
        error.AssignmentNotInBody => "assignments belong in a body: use newline-separated statements",
        else => "parse error",
    };
    const beg_pos = diag.lineColAt(c.buf, beg);
    const end_pos = diag.lineColAt(c.buf, end);
    try c.diags.append(c.gpa, .{
        .msg = msg,
        .beg = @intCast(beg),
        .end = @intCast(end),
        .line_beg = beg_pos.line,
        .col_beg = beg_pos.col,
        .line_end = end_pos.line,
        .col_end = end_pos.col,
    });
}

/// resync advances `index` past the malformed remainder of a value after a
/// parse error, stopping at a natural resume point: a comma, the closing
/// delimiter at the current nesting depth, or a newline. This lets the
/// enclosing collection loop recover and go on to record further
/// independent errors in the same file.
fn resync(buf: []const u8, index: *usize) void {
    var depth: usize = 0;
    while (index.* < buf.len) : (index.* += 1) {
        const ch = buf[index.*];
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

/// mkNode builds a Node from a tag and a source or node range.
fn mkNode(tag: ast.Tag, beg: usize, end: usize, trailing_comma: bool) ast.Node {
    return .{
        .beg = @intCast(beg),
        .end = @intCast(end),
        .tag = tag,
        .trailing_comma = trailing_comma,
        .backticks = false,
    };
}

/// mkStringNode builds a String node; backticks marks the raw (backtick
/// delimited) form.
fn mkStringNode(beg: usize, end: usize, backticks: bool) ast.Node {
    return .{
        .beg = @intCast(beg),
        .end = @intCast(end),
        .tag = .String,
        .trailing_comma = false,
        .backticks = backticks,
    };
}

/// braceKind classifies a `{`-delimited literal by its top-level content: a
/// `=>` at depth 0 makes a LUT, a `,` at depth 0 makes a Tuple, an
/// immediately-closed `{}` makes an empty Tuple, and any other content makes
/// a Spore.
const BraceKind = enum { lut, product, body };

fn braceKind(source: []const u8, brace_index: usize) BraceKind {
    var i = brace_index + 1;
    var depth: usize = 0;
    // quote is the delimiter of the string currently being scanned (0 when
    // outside one): both `"` and backtick strings hide their contents from
    // the kind scan. Only `"` strings have escapes; in a backtick string a
    // backslash is ordinary content.
    var quote: u8 = 0;
    var saw_content = false;

    while (i < source.len) : (i += 1) {
        const ch = source[i];

        if (quote != 0) {
            if (quote == '"' and ch == '\\') {
                if (i + 1 < source.len) {
                    i += 1;
                }
                continue;
            }
            if (ch == quote) {
                quote = 0;
            }
            continue;
        }

        // A comment is layout: a `:` or `,` inside it says nothing about the
        // brace's kind. Skip to the end of the line (the loop's own increment
        // consumes the newline on the next iteration).
        if (ch == '/' and i + 1 < source.len and source[i + 1] == '/') {
            i += 2;
            while (i < source.len and source[i] != '\n') : (i += 1) {}
            continue;
        }

        switch (ch) {
            '"', '`' => {
                quote = ch;
                saw_content = true;
            },
            '{', '[', '(' => {
                depth += 1;
                saw_content = true;
            },
            '}', ']', ')' => {
                if (depth == 0) {
                    // An immediately-closed brace is the empty Tuple; any
                    // content makes it a Spore.
                    return if (saw_content) .body else .product;
                }
                depth -= 1;
            },
            ':' => saw_content = true,
            '=' => {
                // A `=>` at depth 0 is a LUT case separator; a plain `=` is
                // an assignment inside a Spore.
                if (depth == 0 and i + 1 < source.len and source[i + 1] == '>') {
                    return .lut;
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

/// parenKind classifies a `(`-delimited group by its top-level content: a
/// plain `=` (not a `=>`) at depth 0 makes it a body — the parenthesized
/// multi-statement form, e.g. `(y = e y)` as a `#match` arm — while any
/// other content makes it a call (`(f x)`) or tuple. Unlike braces, a
/// parenthesized group defaults to a call because that is the common form.
const ParenKind = enum { body, call };

fn parenKind(source: []const u8, paren_index: usize) ParenKind {
    var i = paren_index + 1;
    var depth: usize = 0;
    // The delimiter of the string currently being scanned (0 outside one):
    // both `"` and backtick strings hide their contents from the scan.
    var quote: u8 = 0;

    while (i < source.len) : (i += 1) {
        const ch = source[i];

        if (quote != 0) {
            if (quote == '"' and ch == '\\') {
                if (i + 1 < source.len) {
                    i += 1;
                }
                continue;
            }
            if (ch == quote) {
                quote = 0;
            }
            continue;
        }

        // A comment is layout: an `=` inside it says nothing.
        if (ch == '/' and i + 1 < source.len and source[i + 1] == '/') {
            i += 2;
            while (i < source.len and source[i] != '\n') : (i += 1) {}
            continue;
        }

        switch (ch) {
            '"', '`' => quote = ch,
            '{', '[', '(' => depth += 1,
            '}', ']', ')' => {
                if (depth == 0) return .call;
                depth -= 1;
            },
            '=' => {
                // A `=>` is a LUT separator, not an assignment.
                if (depth == 0 and !(i + 1 < source.len and source[i + 1] == '>')) {
                    return .body;
                }
            },
            else => {},
        }
    }

    return .call;
}

fn isDelimiter(ch: u8) bool {
    return switch (ch) {
        ' ', '\t', '\n', '\r', ',', '{', '}', '[', ']', '(', ')', ':', '=', '\'' => true,
        else => false,
    };
}

fn isHex(ch: u8) bool {
    return std.ascii.isHex(ch);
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

/// expectQuotedString consumes a `"..."` string literal. A backslash escapes
/// the next byte (so `\"` does not terminate the string) and must begin one
/// of the language's escape sequences (see ast.escapeSeq). An unknown escape
/// is recorded as a diagnostic but does not stop the scan, so the string's
/// contents and the rest of the file still parse; the compiler fails the
/// file on the diagnostic before any string is decoded.
fn expectQuotedString(c: *Ctx, index: *usize) ParseError!void {
    const source = c.buf;
    if (index.* >= source.len or source[index.*] != '"') return error.ExpectedString;
    index.* += 1;

    while (index.* < source.len) {
        const ch = source[index.*];
        if (ch == '\\') {
            const esc_beg = index.*;
            if (index.* + 1 >= source.len) return error.UnterminatedString;
            index.* += 1;
            if (ast.escapeSeq(source[index.*..])) |e| {
                index.* += e.len;
            } else {
                try record(c, error.InvalidStringEscape, esc_beg, index.* + 1);
                // The escaped byte is ordinary content from here; `continue`
                // leaves it to the next iteration.
                continue;
            }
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

/// expectBacktickString consumes a `` `...` `` raw string literal: the scan
/// ends at the first backtick, and a newline is ordinary content.
fn expectBacktickString(source: []const u8, index: *usize) ParseError!void {
    if (index.* >= source.len or source[index.*] != '`') return error.ExpectedString;
    index.* += 1;

    while (index.* < source.len) {
        if (source[index.*] == '`') {
            index.* += 1;
            return;
        }
        index.* += 1;
    }

    return error.UnterminatedString;
}

/// consumeDigitRun consumes a run of digits and `_` separators. It reports
/// whether the run contained at least one digit; a run of only underscores is
/// not a number.
fn consumeDigitRun(source: []const u8, index: *usize) bool {
    return consumeRadixDigitRun(source, index, 10);
}

/// consumeRadixDigitRun is consumeDigitRun for a specific radix: binary for 2,
/// octal for 8, decimal for 10, and hexadecimal for 16. Digits outside the
/// radix are not consumed, so a malformed prefixed literal stops the token
/// there.
fn consumeRadixDigitRun(source: []const u8, index: *usize, comptime radix: u8) bool {
    var saw_digit = false;
    while (index.* < source.len) {
        const ch = source[index.*];
        const is_digit = switch (radix) {
            2 => ch == '0' or ch == '1',
            8 => ch >= '0' and ch <= '7',
            10 => std.ascii.isDigit(ch),
            16 => isHex(ch),
            else => unreachable,
        };
        if (is_digit) {
            saw_digit = true;
            index.* += 1;
        } else if (ch == '_') {
            index.* += 1;
        } else {
            break;
        }
    }
    return saw_digit;
}

fn consumeNumber(source: []const u8, index: *usize) ParseError!void {
    if (index.* >= source.len) return error.ExpectedNumber;

    if (source[index.*] == '-' or source[index.*] == '+') {
        index.* += 1;
    }

    // Radix-prefixed integers: `0b`/`0B` is binary, `0o`/`0O` is octal, and
    // `0x`/`0X` is hexadecimal. The prefix sits in the second position, right
    // after the `0`; the parser only lexes the token, while the compiler
    // parses its value in the radix named by the prefix.
    if (index.* + 1 < source.len and source[index.*] == '0') {
        switch (source[index.* + 1]) {
            'b', 'B' => {
                index.* += 2;
                if (!consumeRadixDigitRun(source, index, 2)) return error.ExpectedNumber;
                return;
            },
            'x', 'X' => {
                index.* += 2;
                if (!consumeRadixDigitRun(source, index, 16)) return error.ExpectedNumber;
                return;
            },
            'o', 'O' => {
                index.* += 2;
                if (!consumeRadixDigitRun(source, index, 8)) return error.ExpectedNumber;
                return;
            },
            else => {},
        }
    }

    var saw_digit = consumeDigitRun(source, index);

    if (index.* < source.len and source[index.*] == '.') {
        index.* += 1;
        if (consumeDigitRun(source, index)) saw_digit = true;
    }

    if (!saw_digit) return error.ExpectedNumber;

    if (index.* < source.len and (source[index.*] == 'e' or source[index.*] == 'E')) {
        index.* += 1;
        if (index.* < source.len and (source[index.*] == '+' or source[index.*] == '-')) {
            index.* += 1;
        }

        if (!consumeDigitRun(source, index)) return error.ExpectedNumber;
    }
}
