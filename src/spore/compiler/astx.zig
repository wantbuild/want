//! astx.zig holds the compiler-side helpers for working with the compact AST:
//! a Tree view over the buffer and node array, source-span recovery for
//! diagnostics, symbol/label helpers, and macro substitution.
//!
//! The Compiler parses every source (preamble and package files) through a
//! Builder, which concatenates the sources into one buffer and appends every
//! Node to one node array. That keeps leaf spans and node indexes valid across
//! files, so a Node copied by macro expansion needs no rebasing and every
//! compile function can thread a single Tree.
const std = @import("std");
const ast = @import("../ast.zig");
const parser = @import("../parser.zig");
const diag = @import("../diag.zig");
const Diagnostic = diag.Diagnostic;

pub const symbol_name_buf_len = 1024;

/// Span is a byte range in the Tree's buffer.
pub const Span = struct {
    beg: usize,
    end: usize,
};

/// Tree is a view of a parsed compilation: the buffer leaf nodes index and
/// the node array composite nodes index. It is a borrowed view: appending to
/// the Builder that produced it may invalidate the slices, so re-take the
/// view after any parse or expansion.
pub const Tree = struct {
    buf: []const u8,
    nodes: []const ast.Node,

    pub fn asUnion(self: Tree, node: ast.Node) ast.Union {
        return node.asUnion(self.buf, self.nodes);
    }

    pub fn spore(self: Tree, node: ast.Node) ast.Spore {
        return node.asUnion(self.buf, self.nodes).Spore;
    }

    pub fn inputs(self: Tree, node: ast.Node) ast.Inputs {
        return node.asUnion(self.buf, self.nodes).Inputs;
    }

    pub fn lambda(self: Tree, node: ast.Node) ast.Lambda {
        return node.asUnion(self.buf, self.nodes).Lambda;
    }

    /// stringValue returns the bytes a String node evaluates to: the raw
    /// contents for a backtick-delimited literal, or the escape-decoded
    /// contents of a double-quoted one. The result is owned by `alloc`.
    pub fn stringValue(self: Tree, alloc: std.mem.Allocator, node: ast.Node) ast.DecodeError![]u8 {
        const raw = node.asUnion(self.buf, self.nodes).String;
        if (node.backticks) return alloc.dupe(u8, raw);
        return ast.decodeStringEscapes(alloc, raw);
    }

    /// symbolText returns the text of a Symbol node.
    pub fn symbolText(self: Tree, node: ast.Node) ?[]const u8 {
        const u = node.asUnion(self.buf, self.nodes);
        return switch (u) {
            .Symbol => |s| s,
            else => null,
        };
    }

    /// joinDotPair writes a DotPair's segments joined with `.` into `out`,
    /// returning the written slice or null when it does not fit.
    pub fn joinDotPair(self: Tree, pair: ast.DotPair, out: []u8) ?[]const u8 {
        var len: usize = 0;
        if (!self.appendDotPair(pair[0], out, &len)) return null;
        if (len >= out.len) return null;
        out[len] = '.';
        len += 1;
        if (!self.appendDotPair(pair[1], out, &len)) return null;
        return out[0..len];
    }

    fn appendDotPair(self: Tree, node: ast.Node, out: []u8, len: *usize) bool {
        switch (node.asUnion(self.buf, self.nodes)) {
            .Symbol => |s| {
                if (len.* + s.len > out.len) return false;
                @memcpy(out[len.* .. len.* + s.len], s);
                len.* += s.len;
                return true;
            },
            .DotPair => |pair| {
                if (!self.appendDotPair(pair[0], out, len)) return false;
                if (len.* >= out.len) return false;
                out[len.*] = '.';
                len.* += 1;
                return self.appendDotPair(pair[1], out, len);
            },
            else => return false,
        }
    }

    /// symbolName returns the name a Symbol or DotPair node denotes, with a
    /// DotPair's joined form written into `buf`. Returns null for other nodes.
    pub fn symbolName(self: Tree, node: ast.Node, buf: []u8) ?[]const u8 {
        return switch (node.asUnion(self.buf, self.nodes)) {
            .Symbol => |s| s,
            .DotPair => |pair| self.joinDotPair(pair, buf),
            else => null,
        };
    }

    /// isExportDotPair reports whether a DotPair is the export form `.sym`:
    /// an empty first Symbol segment.
    pub fn isExportDotPair(self: Tree, pair: ast.DotPair) bool {
        const u = pair[0].asUnion(self.buf, self.nodes);
        return switch (u) {
            .Symbol => |s| s.len == 0,
            else => false,
        };
    }

    /// labelName returns the name a label denotes: the bare symbol itself, or
    /// a DotPair's last segment (a `.sym` export binds the local name `sym`).
    pub fn labelName(self: Tree, label: ast.Node) []const u8 {
        return switch (label.asUnion(self.buf, self.nodes)) {
            .Symbol => |s| s,
            .DotPair => |pair| self.labelName(pair[1]),
            else => "",
        };
    }

    /// labelKind classifies a label: `_` discards, a plain symbol binds a
    /// local, a `.sym` DotPair writes to the exports, and any other qualified
    /// label is an error (only the export namespace is writable).
    pub fn labelKind(self: Tree, label: ast.Node) LabelKind {
        return switch (label.asUnion(self.buf, self.nodes)) {
            .Symbol => |s| if (std.mem.eql(u8, s, "_")) .discard else .local,
            .DotPair => |pair| if (self.isExportDotPair(pair)) .@"export" else .qualifier_error,
            else => .qualifier_error,
        };
    }

    /// span returns the byte range of `node`'s source text, or null when it
    /// cannot be located. Composite spans are recovered from their children,
    /// using a cursor so empty literals can be found by their delimiters.
    pub fn span(self: Tree, node: ast.Node) ?Span {
        return self.spanAt(node, 0);
    }

    /// bindSpan returns the source range of an assignment statement: the
    /// label through the value.
    pub fn bindSpan(self: Tree, label: ast.Node, value: ast.Node) ?Span {
        var result = self.span(label);
        if (self.spanAt(value, if (result) |s| s.end else 0)) |s| {
            result = unionSpan(result, s);
        }
        return result;
    }

    /// diagSpan returns a node's source range as diagnostic offsets; {0, 0}
    /// when the node cannot be located.
    pub fn diagSpan(self: Tree, node: ast.Node) [2]u32 {
        const s = self.span(node) orelse return .{ 0, 0 };
        return .{ @intCast(s.beg), @intCast(s.end) };
    }

    /// diagBindSpan is diagSpan for an assignment statement.
    pub fn diagBindSpan(self: Tree, label: ast.Node, value: ast.Node) [2]u32 {
        const s = self.bindSpan(label, value) orelse return .{ 0, 0 };
        return .{ @intCast(s.beg), @intCast(s.end) };
    }

    /// nodesEqual reports whether two Nodes are structurally equal: every
    /// composite is equal when its children are, and leaves compare by their
    /// decoded payload. Number contents are normalized to their integer value
    /// when both parse (`1` and `01` are equal); string contents compare as
    /// raw text, so two literals that decode equal but are spelled with
    /// different escapes (or quote styles) are not equal here. Layout nodes
    /// compare by text, so callers that want to ignore layout skip them
    /// first.
    pub fn nodesEqual(self: Tree, a: ast.Node, b: ast.Node) bool {
        if (a.tag != b.tag) return false;
        const ua = a.asUnion(self.buf, self.nodes);
        const ub = b.asUnion(self.buf, self.nodes);
        return switch (ua) {
            .Fail => |s| std.mem.eql(u8, s, ub.Fail),
            .Newline => |n| n == ub.Newline,
            .Comment => |s| std.mem.eql(u8, s, ub.Comment),
            .Symbol => |s| std.mem.eql(u8, s, ub.Symbol),
            .Prim => |s| std.mem.eql(u8, s, ub.Prim),
            .String => |s| std.mem.eql(u8, s, ub.String),
            .Number => |s| numberEqual(s, ub.Number),
            .CID => |c| std.mem.eql(u8, &c.cid, &ub.CID.cid),
            .DotPair => |p| self.nodesEqual(p[0], ub.DotPair[0]) and
                self.nodesEqual(p[1], ub.DotPair[1]),
            .ColonPair => |p| self.nodesEqual(p[0], ub.ColonPair[0]) and
                self.nodesEqual(p[1], ub.ColonPair[1]),
            .Bind => |bind| self.nodesEqual(bind.label, ub.Bind.label) and
                self.nodesEqual(bind.value, ub.Bind.value),
            .SExpr => |cs| self.nodeListEqual(cs, ub.SExpr),
            .Tuple => |cs| self.nodeListEqual(cs, ub.Tuple),
            .Array => |cs| self.nodeListEqual(cs, ub.Array),
            .LUT => |cs| self.pairListEqual(cs, ub.LUT),
            .Inputs => |cs| self.pairListEqual(cs, ub.Inputs),
            .Lambda => |l| self.nodesEqual(l.input, ub.Lambda.input) and
                self.nodesEqual(l.out_type, ub.Lambda.out_type) and
                self.nodesEqual(l.body, ub.Lambda.body),
            .Lazy => |l| self.nodesEqual(l.out_type, ub.Lazy.out_type) and
                self.nodesEqual(l.body, ub.Lazy.body),
            .Spore => |s| self.sporeEqual(s, ub.Spore),
            .Quote => |q| self.nodesEqual(q.body, ub.Quote.body),
        };
    }

    fn nodeListEqual(self: Tree, a: []const ast.Node, b: []const ast.Node) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            if (!self.nodesEqual(x, y)) return false;
        }
        return true;
    }

    fn pairListEqual(self: Tree, a: []const [2]ast.Node, b: []const [2]ast.Node) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            if (!self.nodesEqual(x[0], y[0])) return false;
            if (!self.nodesEqual(x[1], y[1])) return false;
        }
        return true;
    }

    /// sporeEqual compares two Spore bodies element-wise, ignoring layout
    /// (Newline and Comment loose nodes) so formatting does not affect
    /// equality. Binds compare by label and value.
    fn sporeEqual(self: Tree, a: ast.Spore, b: ast.Spore) bool {
        var ia = ElementIterator{ .tree = self, .spore = a };
        var ib = ElementIterator{ .tree = self, .spore = b };
        while (true) {
            const ea = nextElementSkipLayout(&ia);
            const eb = nextElementSkipLayout(&ib);
            if (ea == null or eb == null) return ea == null and eb == null;
            switch (ea.?) {
                .loose => |na| switch (eb.?) {
                    .loose => |nb| {
                        if (!self.nodesEqual(na, nb)) return false;
                    },
                    .bind => return false,
                },
                .bind => |ba| switch (eb.?) {
                    .bind => |bb| {
                        if (!self.nodesEqual(ba.label, bb.label)) return false;
                        if (!self.nodesEqual(ba.value, bb.value)) return false;
                    },
                    .loose => return false,
                },
            }
        }
    }

    fn spanAt(self: Tree, node: ast.Node, hint: usize) ?Span {
        switch (node.tag) {
            .Fail, .Newline, .Comment, .Symbol, .Prim, .CID, .String, .Number => {
                return .{ .beg = node.beg, .end = node.end };
            },
            .DotPair => {
                const pair = node.asUnion(self.buf, self.nodes).DotPair;
                var result = self.childSpan(pair[0], hint);
                if (self.childSpan(pair[1], if (result) |s| s.end else hint)) |s| {
                    result = unionSpan(result, s);
                }
                return result;
            },
            .ColonPair => {
                const pair = node.asUnion(self.buf, self.nodes).ColonPair;
                var result = self.childSpan(pair[0], hint);
                if (self.childSpan(pair[1], if (result) |s| s.end else hint)) |s| {
                    result = unionSpan(result, s);
                }
                return result;
            },
            .SExpr => {
                return self.delimitedSpan(self.listSpan(node.asUnion(self.buf, self.nodes).SExpr, hint), '(', ')');
            },
            .Tuple => {
                return self.delimitedSpan(self.listSpan(node.asUnion(self.buf, self.nodes).Tuple, hint), '{', '}');
            },
            .Array => {
                return self.delimitedSpan(self.listSpan(node.asUnion(self.buf, self.nodes).Array, hint), '[', ']');
            },
            .LUT => {
                return self.delimitedSpan(self.rowsSpan(node.asUnion(self.buf, self.nodes).LUT, hint), '{', '}');
            },
            .Inputs => {
                return self.delimitedSpan(self.rowsSpan(node.asUnion(self.buf, self.nodes).Inputs, hint), '(', ')');
            },
            .Spore => {
                return self.delimitedSpan(self.sporeSpan(node.asUnion(self.buf, self.nodes).Spore, hint), '{', '}');
            },
            .Lambda => {
                const lam = node.asUnion(self.buf, self.nodes).Lambda;
                var cursor = hint;
                var result: ?Span = null;
                for ([3]ast.Node{ lam.input, lam.out_type, lam.body }) |child| {
                    if (self.childSpan(child, cursor)) |s| {
                        result = unionSpan(result, s);
                        cursor = s.end;
                    }
                }
                return result;
            },
            .Lazy => {
                const lazy = node.asUnion(self.buf, self.nodes).Lazy;
                var cursor = hint;
                var result: ?Span = null;
                for ([2]ast.Node{ lazy.out_type, lazy.body }) |child| {
                    if (self.childSpan(child, cursor)) |s| {
                        result = unionSpan(result, s);
                        cursor = s.end;
                    }
                }
                return result;
            },
            .Quote => {
                const q = node.asUnion(self.buf, self.nodes).Quote;
                const s = self.childSpan(q.body, hint) orelse return null;
                // Include the leading `'` when the child's span is anchored
                // in real source; a synthesized quote has none.
                if (s.beg > 0 and self.buf[s.beg - 1] == '\'') {
                    return .{ .beg = s.beg - 1, .end = s.end };
                }
                return s;
            },
            else => return null,
        }
    }

    fn childSpan(self: Tree, node: ast.Node, hint: usize) ?Span {
        return self.spanAt(node, hint) orelse self.locateEmpty(node, hint);
    }

    fn locateEmpty(self: Tree, node: ast.Node, hint: usize) ?Span {
        const open: u8 = switch (node.tag) {
            .SExpr, .Inputs => '(',
            .Tuple, .LUT, .Spore => '{',
            .Array => '[',
            else => return null,
        };
        const close: u8 = switch (open) {
            '(' => ')',
            '{' => '}',
            '[' => ']',
            else => unreachable,
        };
        var i = hint;
        while (i < self.buf.len and (isSpace(self.buf[i]) or self.buf[i] == ',' or self.buf[i] == '=' or self.buf[i] == '>' or self.buf[i] == ':')) i += 1;
        if (i >= self.buf.len or self.buf[i] != open) return null;
        var j = i + 1;
        while (j < self.buf.len and isSpace(self.buf[j])) j += 1;
        if (j >= self.buf.len or self.buf[j] != close) return null;
        return .{ .beg = i, .end = j + 1 };
    }

    fn listSpan(self: Tree, children: []const ast.Node, hint: usize) ?Span {
        var cursor = hint;
        var result: ?Span = null;
        for (children) |child| {
            if (self.childSpan(child, cursor)) |s| {
                result = unionSpan(result, s);
                cursor = s.end;
            }
        }
        return result;
    }

    fn rowsSpan(self: Tree, rows: []const ast.Row, hint: usize) ?Span {
        var cursor = hint;
        var result: ?Span = null;
        for (rows) |row| {
            for (row) |member| {
                if (self.childSpan(member, cursor)) |s| {
                    result = unionSpan(result, s);
                    cursor = s.end;
                }
            }
        }
        return result;
    }

    fn sporeSpan(self: Tree, body: ast.Spore, hint: usize) ?Span {
        var cursor = hint;
        var result: ?Span = null;
        var it = ElementIterator{ .tree = self, .spore = body };
        while (it.next()) |elem| {
            switch (elem) {
                .loose => |n| {
                    if (self.childSpan(n, cursor)) |s| {
                        result = unionSpan(result, s);
                        cursor = s.end;
                    }
                },
                .bind => |b| {
                    for ([2]ast.Node{ b.label, b.value }) |member| {
                        if (self.childSpan(member, cursor)) |s| {
                            result = unionSpan(result, s);
                            cursor = s.end;
                        }
                    }
                },
            }
        }
        return result;
    }

    fn delimitedSpan(self: Tree, content: ?Span, open: u8, close: u8) ?Span {
        const c = content orelse return null;
        var beg = c.beg;
        while (beg > 0 and isSpace(self.buf[beg - 1])) beg -= 1;
        if (beg == 0 or self.buf[beg - 1] != open) return c;
        var end = c.end;
        while (end < self.buf.len and (isSpace(self.buf[end]) or self.buf[end] == ',')) end += 1;
        if (end >= self.buf.len or self.buf[end] != close) return c;
        return .{ .beg = beg - 1, .end = end + 1 };
    }
};

pub const LabelKind = enum { discard, local, @"export", qualifier_error };

fn unionSpan(a: ?Span, b: ?Span) ?Span {
    if (a) |x| {
        if (b) |y| return .{ .beg = @min(x.beg, y.beg), .end = @max(x.end, y.end) };
        return x;
    }
    return b;
}

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

/// ElementIterator walks a Spore's elements. A bind occupies three child
/// Nodes (the .Bind node, its label, and its value); a loose statement is one
/// Node.
pub const ElementIterator = struct {
    tree: Tree,
    spore: ast.Spore,
    i: u32 = 0,

    pub fn next(self: *ElementIterator) ?ast.Spore.Element {
        if (self.i >= self.spore.nodes.len) return null;
        const elem = self.spore.get(self.i);
        switch (elem) {
            .bind => self.i += 3,
            .loose => self.i += 1,
        }
        return elem;
    }
};

/// nextElementSkipLayout returns the next non-layout element of a Spore, or
/// null at the end. Layout loose nodes (Newline and Comment) are skipped so
/// two bodies that differ only in formatting compare equal.
fn nextElementSkipLayout(it: *ElementIterator) ?ast.Spore.Element {
    while (it.next()) |elem| {
        switch (elem) {
            .loose => |n| if (ast.isLayout(n)) continue else return elem,
            .bind => return elem,
        }
    }
    return null;
}

/// isNumeral reports whether `s` is a plain numeral: digits with optional `_`
/// separators. Signs, radix prefixes, fractions, and exponents are excluded.
pub fn isNumeral(s: []const u8) bool {
    var saw_digit = false;
    for (s) |ch| {
        if (std.ascii.isDigit(ch)) {
            saw_digit = true;
        } else if (ch != '_') {
            return false;
        }
    }
    return saw_digit;
}

/// parseInt parses an integer literal, ignoring `_` digit separators. Number
/// literals stay as raw source text in the AST, so the separators must be
/// removed before std.fmt.parseInt sees the value.
pub fn parseInt(comptime T: type, s: []const u8, base: u8) !T {
    if (std.mem.indexOfScalar(u8, s, '_') == null) {
        return std.fmt.parseInt(T, s, base);
    }

    // A literal that does not fit this buffer cannot fit any integer type we
    // parse into, so overflow is the correct outcome for it.
    var buf: [256]u8 = undefined;
    if (s.len > buf.len) return error.Overflow;

    var n: usize = 0;
    for (s) |ch| {
        if (ch == '_') continue;
        buf[n] = ch;
        n += 1;
    }
    return std.fmt.parseInt(T, buf[0..n], base);
}

/// numberEqual compares two Number literals by their integer value when both
/// parse in base 0, falling back to text equality otherwise (fractions and
/// malformed forms). This normalizes `1` and `01`.
fn numberEqual(a: []const u8, b: []const u8) bool {
    const va = parseInt(u64, a, 0) catch return std.mem.eql(u8, a, b);
    const vb = parseInt(u64, b, 0) catch return std.mem.eql(u8, a, b);
    return va == vb;
}

/// Source records one parsed source's position in the Builder's unified
/// buffer: the byte offset it starts at and the name used for location
/// strings. Names are borrowed from the caller.
const Source = struct {
    base: u32,
    name: []const u8,
};

/// Builder owns the unified buffer and node array for a compile. Sources are
/// concatenated into `buf` and parsed into `nodes`, so leaf spans and node
/// indexes stay valid across files; macro expansion appends to the same node
/// array.
pub const Builder = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8),
    nodes: std.ArrayList(ast.Node),
    /// sources records each parsed source's base offset in `buf` and its
    /// name, in append order (bases increase). It lets a byte offset be
    /// turned back into a `name:line:col` location.
    sources: std.ArrayListUnmanaged(Source) = .empty,

    pub fn init(gpa: std.mem.Allocator) Builder {
        return .{
            .gpa = gpa,
            .buf = .empty,
            .nodes = .empty,
        };
    }

    pub fn deinit(self: *Builder) void {
        self.buf.deinit(self.gpa);
        self.nodes.deinit(self.gpa);
        self.sources.deinit(self.gpa);
    }

    pub fn tree(self: *const Builder) Tree {
        return .{ .buf = self.buf.items, .nodes = self.nodes.items };
    }

    /// addSource parses `name`'s `source` and appends its nodes to the tree,
    /// shifting the new leaf spans and diagnostics by the source's offset in
    /// the unified buffer. The root node is returned.
    pub fn addSource(self: *Builder, name: []const u8, source: []const u8, diags: *std.ArrayList(Diagnostic)) !ast.Node {
        const base = self.buf.items.len;
        try self.sources.append(self.gpa, .{ .base = @intCast(base), .name = name });
        try self.buf.appendSlice(self.gpa, source);
        const node_base = self.nodes.items.len;
        const diag_base = diags.items.len;
        try parser.parse(self.gpa, self.buf.items[base..], &self.nodes, diags);
        for (self.nodes.items[node_base..]) |*node| {
            if (!isBufBased(node.tag)) continue;
            node.beg = @intCast(@as(usize, node.beg) + base);
            node.end = @intCast(@as(usize, node.end) + base);
        }
        for (diags.items[diag_base..]) |*d| {
            d.beg = @intCast(@as(usize, d.beg) + base);
            d.end = @intCast(@as(usize, d.end) + base);
        }
        return self.nodes.items[self.nodes.items.len - 1];
    }

    /// addText appends raw `bytes` to the unified buffer and records them as
    /// a synthetic source named `name`, returning the byte offset they start
    /// at. It is how decoded ASTs (see astvalue.zig) and synthesized nodes
    /// (macro expansion, #apply wrapping) get leaf text into the tree: the
    /// text is not parsed, so no nodes are appended.
    pub fn addText(self: *Builder, name: []const u8, bytes: []const u8) !u32 {
        const base: u32 = @intCast(self.buf.items.len);
        try self.sources.append(self.gpa, .{ .base = base, .name = name });
        try self.buf.appendSlice(self.gpa, bytes);
        return base;
    }

    /// Located is a resolved source span in one of the Builder's sources.
    pub const Located = struct {
        name: []const u8,
        contents: []const u8,
        line_beg: u32,
        col_beg: u32,
        line_end: u32,
        col_end: u32,
    };

    /// locate resolves a unified-buffer byte range to the source file it
    /// belongs to and 1-based start/end positions within that file.
    pub fn locate(self: *const Builder, beg: u32, end: u32) Located {
        if (self.sources.items.len == 0) {
            return .{ .name = "", .contents = "", .line_beg = 1, .col_beg = 1, .line_end = 1, .col_end = 1 };
        }
        var idx: usize = 0;
        for (self.sources.items, 0..) |s, i| {
            if (s.base > beg) break;
            idx = i;
        }
        const s = self.sources.items[idx];
        const source_end = if (idx + 1 < self.sources.items.len)
            @as(usize, self.sources.items[idx + 1].base)
        else
            self.buf.items.len;
        const contents = self.buf.items[s.base..source_end];
        const beg_off = @min(@as(usize, beg), @as(usize, s.base) + contents.len);
        const beg_rel = beg_off - s.base;
        const end_off = @min(@max(@as(usize, end), beg_off), @as(usize, s.base) + contents.len);
        const end_rel = end_off - s.base;
        const bp = diag.lineColAt(contents, beg_rel);
        const ep = diag.lineColAt(contents, end_rel);
        return .{
            .name = s.name,
            .contents = contents,
            .line_beg = bp.line,
            .col_beg = bp.col,
            .line_end = ep.line,
            .col_end = ep.col,
        };
    }

    /// location formats the source location of the byte `offset` in the
    /// unified buffer as `name:line:col` (1-based line and column). The
    /// name is the last source starting at or before the offset; a script
    /// compiled under the empty file name yields `:line:col`. The returned
    /// string is owned by `alloc`.
    pub fn location(self: *const Builder, alloc: std.mem.Allocator, offset: u32) ![]u8 {
        var base: usize = 0;
        var name: []const u8 = "";
        for (self.sources.items) |s| {
            if (s.base > offset) break;
            base = s.base;
            name = s.name;
        }
        const end = @min(@as(usize, offset), self.buf.items.len);
        var line: usize = 1;
        var line_start: usize = base;
        var i: usize = base;
        while (i < end) : (i += 1) {
            if (self.buf.items[i] == '\n') {
                line += 1;
                line_start = i + 1;
            }
        }
        return std.fmt.allocPrint(alloc, "{s}:{d}:{d}", .{ name, line, end - line_start + 1 });
    }
};

fn isBufBased(tag: ast.Tag) bool {
    return switch (tag) {
        .Fail, .Newline, .Comment, .Symbol, .Prim, .CID, .String, .Number => true,
        else => false,
    };
}

/// substitute deep-copies `node`, replacing every Symbol that names one of
/// `params` with the corresponding `args` node. Leaf nodes are reused (their
/// spans are already in the shared buffer); composites are rebuilt in the
/// builder's node array. The returned node is the substituted value.
pub fn substitute(b: *Builder, params: []const ast.Node, args: []const ast.Node, node: ast.Node) anyerror!ast.Node {
    // The recursion appends to the builder's node array, so the caller's
    // `params`/`args` slices (which may themselves point into that array)
    // must be copied before any substitute call can reallocate it. Macro
    // trees are small, so the copy is bounded by the macro's size.
    const stable_params = try b.gpa.dupe(ast.Node, params);
    defer b.gpa.free(stable_params);
    const stable_args = try b.gpa.dupe(ast.Node, args);
    defer b.gpa.free(stable_args);
    return substituteStable(b, stable_params, stable_args, node);
}

fn substituteStable(b: *Builder, params: []const ast.Node, args: []const ast.Node, node: ast.Node) anyerror!ast.Node {
    const tree = b.tree();
    switch (node.tag) {
        .Symbol => {
            const name = tree.asUnion(node).Symbol;
            for (params, args) |p, a| {
                const param_name = switch (tree.asUnion(p)) {
                    .Symbol => |s| s,
                    else => continue,
                };
                if (std.mem.eql(u8, param_name, name)) {
                    return substituteStable(b, params, args, a);
                }
            }
            return node;
        },
        .DotPair => {
            const pair = tree.asUnion(node).DotPair;
            const left = try substituteStable(b, params, args, pair[0]);
            const right = try substituteStable(b, params, args, pair[1]);
            return finishPair(b, .DotPair, left, right);
        },
        .ColonPair => {
            const pair = tree.asUnion(node).ColonPair;
            const left = try substituteStable(b, params, args, pair[0]);
            const right = try substituteStable(b, params, args, pair[1]);
            return finishPair(b, .ColonPair, left, right);
        },
        .SExpr, .Tuple, .Array => {
            const children = switch (node.asUnion(tree.buf, tree.nodes)) {
                .SExpr => |c| c,
                .Tuple => |c| c,
                .Array => |c| c,
                else => unreachable,
            };
            // Substituting a child appends to the builder's node array, which
            // can reallocate `children` (a slice into it). Keep an owned copy.
            const kids = try b.gpa.dupe(ast.Node, children);
            defer b.gpa.free(kids);
            var out = std.ArrayList(ast.Node).empty;
            defer out.deinit(b.gpa);
            for (kids) |child| {
                try out.append(b.gpa, try substituteStable(b, params, args, child));
            }
            return finishList(b, node.tag, out.items);
        },
        .Spore => {
            const spore = tree.asUnion(node).Spore;
            // Substituting a bind appends to the builder's node array, which
            // can reallocate the Spore's child range. Copy the range first; a
            // Bind's child indexes are relative to the range start, so the
            // copied Spore decodes the same way.
            const stable_nodes = try b.gpa.dupe(ast.Node, spore.nodes);
            defer b.gpa.free(stable_nodes);
            const stable = ast.Spore{ .nodes = stable_nodes };
            var elems = std.ArrayList(ast.Node).empty;
            defer elems.deinit(b.gpa);
            var it = ElementIterator{ .tree = tree, .spore = stable };
            while (it.next()) |elem| {
                switch (elem) {
                    .loose => |n| try elems.append(b.gpa, try substituteStable(b, params, args, n)),
                    .bind => |bind| {
                        const label = try substituteStable(b, params, args, bind.label);
                        const value = try substituteStable(b, params, args, bind.value);
                        try appendBind(&elems, b.gpa, label, value);
                    },
                }
            }
            return finishList(b, .Spore, elems.items);
        },
        .LUT, .Inputs => {
            const rows = switch (node.asUnion(tree.buf, tree.nodes)) {
                .LUT => |r| r,
                .Inputs => |r| r,
                else => unreachable,
            };
            // As above: substituting a row appends to the node array, so the
            // row slice must be copied before it is walked.
            const stable_rows = try b.gpa.alloc(ast.Row, rows.len);
            defer b.gpa.free(stable_rows);
            @memcpy(stable_rows, rows);
            var out = std.ArrayList(ast.Node).empty;
            defer out.deinit(b.gpa);
            for (stable_rows) |row| {
                try out.append(b.gpa, try substituteStable(b, params, args, row[0]));
                try out.append(b.gpa, try substituteStable(b, params, args, row[1]));
            }
            return finishList(b, node.tag, out.items);
        },
        .Lambda => {
            const lambda = tree.asUnion(node).Lambda;
            const input = try substituteStable(b, params, args, lambda.input);
            const out_type = try substituteStable(b, params, args, lambda.out_type);
            const body = try substituteStable(b, params, args, lambda.body);
            return finishList(b, .Lambda, &.{ input, out_type, body });
        },
        .Lazy => {
            const lazy = tree.asUnion(node).Lazy;
            const out_type = try substituteStable(b, params, args, lazy.out_type);
            const body = try substituteStable(b, params, args, lazy.body);
            return finishList(b, .Lazy, &.{ out_type, body });
        },
        // A quote is data, not code: macro parameters do not substitute into
        // it. Replacing a parameter inside a quote needs an explicit splice
        // (not implemented yet), so the node is shared unchanged.
        .Quote => return node,
        else => return node,
    }
}

/// finishList appends `children` contiguously and returns the composite node
/// referencing them.
pub fn finishList(self: *Builder, tag: ast.Tag, children: []const ast.Node) anyerror!ast.Node {
    const beg = self.nodes.items.len;
    try self.nodes.appendSlice(self.gpa, children);
    return makeNode(tag, beg, self.nodes.items.len, false);
}

fn finishPair(self: *Builder, tag: ast.Tag, left: ast.Node, right: ast.Node) anyerror!ast.Node {
    return finishList(self, tag, &.{ left, right });
}

/// appendBind lays a bind out in a Spore's element list: the .Bind node, its
/// label, and its value, with the Bind node's indexes relative to the Spore's
/// child range.
pub fn appendBind(elems: *std.ArrayList(ast.Node), gpa: std.mem.Allocator, label: ast.Node, value: ast.Node) anyerror!void {
    const rel: u32 = @intCast(elems.items.len);
    try elems.append(gpa, .{ .beg = rel + 1, .end = rel + 3, .tag = .Bind, .trailing_comma = false, .backticks = false });
    try elems.append(gpa, label);
    try elems.append(gpa, value);
}

pub fn makeNode(tag: ast.Tag, beg: usize, end: usize, trailing_comma: bool) ast.Node {
    return .{
        .beg = @intCast(beg),
        .end = @intCast(end),
        .tag = tag,
        .trailing_comma = trailing_comma,
        .backticks = false,
    };
}
