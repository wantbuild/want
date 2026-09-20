const std = @import("std");
const ast_mod = @import("ast.zig");

/// printAST renders `ast` into its canonical Spore text. The result ends with
/// exactly one trailing newline (an empty file stays empty).
pub fn printAST(writer: *std.Io.Writer, ast: ast_mod.AST) anyerror!void {
    return printASTSrc(writer, ast, null);
}

/// printASTSrc is printAST with the original source available. The source lets
/// the printer tell an end-of-line comment from one on its own line, so
/// trailing comments stay attached to the element they follow.
pub fn printASTSrc(writer: *std.Io.Writer, ast: ast_mod.AST, src: ?[]const u8) anyerror!void {
    var p = Printer{ .w = writer, .src = src };
    switch (ast.parsed) {
        .Body => |body| {
            if (body.len == 0) return;
            try p.writeBodyStatements(body);
            try writer.writeByte('\n');
        },
        else => {
            try p.writeNode(ast);
            try writer.writeByte('\n');
        },
    }
}

/// BodyKind selects how a Body is laid out. The same brace syntax means
/// different things in different positions (a module, a lambda body, a struct
/// literal, ...), and that changes when it stays on one line.
const BodyKind = enum {
    /// A whole file: always one statement per line.
    module,
    /// A lambda or lazy body: vertical unless its only statement is an atom.
    lambda,
    /// A brace literal in argument position (a `#Struct`/`#TaggedUnion` body,
    /// or the body argument of an S-expr): vertical once it has more than one
    /// statement.
    block,
    /// A brace literal in value position: stays inline unless a child forces a
    /// break (a comment, blank line, or a forcing sub-expression).
    value,
};

const Printer = struct {
    w: *std.Io.Writer,
    src: ?[]const u8,
    indent: usize = 0,
    /// measuring is set while rendering a candidate one-line list: nested
    /// lists must not re-measure (or they would recurse), so they inline.
    measuring: bool = false,

    const indent_width = 4;
    /// max_inline is the widest an array or tuple may be before it is broken
    /// onto one element per line, when it has no trailing comma.
    const max_inline = 160;

    fn writeIndent(self: *Printer) anyerror!void {
        var i: usize = 0;
        while (i < self.indent * indent_width) : (i += 1) try self.w.writeByte(' ');
    }

    /// writeContinuationIndent indents a wrapped S-expr argument one level
    /// deeper than the expression's own line.
    fn writeContinuationIndent(self: *Printer) anyerror!void {
        const n = (self.indent + 1) * indent_width;
        var i: usize = 0;
        while (i < n) : (i += 1) try self.w.writeByte(' ');
    }

    /// writeBreaks emits `count` line breaks followed by the continuation
    /// indent, so the next token starts on a fresh wrapped line.
    fn writeBreaks(self: *Printer, count: usize) anyerror!void {
        var i: usize = 0;
        while (i < count) : (i += 1) try self.w.writeByte('\n');
        try self.writeContinuationIndent();
    }

    fn writeBodyNode(self: *Printer, node: ast_mod.AST, kind: BodyKind) anyerror!void {
        switch (node.parsed) {
            .Body => |body| {
                if (kind == .lambda) {
                    try self.writeBodyLayout(body, self.lambdaBodyVertical(node, body));
                } else {
                    try self.writeBody(body, kind);
                }
            },
            else => try self.writeNode(node),
        }
    }

    /// lambdaBodyVertical reports whether a lambda/lazy body is laid out as a
    /// block. A multi-statement body always is; a single-statement body keeps
    /// the author's choice: it stays inline only when the source braces were on
    /// one line.
    fn lambdaBodyVertical(self: *Printer, node: ast_mod.AST, body: ast_mod.AST.Body) bool {
        if (countStatements(body) > 1) return true;
        if (statementsForce(body)) return true;
        if (self.src) |src| {
            if (node.beg <= node.end and node.end <= src.len) {
                for (src[node.beg..node.end]) |ch| {
                    if (ch == '\n') return true;
                }
                return false;
            }
        }
        // No source available: fall back to a single atom being the only
        // inline form.
        if (body.len != 1) return true;
        return switch (body[0]) {
            .single => |n| !isAtom(n.*),
            .assign => true,
        };
    }

    fn writeBody(self: *Printer, body: ast_mod.AST.Body, kind: BodyKind) anyerror!void {
        try self.writeBodyLayout(body, bodyIsVertical(body, kind));
    }

    fn writeBodyLayout(self: *Printer, body: ast_mod.AST.Body, vertical: bool) anyerror!void {
        if (!vertical) {
            try self.writeInlineBody(body);
            return;
        }
        try self.w.writeByte('{');
        if (body.len == 0) {
            try self.w.writeByte('}');
            return;
        }
        try self.w.writeByte('\n');
        self.indent += 1;
        try self.writeBodyStatements(body);
        self.indent -= 1;
        try self.w.writeByte('\n');
        try self.writeIndent();
        try self.w.writeByte('}');
    }

    fn writeInlineBody(self: *Printer, body: ast_mod.AST.Body) anyerror!void {
        try self.w.writeByte('{');
        var first = true;
        for (body) |elem| {
            switch (elem) {
                .single => |n| switch (n.parsed) {
                    .Newline, .Comment => continue,
                    else => {
                        if (!first) try self.w.writeByte(' ');
                        try self.writeNode(n.*);
                        first = false;
                    },
                },
                .assign => |a| {
                    if (!first) try self.w.writeByte(' ');
                    try writeLabel(self.w, a.label);
                    try self.w.writeAll(" = ");
                    try self.writeNode(a.value);
                    first = false;
                },
            }
        }
        try self.w.writeByte('}');
    }

    fn writeBodyStatements(self: *Printer, body: ast_mod.AST.Body) anyerror!void {
        const pads = try std.heap.page_allocator.alloc(usize, body.len);
        defer std.heap.page_allocator.free(pads);
        @memset(pads, 0);
        self.computePads(body, pads);

        var first = true;
        var blank = false;
        var i: usize = 0;
        while (i < body.len) {
            const elem = body[i];
            switch (elem) {
                .single => |n| switch (n.parsed) {
                    .Newline => {
                        blank = true;
                        i += 1;
                        continue;
                    },
                    .Comment => {
                        if (self.isTrailingComment(body, i) and !first) {
                            try self.w.writeByte(' ');
                            try self.w.writeAll(trimComment(n.parsed.Comment));
                            i += 1;
                            continue;
                        }
                        if (!first) try self.w.writeAll(if (blank) "\n\n" else "\n");
                        blank = false;
                        try self.writeIndent();
                        try self.w.writeAll(trimComment(n.parsed.Comment));
                        first = false;
                        i += 1;
                        continue;
                    },
                    else => {
                        // The body's value expression gets a blank line before
                        // it, to set the result apart from the setup.
                        if (!first) try self.w.writeAll("\n\n");
                        blank = false;
                        try self.writeIndent();
                        try self.writeNode(n.*);
                        first = false;
                        i += 1;
                        continue;
                    },
                },
                .assign => |a| {
                    if (!first) try self.w.writeAll(if (blank) "\n\n" else "\n");
                    blank = false;
                    try self.writeIndent();
                    try writeLabel(self.w, a.label);
                    if (isUnderscore(a.label)) {
                        try self.w.writeAll(" = ");
                    } else {
                        const llen = labelLen(a.label);
                        var pad = pads[i] - llen;
                        while (pad > 0) : (pad -= 1) try self.w.writeByte(' ');
                        try self.w.writeAll(" = ");
                    }
                    try self.writeNode(a.value);
                    first = false;
                    i += 1;
                    continue;
                },
            }
        }
    }

    /// computePads fills `pads[i]` with the alignment width of the contiguous
    /// run of assignments element `i` belongs to. `_ = expr` is exempt (width
    /// 0) but does not split a run; end-of-line comments do not split a run
    /// either. Any other element ends the run.
    fn computePads(self: *Printer, body: ast_mod.AST.Body, pads: []usize) void {
        var i: usize = 0;
        while (i < body.len) {
            if (!isAssign(body[i])) {
                i += 1;
                continue;
            }
            var j = i;
            var maxw: usize = 0;
            while (j < body.len) {
                if (isAssign(body[j])) {
                    const a = body[j].assign;
                    if (!isUnderscore(a.label)) maxw = @max(maxw, labelLen(a.label));
                    j += 1;
                    continue;
                }
                if (self.isTrailingComment(body, j)) {
                    j += 1;
                    continue;
                }
                break;
            }
            var k = i;
            while (k < j) : (k += 1) {
                if (isAssign(body[k]) and !isUnderscore(body[k].assign.label)) pads[k] = maxw;
            }
            i = j;
        }
    }

    fn isTrailingComment(self: *Printer, body: ast_mod.AST.Body, i: usize) bool {
        if (i == 0) return false;
        const src = self.src orelse return false;
        const text = switch (body[i]) {
            .single => |n| switch (n.parsed) {
                .Comment => |c| c,
                else => return false,
            },
            .assign => return false,
        };
        const prev = body[i - 1];
        const prev_end: usize = switch (prev) {
            .assign => |a| a.end,
            .single => |n| switch (n.parsed) {
                .Newline, .Comment => return false,
                else => n.end,
            },
        };
        const node_end: usize = body[i].single.end;
        if (node_end < text.len) return false;
        const comment_start = node_end - text.len;
        if (comment_start < prev_end or comment_start > src.len) return false;
        for (src[prev_end..comment_start]) |ch| {
            if (ch == '\n') return false;
        }
        return true;
    }

    fn writeNode(self: *Printer, node: ast_mod.AST) anyerror!void {
        switch (node.parsed) {
            .SExpr => |children| try self.writeSExpr(node, children),
            .Tuple => |nodes| try self.writeCommaList(node, '{', '}', nodes),
            .Array => |nodes| try self.writeCommaList(node, '[', ']', nodes),
            .Table => |table| try self.writeTable(table, '{', '}'),
            .Inputs => |rows| try self.writeInputs(rows),
            .Body => |body| try self.writeBody(body, .value),
            .Lambda => |children| {
                try self.w.writeByte('\\');
                try self.writeNode(children[0]);
                try self.w.writeByte(' ');
                try self.writeNode(children[1]);
                try self.w.writeByte(' ');
                try self.writeBodyNode(children[2], .lambda);
            },
            .Lazy => |children| {
                try self.w.writeByte('~');
                try self.writeNode(children[0]);
                try self.w.writeByte(' ');
                try self.writeBodyNode(children[1], .lambda);
            },
            .CID => |cid| {
                try self.w.writeByte('@');
                for (cid.cid) |byte| try self.w.print("{x:0>2}", .{byte});
            },
            .Prim => |prim| {
                try self.w.writeByte('#');
                try self.w.writeAll(prim);
            },
            .Symbol => |symbol| try self.w.writeAll(symbol),
            .QSymbol => |parts| try self.writeSymbolJoin(parts),
            .String => |string| {
                try self.w.writeByte('"');
                try self.w.writeAll(string);
                try self.w.writeByte('"');
            },
            .Number => |number| try self.w.writeAll(number),
            .Comment => |comment| try self.w.writeAll(trimComment(comment)),
            .Newline => try self.w.writeByte('\n'),
        }
    }

    /// writeSExpr reproduces the author's line breaks inside an S-expr: the
    /// number of newlines in the source between consecutive arguments becomes
    /// the number of emitted breaks, so the formatter never decides where to
    /// split (or join) a call. Without the source it falls back to one line.
    fn writeSExpr(self: *Printer, node: ast_mod.AST, children: ast_mod.AST.SExpr) anyerror!void {
        try self.w.writeByte('(');
        var prev_end: usize = node.beg + 1;
        var first = true;
        var after_comment = false;
        for (children, 0..) |child, i| {
            // Blank-line break nodes are not arguments; their newlines are
            // included in the source gap counted below.
            if (child.parsed == .Newline) continue;

            const src_breaks = self.countNewlines(prev_end, child.beg);
            const breaks = @max(src_breaks, @as(usize, if (after_comment) 1 else 0));
            if (breaks > 0) {
                try self.writeBreaks(breaks);
            } else if (!first) {
                try self.w.writeByte(' ');
            }

            if (child.parsed == .Comment) {
                try self.w.writeAll(trimComment(child.parsed.Comment));
                after_comment = true;
            } else {
                try self.writeSExprChild(i, child);
                after_comment = false;
            }
            prev_end = child.end;
            first = false;
        }

        const trailing = @max(self.countNewlines(prev_end, node.end - 1), @as(usize, if (after_comment) 1 else 0));
        if (trailing > 0) try self.writeBreaks(trailing);
        try self.w.writeByte(')');
    }

    /// countNewlines returns the number of newlines in the source between two
    /// byte offsets. It is 0 when the source is unavailable.
    fn countNewlines(self: *Printer, beg: usize, end: usize) usize {
        const src = self.src orelse return 0;
        if (beg >= end or end > src.len) return 0;
        var n: usize = 0;
        for (src[beg..end]) |ch| {
            if (ch == '\n') n += 1;
        }
        return n;
    }

    fn writeSExprChild(self: *Printer, i: usize, child: ast_mod.AST) anyerror!void {
        // A brace literal in argument position is a block: vertical once it
        // has more than one statement.
        if (i >= 1 and child.parsed == .Body) {
            try self.writeBody(child.parsed.Body, .block);
            return;
        }
        try self.writeNode(child);
    }

    fn writeSymbolJoin(self: *Printer, parts: []const []const u8) anyerror!void {
        for (parts, 0..) |part, i| {
            if (i != 0) try self.w.writeByte('.');
            try self.w.writeAll(part);
        }
    }

    /// writeCommaList writes a `[...]`/`{...}`-style comma-separated list. A
    /// trailing comma in the source keeps the list vertical (one element per
    /// line, with a trailing comma). Without one it is rendered on a single
    /// line when that fits in max_inline; otherwise it breaks vertically too.
    fn writeCommaList(self: *Printer, node: ast_mod.AST, open: u8, close: u8, nodes: []const ast_mod.AST) anyerror!void {
        if (!self.measuring and self.hasTrailingComma(node)) {
            return self.writeVerticalList(open, close, nodes);
        }

        if (self.measuring) {
            return self.writeInlineList(open, close, nodes);
        }

        // Try the one-line form and keep it only if it fits.
        var measure_buf: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
        defer measure_buf.deinit();
        var mp = Printer{
            .w = &measure_buf.writer,
            .src = self.src,
            .indent = self.indent,
            .measuring = true,
        };
        try mp.writeInlineList(open, close, nodes);
        const one_line = measure_buf.written();
        const fits = std.mem.indexOfScalar(u8, one_line, '\n') == null and
            self.indent * indent_width + one_line.len <= max_inline;
        if (fits) {
            try self.w.writeAll(one_line);
            return;
        }
        return self.writeVerticalList(open, close, nodes);
    }

    fn writeInlineList(self: *Printer, open: u8, close: u8, nodes: []const ast_mod.AST) anyerror!void {
        try self.w.writeByte(open);
        for (nodes, 0..) |n, i| {
            if (i != 0) try self.w.writeAll(", ");
            try self.writeNode(n);
        }
        try self.w.writeByte(close);
    }

    fn writeVerticalList(self: *Printer, open: u8, close: u8, nodes: []const ast_mod.AST) anyerror!void {
        try self.w.writeByte(open);
        if (nodes.len == 0) {
            try self.w.writeByte(close);
            return;
        }
        self.indent += 1;
        for (nodes) |n| {
            try self.w.writeByte('\n');
            try self.writeIndent();
            try self.writeNode(n);
            try self.w.writeByte(',');
        }
        self.indent -= 1;
        try self.w.writeByte('\n');
        try self.writeIndent();
        try self.w.writeByte(close);
    }

    /// hasTrailingComma reports whether the source has a comma immediately
    /// before the list's closing delimiter (ignoring whitespace/newlines).
    fn hasTrailingComma(self: *Printer, node: ast_mod.AST) bool {
        const src = self.src orelse return false;
        if (node.end == 0 or node.end > src.len) return false;
        var i = node.end - 1; // the closing delimiter
        while (i > node.beg) : (i -= 1) {
            switch (src[i - 1]) {
                ' ', '\t', '\r', '\n' => continue,
                ',' => return true,
                else => return false,
            }
        }
        return false;
    }

    /// writeTable writes a `{key: value, ...}` table. Like arrays and tuples,
    /// a trailing comma keeps it vertical (one row per line, with a trailing
    /// comma); without one it stays on a single line when it fits in
    /// max_inline, and otherwise breaks vertically.
    fn writeTable(self: *Printer, table: ast_mod.AST.Table, open: u8, close: u8) anyerror!void {
        if (!self.measuring and table.trailing_comma) {
            return self.writeVerticalTable(table, open, close);
        }

        if (self.measuring) {
            return self.writeInlineTable(table, open, close);
        }

        var measure_buf: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
        defer measure_buf.deinit();
        var mp = Printer{
            .w = &measure_buf.writer,
            .src = self.src,
            .indent = self.indent,
            .measuring = true,
        };
        try mp.writeInlineTable(table, open, close);
        const one_line = measure_buf.written();
        const fits = std.mem.indexOfScalar(u8, one_line, '\n') == null and
            self.indent * indent_width + one_line.len <= max_inline;
        if (fits) {
            try self.w.writeAll(one_line);
            return;
        }
        return self.writeVerticalTable(table, open, close);
    }

    fn writeInlineTable(self: *Printer, table: ast_mod.AST.Table, open: u8, close: u8) anyerror!void {
        try self.w.writeByte(open);
        for (table.rows, 0..) |row, i| {
            if (i != 0) try self.w.writeAll(", ");
            try self.writeNode(row.left);
            try self.w.writeAll(": ");
            try self.writeNode(row.right);
        }
        try self.w.writeByte(close);
    }

    fn writeVerticalTable(self: *Printer, table: ast_mod.AST.Table, open: u8, close: u8) anyerror!void {
        if (table.rows.len == 0) {
            try self.w.writeByte(open);
            try self.w.writeByte(close);
            return;
        }

        // Vertical form aligns the `:` across rows when every key is simple.
        var key_width: ?usize = 0;
        for (table.rows) |row| {
            if (key_len(row.left)) |len| {
                key_width = @max(key_width.?, len);
            } else {
                key_width = null;
                break;
            }
        }

        try self.w.writeByte(open);
        self.indent += 1;
        for (table.rows) |row| {
            try self.w.writeByte('\n');
            try self.writeIndent();
            try self.writeNode(row.left);
            if (key_width) |kw| {
                if (key_len(row.left)) |len| {
                    var pad = kw - len;
                    while (pad > 0) : (pad -= 1) try self.w.writeByte(' ');
                }
            }
            try self.w.writeAll(": ");
            try self.writeNode(row.right);
            try self.w.writeByte(',');
        }
        self.indent -= 1;
        try self.w.writeByte('\n');
        try self.writeIndent();
        try self.w.writeByte(close);
    }

    fn writeInputs(self: *Printer, rows: ast_mod.AST.Inputs) anyerror!void {
        var forced = false;
        for (rows) |row| {
            if (nodeForces(row.left) or nodeForces(row.right)) {
                forced = true;
                break;
            }
        }
        if (!forced) {
            try self.w.writeByte('(');
            for (rows, 0..) |row, i| {
                if (i != 0) try self.w.writeAll(", ");
                try self.writeNode(row.left);
                try self.w.writeAll(": ");
                try self.writeNode(row.right);
            }
            try self.w.writeByte(')');
            return;
        }
        try self.w.writeByte('(');
        self.indent += 1;
        for (rows) |row| {
            try self.w.writeByte('\n');
            try self.writeIndent();
            try self.writeNode(row.left);
            try self.w.writeAll(": ");
            try self.writeNode(row.right);
            try self.w.writeByte(',');
        }
        self.indent -= 1;
        try self.w.writeByte('\n');
        try self.writeIndent();
        try self.w.writeByte(')');
    }
};

fn isAssign(elem: ast_mod.AST.BodyElem) bool {
    return switch (elem) {
        .assign => true,
        .single => false,
    };
}

fn isUnderscore(label: ast_mod.AST.AssignLabel) bool {
    return switch (label) {
        .sym => |s| std.mem.eql(u8, s, "_"),
        .qsym => false,
    };
}

fn labelLen(label: ast_mod.AST.AssignLabel) usize {
    return switch (label) {
        .sym => |s| s.len,
        .qsym => |parts| blk: {
            var len: usize = 0;
            for (parts, 0..) |p, i| {
                if (i != 0) len += 1;
                len += p.len;
            }
            break :blk len;
        },
    };
}

fn writeLabel(writer: *std.Io.Writer, label: ast_mod.AST.AssignLabel) anyerror!void {
    switch (label) {
        .sym => |s| try writer.writeAll(s),
        .qsym => |parts| {
            for (parts, 0..) |p, i| {
                if (i != 0) try writer.writeByte('.');
                try writer.writeAll(p);
            }
        },
    }
}

fn trimComment(comment: []const u8) []const u8 {
    return std.mem.trimEnd(u8, comment, "\n\r");
}

fn isAtom(node: ast_mod.AST) bool {
    return switch (node.parsed) {
        .Symbol, .QSymbol, .CID, .Prim, .String, .Number => true,
        else => false,
    };
}

fn anyNodeForces(nodes: []const ast_mod.AST) bool {
    for (nodes) |n| {
        if (nodeForces(n)) return true;
    }
    return false;
}

/// nodeForces reports whether rendering `node` requires a line break. A value
/// Body uses the value rule here, because writeNode lays a Body out that way in
/// value position (S-expr arguments override to the block rule separately).
fn nodeForces(node: ast_mod.AST) bool {
    return switch (node.parsed) {
        .Newline, .Comment => true,
        .SExpr => |children| blk: {
            for (children, 0..) |child, i| {
                // A body argument renders with the block rule (see
                // writeSExprChild), so a parent collection must see the same.
                if (i >= 1 and child.parsed == .Body) {
                    if (bodyIsVertical(child.parsed.Body, .block)) break :blk true;
                    continue;
                }
                if (nodeForces(child)) break :blk true;
            }
            break :blk false;
        },
        .Tuple => |nodes| anyNodeForces(nodes),
        .Array => |nodes| anyNodeForces(nodes),
        .Table => |table| blk: {
            for (table.rows) |row| {
                if (nodeForces(row.left) or nodeForces(row.right)) break :blk true;
            }
            break :blk false;
        },
        .Inputs => |rows| blk: {
            for (rows) |row| {
                if (nodeForces(row.left) or nodeForces(row.right)) break :blk true;
            }
            break :blk false;
        },
        .Body => |body| bodyIsVertical(body, .value),
        .Lambda => |children| bodyIsVertical(children[2].parsed.Body, .lambda),
        .Lazy => |children| bodyIsVertical(children[1].parsed.Body, .lambda),
        else => false,
    };
}

fn countStatements(body: ast_mod.AST.Body) usize {
    var n: usize = 0;
    for (body) |elem| {
        switch (elem) {
            .assign => n += 1,
            .single => |node| switch (node.parsed) {
                .Newline, .Comment => {},
                else => n += 1,
            },
        }
    }
    return n;
}

fn statementsForce(body: ast_mod.AST.Body) bool {
    for (body) |elem| {
        switch (elem) {
            .single => |node| switch (node.parsed) {
                .Newline, .Comment => return true,
                else => {
                    if (nodeForces(node.*)) return true;
                },
            },
            .assign => |a| {
                if (nodeForces(a.value)) return true;
            },
        }
    }
    return false;
}

fn bodyHasBareExprOrComment(body: ast_mod.AST.Body) bool {
    for (body) |elem| {
        switch (elem) {
            .single => return true,
            .assign => |a| {
                if (nodeForces(a.value)) return true;
            },
        }
    }
    return false;
}

fn bodyIsVertical(body: ast_mod.AST.Body, kind: BodyKind) bool {
    switch (kind) {
        .module => return true,
        .lambda => {
            if (body.len != 1) return true;
            return switch (body[0]) {
                .single => |node| !isAtom(node.*),
                .assign => true,
            };
        },
        .block => {
            if (countStatements(body) > 1) return true;
            return statementsForce(body);
        },
        .value => return bodyHasBareExprOrComment(body),
    }
}

/// key_len returns the rendered width of a table key when it is a simple atom,
/// or null when it is compound (in which case alignment is skipped).
fn key_len(node: ast_mod.AST) ?usize {
    return switch (node.parsed) {
        .Symbol => |s| s.len,
        .QSymbol => |parts| blk: {
            var len: usize = 0;
            for (parts, 0..) |p, i| {
                if (i != 0) len += 1;
                len += p.len;
            }
            break :blk len;
        },
        .Number => |s| s.len,
        .Prim => |s| s.len + 1,
        .CID => 65,
        .String => |s| s.len + 2,
        else => null,
    };
}

test "module body: alignment, underscore, and return separation" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{
            "a = 1\nbb = 2\n_ = (f 3)\nccc = 4\n\n(result)",
            "a   = 1\nbb  = 2\n_ = (f 3)\nccc = 4\n\n(result)\n",
        },
        .{ "x = 1", "x = 1\n" },
        .{ "", "" },
    };
    for (cases) |case| {
        try expectFormat(allocator, case[0], case[1]);
    }
}

test "lambda bodies and literals" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "\\(a: B32) B32 { 0 }", "\\(a: B32) B32 {0}\n" },
        .{
            "\\(fs: FS) Init { {.memfd = fs} }",
            "\\(fs: FS) Init {{.memfd = fs}}\n",
        },
        .{
            "\\(fs: FS) Init {\n    {.memfd = fs}\n}",
            "\\(fs: FS) Init {\n    {.memfd = fs}\n}\n",
        },
        .{
            "(#Struct {.mode = B32})",
            "(#Struct {.mode = B32})\n",
        },
        .{
            "(#Struct {.a = A .b = B})",
            "(#Struct {\n    .a = A\n    .b = B\n})\n",
        },
    };
    for (cases) |case| {
        try expectFormat(allocator, case[0], case[1]);
    }
}

test "collections and comments" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "[1, 2, 3]", "[1, 2, 3]\n" },
        .{ "{1, 2}", "{1, 2}\n" },
        .{ "{x: 1, y: 2}", "{x: 1, y: 2}\n" },
        .{ "{x: 1, y: 2,}", "{\n    x: 1,\n    y: 2,\n}\n" },
        .{ "{0: \"a\", 1: \"b\",}", "{\n    0: \"a\",\n    1: \"b\",\n}\n" },
        .{ "[1, 2, 3,]", "[\n    1,\n    2,\n    3,\n]\n" },
        .{ "{\"a\", \"b\",}", "{\n    \"a\",\n    \"b\",\n}\n" },
        .{ "// hi\nx = 1", "// hi\nx = 1\n" },
        .{ "// a\n\n// b\nx = 1", "// a\n\n// b\nx = 1\n" },
        .{ "x = 1 // trailing", "x = 1 // trailing\n" },
        .{
            "x = 1 // trailing\ny = 2",
            "x = 1 // trailing\ny = 2\n",
        },
    };
    for (cases) |case| {
        try expectFormat(allocator, case[0], case[1]);
    }
}

test "strings are emitted verbatim" {
    const allocator = std.testing.allocator;
    try expectFormat(allocator, "x = \"a\\nb\"", "x = \"a\\nb\"\n");
}

test "formatting is idempotent" {
    const allocator = std.testing.allocator;
    var parser = @import("parser.zig").Parser.init(std.heap.ArenaAllocator.init(allocator));
    defer parser.deinit();

    const source = "a = 1\nbb = 2\n_ = (f 3)\nccc = 4\n\n(result)\n";
    var diags = @import("compiler/compiler.zig").Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();
    const ast = try parser.parseStr(source, &diags);

    var out1: std.Io.Writer.Allocating = .init(allocator);
    defer out1.deinit();
    try printAST(&out1.writer, ast);

    const ast2 = try parser.parseStr(out1.written(), &diags);
    var out2: std.Io.Writer.Allocating = .init(allocator);
    defer out2.deinit();
    try printAST(&out2.writer, ast2);

    try std.testing.expectEqualStrings(out1.written(), out2.written());
}

fn expectFormat(allocator: std.mem.Allocator, source: []const u8, expected: []const u8) anyerror!void {
    var parser = @import("parser.zig").Parser.init(std.heap.ArenaAllocator.init(allocator));
    defer parser.deinit();
    var diags = @import("compiler/compiler.zig").Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();
    const ast = try parser.parseStr(source, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    printASTSrc(&out.writer, ast, source) catch |err| {
        std.debug.print("format error: {s}\n", .{@errorName(err)});
        return err;
    };
    try std.testing.expectEqualStrings(expected, out.written());

    // Formatting the output again must be a no-op.
    const ast2 = try parser.parseStr(out.written(), &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    var out2: std.Io.Writer.Allocating = .init(allocator);
    defer out2.deinit();
    try printASTSrc(&out2.writer, ast2, out.written());
    try std.testing.expectEqualStrings(out.written(), out2.written());
}
