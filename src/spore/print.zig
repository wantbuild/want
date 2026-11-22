const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const Diagnostic = @import("diag.zig").Diagnostic;

/// printAST renders the tree rooted at `root` into its canonical Spore text.
/// buf and nodes are the source buffer and node array the tree was parsed
/// into. The result ends with exactly one trailing newline (an empty file
/// stays empty).
pub fn printAST(
    writer: *std.Io.Writer,
    alloc: std.mem.Allocator,
    buf: []const u8,
    nodes: []const ast.Node,
    root: ast.Node,
) anyerror!void {
    var p = Printer{ .w = writer, .alloc = alloc, .buf = buf, .nodes = nodes };
    if (root.tag == .Spore) {
        const spore = root.asUnion(buf, nodes).Spore;
        if (spore.nodes.len == 0) return;
        try p.writeBodyStatements(spore);
        try writer.writeByte('\n');
        return;
    }
    try p.writeNode(root);
    try writer.writeByte('\n');
}

/// BodyKind selects how a Spore is laid out. The same brace syntax means
/// different things in different positions (a package, a lambda body, a struct
/// literal, ...), and that changes when it stays on one line.
const BodyKind = enum {
    /// A whole file: always one statement per line.
    package,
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
    alloc: std.mem.Allocator,
    buf: []const u8,
    nodes: []const ast.Node,
    indent: usize = 0,
    /// measuring is set while rendering a candidate one-line list: nested
    /// lists must not re-measure (or they would recurse), so they inline.
    measuring: bool = false,

    /// tab_width is the column width one indentation level counts as when a
    /// single-line list is measured against max_inline. Indentation itself is
    /// one tab per level; this constant only keeps the layout decisions
    /// independent of how wide a viewer renders a tab.
    const tab_width = 4;
    /// max_inline is the widest an array or tuple may be before it is broken
    /// onto one element per line, when it has no trailing comma.
    const max_inline = 160;

    /// Indentation is one tab per level. Alignment padding inside a line
    /// (labels, LUT keys) stays spaces: a tab is only ever leading whitespace.
    fn writeIndent(self: *Printer) anyerror!void {
        var i: usize = 0;
        while (i < self.indent) : (i += 1) try self.w.writeByte('\t');
    }

    /// writeContinuationIndent indents a wrapped S-expr argument one level
    /// deeper than the expression's own line.
    fn writeContinuationIndent(self: *Printer) anyerror!void {
        const n = self.indent + 1;
        var i: usize = 0;
        while (i < n) : (i += 1) try self.w.writeByte('\t');
    }

    /// writeBreaks emits `count` line breaks followed by the continuation
    /// indent, so the next token starts on a fresh wrapped line.
    fn writeBreaks(self: *Printer, count: usize) anyerror!void {
        var i: usize = 0;
        while (i < count) : (i += 1) try self.w.writeByte('\n');
        try self.writeContinuationIndent();
    }

    fn writeBodyNode(self: *Printer, node: ast.Node, kind: BodyKind) anyerror!void {
        if (node.tag == .Spore) {
            const spore = node.asUnion(self.buf, self.nodes).Spore;
            if (kind == .lambda) {
                try self.writeBodyLayout(spore, self.lambdaBodyVertical(node, spore));
            } else {
                try self.writeBody(spore, kind);
            }
            return;
        }
        try self.writeNode(node);
    }

    /// lambdaBodyVertical reports whether a lambda/lazy body is laid out as a
    /// block. A multi-statement body always is; a single-statement body keeps
    /// the author's choice: it stays inline only when the source braces were
    /// on one line.
    fn lambdaBodyVertical(self: *Printer, node: ast.Node, spore: ast.Spore) bool {
        if (countStatements(spore) > 1) return true;
        if (self.statementsForce(spore)) return true;
        if (self.nodeSpan(node)) |span| {
            if (span.beg <= span.end and span.end <= self.buf.len) {
                for (self.buf[span.beg..span.end]) |ch| {
                    if (ch == '\n') return true;
                }
                return false;
            }
        }
        // No usable span: fall back to a single atom being the only inline
        // form.
        if (sporeElementCount(spore) != 1) return true;
        var it = SporeIterator{ .spore = spore };
        return switch (it.next().?) {
            .loose => |n| !isAtom(n),
            .bind => true,
        };
    }

    fn writeBody(self: *Printer, spore: ast.Spore, kind: BodyKind) anyerror!void {
        try self.writeBodyLayout(spore, self.bodyIsVertical(spore, kind));
    }

    fn writeBodyLayout(self: *Printer, spore: ast.Spore, vertical: bool) anyerror!void {
        if (!vertical) {
            try self.writeInlineBody(spore);
            return;
        }
        try self.w.writeByte('{');
        if (spore.nodes.len == 0) {
            try self.w.writeByte('}');
            return;
        }
        try self.w.writeByte('\n');
        self.indent += 1;
        try self.writeBodyStatements(spore);
        self.indent -= 1;
        try self.w.writeByte('\n');
        try self.writeIndent();
        try self.w.writeByte('}');
    }

    fn writeInlineBody(self: *Printer, spore: ast.Spore) anyerror!void {
        try self.w.writeByte('{');
        var first = true;
        var it = SporeIterator{ .spore = spore };
        while (it.next()) |elem| {
            switch (elem) {
                .loose => |n| switch (n.tag) {
                    .Newline, .Comment => continue,
                    else => {
                        if (!first) try self.w.writeByte(' ');
                        try self.writeNode(n);
                        first = false;
                    },
                },
                .bind => |b| {
                    if (!first) try self.w.writeByte(' ');
                    try self.writeLabel(b.label);
                    try self.w.writeAll(" = ");
                    try self.writeNode(b.value);
                    first = false;
                },
            }
        }
        try self.w.writeByte('}');
    }

    fn writeBodyStatements(self: *Printer, spore: ast.Spore) anyerror!void {
        const pa = self.alloc;
        const elems = try pa.alloc(ast.Spore.Element, sporeElementCount(spore));
        defer pa.free(elems);
        collectElements(spore, elems);

        const pads = try pa.alloc(usize, elems.len);
        defer pa.free(pads);
        @memset(pads, 0);
        self.computePads(elems, pads);

        var first = true;
        var blank = false;
        for (elems, 0..) |elem, i| {
            switch (elem) {
                .loose => |n| switch (n.tag) {
                    .Newline => {
                        blank = true;
                        continue;
                    },
                    .Comment => {
                        if (self.isTrailingComment(elems, i) and !first) {
                            try self.w.writeByte(' ');
                            try self.w.writeAll("//");
                            try self.w.writeAll(trimComment(n.asUnion(self.buf, self.nodes).Comment));
                            continue;
                        }
                        if (!first) try self.w.writeAll(if (blank) "\n\n" else "\n");
                        blank = false;
                        try self.writeIndent();
                        try self.w.writeAll("//");
                        try self.w.writeAll(trimComment(n.asUnion(self.buf, self.nodes).Comment));
                        first = false;
                        continue;
                    },
                    else => {
                        // The body's value expression gets a blank line before
                        // it, to set the result apart from the setup.
                        if (!first) try self.w.writeAll("\n\n");
                        blank = false;
                        try self.writeIndent();
                        try self.writeNode(n);
                        first = false;
                        continue;
                    },
                },
                .bind => |b| {
                    if (!first) try self.w.writeAll(if (blank) "\n\n" else "\n");
                    blank = false;
                    try self.writeIndent();
                    try self.writeLabel(b.label);
                    if (self.isUnderscore(b.label)) {
                        try self.w.writeAll(" = ");
                    } else {
                        const llen = self.labelLen(b.label);
                        var pad = pads[i] - llen;
                        while (pad > 0) : (pad -= 1) try self.w.writeByte(' ');
                        try self.w.writeAll(" = ");
                    }
                    try self.writeNode(b.value);
                    first = false;
                    continue;
                },
            }
        }
    }

    /// computePads fills `pads[i]` with the alignment width of the contiguous
    /// run of assignments element `i` belongs to. `_ = expr` is exempt (width
    /// 0) but does not split a run; end-of-line comments do not split a run
    /// either. Any other element ends the run.
    fn computePads(self: *Printer, elems: []const ast.Spore.Element, pads: []usize) void {
        var i: usize = 0;
        while (i < elems.len) {
            if (!isBindElem(elems[i])) {
                i += 1;
                continue;
            }
            var j = i;
            var maxw: usize = 0;
            while (j < elems.len) {
                switch (elems[j]) {
                    .bind => |b| {
                        if (!self.isUnderscore(b.label)) maxw = @max(maxw, self.labelLen(b.label));
                        j += 1;
                        continue;
                    },
                    .loose => {
                        if (self.isTrailingComment(elems, j)) {
                            j += 1;
                            continue;
                        }
                        break;
                    },
                }
            }
            var k = i;
            while (k < j) : (k += 1) {
                switch (elems[k]) {
                    .bind => |b| {
                        if (!self.isUnderscore(b.label)) pads[k] = maxw;
                    },
                    .loose => {},
                }
            }
            i = j;
        }
    }

    fn isTrailingComment(self: *Printer, elems: []const ast.Spore.Element, i: usize) bool {
        if (i == 0) return false;
        const node = switch (elems[i]) {
            .loose => |n| n,
            .bind => return false,
        };
        if (node.tag != .Comment) return false;
        const prev_end: usize = switch (elems[i - 1]) {
            .bind => |b| (self.nodeSpan(b.value) orelse return false).end,
            .loose => |n| switch (n.tag) {
                .Newline, .Comment => return false,
                else => (self.nodeSpan(n) orelse return false).end,
            },
        };
        return self.commentIsTrailing(node, prev_end);
    }

    /// commentIsTrailing reports whether `comment` begins on the same line as
    /// `prev_end`, the end of the element it follows. Such comments stay on
    /// that element's line; every other comment gets its own line.
    fn commentIsTrailing(self: *Printer, comment: ast.Node, prev_end: usize) bool {
        const start = @as(usize, comment.beg) + 2;
        if (start < prev_end or start > self.buf.len) return false;
        for (self.buf[prev_end..start]) |ch| {
            if (ch == '\n') return false;
        }
        return true;
    }

    fn writeNode(self: *Printer, node: ast.Node) anyerror!void {
        switch (node.asUnion(self.buf, self.nodes)) {
            .SExpr => |children| try self.writeSExpr(node, children),
            .Tuple => |children| try self.writeCommaList(node, '{', '}', children),
            .Array => |children| try self.writeCommaList(node, '[', ']', children),
            .LUT => |cases| try self.writePairs(node, cases),
            .Inputs => |rows| try self.writeInputs(rows),
            .Spore => |spore| try self.writeBody(spore, .value),
            .Lambda => |lambda| {
                try self.w.writeByte('\\');
                try self.writeNode(lambda.input);
                try self.w.writeByte(' ');
                try self.writeNode(lambda.out_type);
                try self.w.writeByte(' ');
                try self.writeBodyNode(lambda.body, .lambda);
            },
            .Lazy => |lazy| {
                try self.w.writeByte('~');
                try self.writeNode(lazy.out_type);
                try self.w.writeByte(' ');
                try self.writeBodyNode(lazy.body, .lambda);
            },
            .Quote => |quote| {
                try self.w.writeByte('\'');
                try self.writeNode(quote.body);
            },
            .DotPair => |pair| {
                try self.writeNode(pair[0]);
                try self.w.writeByte('.');
                try self.writeNode(pair[1]);
            },
            .ColonPair => |pair| {
                // A left-nested pair must be parenthesized: without it,
                // `(a: b): c` re-parses as the right-folded `a: (b: c)`.
                if (pair[0].tag == .ColonPair) {
                    try self.w.writeByte('(');
                    try self.writeNode(pair[0]);
                    try self.w.writeByte(')');
                } else {
                    try self.writeNode(pair[0]);
                }
                try self.w.writeAll(": ");
                try self.writeNode(pair[1]);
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
            .String => |string| {
                // The contents are the raw source text, so the original
                // delimiter is reproduced: a backtick string stays raw, a
                // double-quoted string keeps its escape sequences.
                const delim: u8 = if (node.backticks) '`' else '"';
                try self.w.writeByte(delim);
                try self.w.writeAll(string);
                try self.w.writeByte(delim);
            },
            .Number => |number| try self.w.writeAll(number),
            .Comment => |comment| {
                try self.w.writeAll("//");
                try self.w.writeAll(trimComment(comment));
            },
            .Newline => try self.w.writeByte('\n'),
            .Fail => |text| try self.w.writeAll(text),
            else => {},
        }
    }

    /// writeSExpr reproduces the author's line breaks inside an S-expr: the
    /// number of newlines in the source between consecutive arguments becomes
    /// the number of emitted breaks, so the formatter never decides where to
    /// split (or join) a call. Without source spans it falls back to one line.
    fn writeSExpr(self: *Printer, node: ast.Node, children: ast.SExpr) anyerror!void {
        const span = self.nodeSpan(node);
        try self.w.writeByte('(');
        var prev_end: usize = if (span) |s| s.beg + 1 else 0;
        var first = true;
        var after_comment = false;
        for (children, 0..) |child, i| {
            // Blank-line break nodes are not arguments; their newlines are
            // included in the source gap counted below.
            if (child.tag == .Newline) continue;

            const cspan = if (span != null) self.nodeSpanAt(child, prev_end) else null;
            var breaks: usize = if (after_comment) 1 else 0;
            if (cspan) |cs| breaks = @max(breaks, self.countNewlines(prev_end, cs.beg));
            if (breaks > 0) {
                try self.writeBreaks(breaks);
            } else if (!first) {
                try self.w.writeByte(' ');
            }

            switch (child.asUnion(self.buf, self.nodes)) {
                .Comment => |comment| {
                    try self.w.writeAll("//");
                    try self.w.writeAll(trimComment(comment));
                    after_comment = true;
                },
                else => {
                    try self.writeSExprChild(i, child);
                    after_comment = false;
                },
            }
            if (cspan) |cs| prev_end = cs.end;
            first = false;
        }

        var trailing: usize = if (after_comment) 1 else 0;
        if (span) |s| trailing = @max(trailing, self.countNewlines(prev_end, s.end - 1));
        if (trailing > 0) try self.writeBreaks(trailing);
        try self.w.writeByte(')');
    }

    /// countNewlines returns the number of newlines in the source between two
    /// byte offsets.
    fn countNewlines(self: *Printer, beg: usize, end: usize) usize {
        if (beg >= end or end > self.buf.len) return 0;
        var n: usize = 0;
        for (self.buf[beg..end]) |ch| {
            if (ch == '\n') n += 1;
        }
        return n;
    }

    fn writeSExprChild(self: *Printer, i: usize, child: ast.Node) anyerror!void {
        // A brace literal in argument position is a block: vertical once it
        // has more than one statement.
        if (i >= 1 and child.tag == .Spore) {
            try self.writeBody(child.asUnion(self.buf, self.nodes).Spore, .block);
            return;
        }
        try self.writeNode(child);
    }

    /// writeCommaList writes a `[...]`/`{...}`-style comma-separated list. A
    /// trailing comma in the source keeps the list vertical (one element per
    /// line, with a trailing comma), as does any element that renders with a
    /// line break (a comment or blank line). Without either it is rendered on
    /// a single line when that fits in max_inline; otherwise it breaks
    /// vertically too.
    fn writeCommaList(self: *Printer, node: ast.Node, open: u8, close: u8, children: []const ast.Node) anyerror!void {
        // A comment can never be rendered inline: it would swallow the rest
        // of the line on re-parse, and its text would be dropped.
        const forced = self.anyNodeForces(children);

        if (self.measuring) {
            if (forced) return self.writeVerticalList(open, close, children);
            return self.writeInlineList(open, close, children);
        }

        if (node.trailing_comma or forced) {
            return self.writeVerticalList(open, close, children);
        }

        // Try the one-line form and keep it only if it fits.
        var measure_buf: std.Io.Writer.Allocating = .init(self.alloc);
        defer measure_buf.deinit();
        var mp = Printer{
            .w = &measure_buf.writer,
            .alloc = self.alloc,
            .buf = self.buf,
            .nodes = self.nodes,
            .indent = self.indent,
            .measuring = true,
        };
        try mp.writeInlineList(open, close, children);
        const one_line = measure_buf.written();
        const fits = std.mem.indexOfScalar(u8, one_line, '\n') == null and
            self.indent * tab_width + one_line.len <= max_inline;
        if (fits) {
            try self.w.writeAll(one_line);
            return;
        }
        return self.writeVerticalList(open, close, children);
    }

    fn writeInlineList(self: *Printer, open: u8, close: u8, children: []const ast.Node) anyerror!void {
        try self.w.writeByte(open);
        for (children, 0..) |n, i| {
            if (i != 0) try self.w.writeAll(", ");
            try self.writeNode(n);
        }
        try self.w.writeByte(close);
    }

    fn writeVerticalList(self: *Printer, open: u8, close: u8, children: []const ast.Node) anyerror!void {
        try self.w.writeByte(open);
        if (children.len == 0) {
            try self.w.writeByte(close);
            return;
        }
        self.indent += 1;
        var cursor: usize = 0;
        var prev_end: ?usize = null;
        for (children, 0..) |n, i| {
            // A blank-line run is emitted bare: an indent between its
            // newlines would break the run on re-parse.
            if (n.tag == .Newline) {
                try self.w.writeByte('\n');
                if (self.childSpan(n, cursor)) |s| {
                    cursor = s.end;
                    prev_end = s.end;
                }
                continue;
            }
            // Commas are not written after layout nodes: a comma on a
            // comment's line would be absorbed into the comment on re-parse.
            // A comment follows the previous element on its line only when
            // that element is not itself a comment (a comment's span ends
            // with its newline).
            if (n.tag == .Comment and i > 0 and !ast.isLayout(children[i - 1]) and
                prev_end != null and self.commentIsTrailing(n, prev_end.?))
            {
                try self.w.writeByte(' ');
                try self.w.writeAll("//");
                try self.w.writeAll(trimComment(n.asUnion(self.buf, self.nodes).Comment));
            } else {
                try self.w.writeByte('\n');
                try self.writeIndent();
                try self.writeNode(n);
                if (n.tag != .Comment) try self.w.writeByte(',');
            }
            if (self.childSpan(n, cursor)) |s| {
                cursor = s.end;
                prev_end = s.end;
            } else {
                prev_end = null;
            }
        }
        self.indent -= 1;
        try self.w.writeByte('\n');
        try self.writeIndent();
        try self.w.writeByte(close);
    }

    /// writePairs writes a LUT's `{key => value, ...}` case list. Like arrays
    /// and tuples, a trailing comma keeps it vertical (one case per line,
    /// with a trailing comma), as does any comment case; without either it
    /// stays on a single line when it fits in max_inline, and otherwise
    /// breaks vertically.
    fn writePairs(self: *Printer, node: ast.Node, rows: []const ast.Row) anyerror!void {
        // A comment can never be rendered inline: it would swallow the rest
        // of the line on re-parse, and its text would be dropped.
        const has_layout = pairsHaveLayout(rows);

        if (self.measuring) {
            if (has_layout) return self.writeVerticalPairs(rows);
            return self.writeInlinePairs(rows);
        }

        if (node.trailing_comma or has_layout) {
            return self.writeVerticalPairs(rows);
        }

        var measure_buf: std.Io.Writer.Allocating = .init(self.alloc);
        defer measure_buf.deinit();
        var mp = Printer{
            .w = &measure_buf.writer,
            .alloc = self.alloc,
            .buf = self.buf,
            .nodes = self.nodes,
            .indent = self.indent,
            .measuring = true,
        };
        try mp.writeInlinePairs(rows);
        const one_line = measure_buf.written();
        const fits = std.mem.indexOfScalar(u8, one_line, '\n') == null and
            self.indent * tab_width + one_line.len <= max_inline;
        if (fits) {
            try self.w.writeAll(one_line);
            return;
        }
        return self.writeVerticalPairs(rows);
    }

    fn writeInlinePairs(self: *Printer, rows: []const ast.Row) anyerror!void {
        try self.w.writeByte('{');
        for (rows, 0..) |row, i| {
            if (i != 0) try self.w.writeAll(", ");
            try self.writeNode(row[0]);
            try self.w.writeAll(" => ");
            try self.writeNode(row[1]);
        }
        try self.w.writeByte('}');
    }

    fn writeVerticalPairs(self: *Printer, rows: []const ast.Row) anyerror!void {
        if (rows.len == 0) {
            try self.w.writeAll("{}");
            return;
        }

        // Vertical form aligns the separator across rows when every key is
        // simple. Comment rows take no part in the alignment.
        var key_width: ?usize = 0;
        for (rows) |row| {
            if (layoutRowNode(row) != null) continue;
            if (self.keyLen(row[0])) |len| {
                key_width = @max(key_width.?, len);
            } else {
                key_width = null;
                break;
            }
        }

        try self.w.writeByte('{');
        self.indent += 1;
        var cursor: usize = 0;
        var prev_end: ?usize = null;
        for (rows) |row| {
            if (layoutRowNode(row)) |n| {
                // Blank-line layout is normalized away; only comments must be
                // reproduced. A comment that began on the previous row's line
                // stays there; any other comment gets its own line.
                if (n.tag != .Comment) continue;
                if (prev_end != null and self.commentIsTrailing(n, prev_end.?)) {
                    try self.w.writeByte(' ');
                } else {
                    try self.w.writeByte('\n');
                    try self.writeIndent();
                }
                try self.w.writeAll("//");
                try self.w.writeAll(trimComment(n.asUnion(self.buf, self.nodes).Comment));
                if (self.childSpan(n, cursor)) |s| cursor = s.end;
                prev_end = null;
                continue;
            }

            try self.w.writeByte('\n');
            try self.writeIndent();
            try self.writeNode(row[0]);
            if (key_width) |kw| {
                if (self.keyLen(row[0])) |len| {
                    var pad = kw - len;
                    while (pad > 0) : (pad -= 1) try self.w.writeByte(' ');
                }
            }
            try self.w.writeAll(" => ");
            try self.writeNode(row[1]);
            try self.w.writeByte(',');
            if (self.childSpan(row[1], cursor)) |s| {
                cursor = s.end;
                prev_end = s.end;
            } else {
                prev_end = null;
            }
        }
        self.indent -= 1;
        try self.w.writeByte('\n');
        try self.writeIndent();
        try self.w.writeByte('}');
    }

    fn writeInputs(self: *Printer, rows: []const ast.Input) anyerror!void {
        var forced = false;
        for (rows) |row| {
            if (self.nodeForces(row[0]) or self.nodeForces(row[1])) {
                forced = true;
                break;
            }
        }
        if (!forced) {
            try self.w.writeByte('(');
            for (rows, 0..) |row, i| {
                if (i != 0) try self.w.writeAll(", ");
                try self.writeNode(row[0]);
                try self.w.writeAll(": ");
                try self.writeNode(row[1]);
            }
            try self.w.writeByte(')');
            return;
        }
        try self.w.writeByte('(');
        self.indent += 1;
        for (rows) |row| {
            try self.w.writeByte('\n');
            try self.writeIndent();
            try self.writeNode(row[0]);
            try self.w.writeAll(": ");
            try self.writeNode(row[1]);
            try self.w.writeByte(',');
        }
        self.indent -= 1;
        try self.w.writeByte('\n');
        try self.writeIndent();
        try self.w.writeByte(')');
    }

    /// nodeSpan returns the span of `node`'s source text, or null when it cannot
    /// be located (a Bind's children are relative to its containing Spore).
    /// Composites whose children were lost (an empty literal) are located by
    /// their delimiters.
    fn nodeSpan(self: *Printer, node: ast.Node) ?Span {
        return self.nodeSpanAt(node, 0);
    }

    /// nodeSpanAt locates a node's source text. `hint` is a byte offset at or
    /// before the node's first byte; it is what lets an empty literal be
    /// found when there is no child to anchor to.
    fn nodeSpanAt(self: *Printer, node: ast.Node, hint: usize) ?Span {
        switch (node.tag) {
            .Fail, .Newline, .Comment, .Symbol, .Prim, .CID, .String, .Number => {
                return .{ .beg = node.beg, .end = node.end };
            },
            .DotPair => {
                const pair = node.asUnion(self.buf, self.nodes).DotPair;
                var span = self.childSpan(pair[0], hint);
                if (self.childSpan(pair[1], if (span) |s| s.end else hint)) |s| {
                    span = unionSpan(span, s);
                }
                return span;
            },
            .ColonPair => {
                const pair = node.asUnion(self.buf, self.nodes).ColonPair;
                var span = self.childSpan(pair[0], hint);
                if (self.childSpan(pair[1], if (span) |s| s.end else hint)) |s| {
                    span = unionSpan(span, s);
                }
                return span;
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
                const lambda = node.asUnion(self.buf, self.nodes).Lambda;
                var cursor = hint;
                var span: ?Span = null;
                for ([3]ast.Node{ lambda.input, lambda.out_type, lambda.body }) |child| {
                    if (self.childSpan(child, cursor)) |s| {
                        span = unionSpan(span, s);
                        cursor = s.end;
                    }
                }
                return span;
            },
            .Lazy => {
                const lazy = node.asUnion(self.buf, self.nodes).Lazy;
                var cursor = hint;
                var span: ?Span = null;
                for ([2]ast.Node{ lazy.out_type, lazy.body }) |child| {
                    if (self.childSpan(child, cursor)) |s| {
                        span = unionSpan(span, s);
                        cursor = s.end;
                    }
                }
                return span;
            },
            .Quote => {
                const quote = node.asUnion(self.buf, self.nodes).Quote;
                const s = self.childSpan(quote.body, hint) orelse return null;
                if (s.beg > 0 and self.buf[s.beg - 1] == '\'') {
                    return .{ .beg = s.beg - 1, .end = s.end };
                }
                return s;
            },
            else => return null,
        }
    }

    /// childSpan is nodeSpanAt with the empty-literal fallback.
    fn childSpan(self: *Printer, node: ast.Node, hint: usize) ?Span {
        return self.nodeSpanAt(node, hint) orelse self.locateEmpty(node, hint);
    }

    /// locateEmpty finds an empty literal `{}`/`()`, `[]` by its delimiters,
    /// starting at `hint`. It returns null when a literal does not start there.
    fn locateEmpty(self: *Printer, node: ast.Node, hint: usize) ?Span {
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

    fn listSpan(self: *Printer, children: []const ast.Node, hint: usize) ?Span {
        var cursor = hint;
        var span: ?Span = null;
        for (children) |child| {
            if (self.childSpan(child, cursor)) |s| {
                span = unionSpan(span, s);
                cursor = s.end;
            }
        }
        return span;
    }

    fn rowsSpan(self: *Printer, rows: []const ast.Row, hint: usize) ?Span {
        var cursor = hint;
        var span: ?Span = null;
        for (rows) |row| {
            for (row) |member| {
                if (self.childSpan(member, cursor)) |s| {
                    span = unionSpan(span, s);
                    cursor = s.end;
                }
            }
        }
        return span;
    }

    fn sporeSpan(self: *Printer, spore: ast.Spore, hint: usize) ?Span {
        var cursor = hint;
        var span: ?Span = null;
        var it = SporeIterator{ .spore = spore };
        while (it.next()) |elem| {
            switch (elem) {
                .loose => |n| {
                    if (self.childSpan(n, cursor)) |s| {
                        span = unionSpan(span, s);
                        cursor = s.end;
                    }
                },
                .bind => |b| {
                    for ([2]ast.Node{ b.label, b.value }) |member| {
                        if (self.childSpan(member, cursor)) |s| {
                            span = unionSpan(span, s);
                            cursor = s.end;
                        }
                    }
                },
            }
        }
        return span;
    }

    /// delimitedSpan extends a content span outward to the delimiters that
    /// enclose it (skipping whitespace, and commas where the grammar allows a
    /// trailing one). It returns the content span unchanged when a delimiter
    /// cannot be found.
    fn delimitedSpan(self: *Printer, content: ?Span, open: u8, close: u8) ?Span {
        const c = content orelse return null;
        var beg = c.beg;
        while (beg > 0 and isSpace(self.buf[beg - 1])) beg -= 1;
        if (beg == 0 or self.buf[beg - 1] != open) return c;
        var end = c.end;
        while (end < self.buf.len and (isSpace(self.buf[end]) or self.buf[end] == ',')) end += 1;
        if (end >= self.buf.len or self.buf[end] != close) return c;
        return .{ .beg = beg - 1, .end = end + 1 };
    }

    fn isUnderscore(self: *Printer, label: ast.Node) bool {
        if (label.tag != .Symbol) return false;
        return std.mem.eql(u8, label.asUnion(self.buf, self.nodes).Symbol, "_");
    }

    fn labelLen(self: *Printer, label: ast.Node) usize {
        return switch (label.asUnion(self.buf, self.nodes)) {
            .Symbol => |symbol| symbol.len,
            .DotPair => |pair| self.labelLen(pair[0]) + 1 + self.labelLen(pair[1]),
            else => 0,
        };
    }

    fn writeLabel(self: *Printer, label: ast.Node) anyerror!void {
        switch (label.asUnion(self.buf, self.nodes)) {
            .Symbol => |symbol| try self.w.writeAll(symbol),
            .DotPair => |pair| {
                try self.writeLabel(pair[0]);
                try self.w.writeByte('.');
                try self.writeLabel(pair[1]);
            },
            else => try self.writeNode(label),
        }
    }

    /// keyLen returns the rendered width of a table key when it is a simple
    /// atom, or null when it is compound (in which case alignment is skipped).
    fn keyLen(self: *Printer, node: ast.Node) ?usize {
        return switch (node.asUnion(self.buf, self.nodes)) {
            .Symbol => |symbol| symbol.len,
            .DotPair => self.labelLen(node),
            .Number => |number| number.len,
            .Prim => |prim| prim.len + 1,
            .CID => 65,
            .String => |string| string.len + 2,
            else => null,
        };
    }

    fn anyNodeForces(self: *Printer, children: []const ast.Node) bool {
        for (children) |child| {
            if (self.nodeForces(child)) return true;
        }
        return false;
    }

    /// nodeForces reports whether rendering `node` requires a line break. A
    /// Spore uses the value rule here, because writeNode lays a Spore out that
    /// way in value position (S-expr arguments override to the block rule
    /// separately).
    fn nodeForces(self: *Printer, node: ast.Node) bool {
        switch (node.asUnion(self.buf, self.nodes)) {
            .Newline, .Comment => return true,
            .SExpr => |children| {
                for (children, 0..) |child, i| {
                    // A Spore argument renders with the block rule (see
                    // writeSExprChild), so a parent collection must see the
                    // same.
                    if (i >= 1 and child.tag == .Spore) {
                        if (self.bodyIsVertical(child.asUnion(self.buf, self.nodes).Spore, .block)) return true;
                        continue;
                    }
                    if (self.nodeForces(child)) return true;
                }
                return false;
            },
            .Tuple => |children| return self.anyNodeForces(children),
            .Array => |children| return self.anyNodeForces(children),
            .ColonPair => |pair| return self.nodeForces(pair[0]) or self.nodeForces(pair[1]),
            .LUT => |cases| {
                for (cases) |case| {
                    if (layoutRowNode(case) != null) return true;
                    if (self.nodeForces(case[0]) or self.nodeForces(case[1])) return true;
                }
                return false;
            },
            .Inputs => |rows| {
                for (rows) |row| {
                    if (self.nodeForces(row[0]) or self.nodeForces(row[1])) return true;
                }
                return false;
            },
            .Spore => |spore| return self.bodyIsVertical(spore, .value),
            .Lambda => |lambda| {
                if (lambda.body.tag == .Spore) return self.bodyIsVertical(lambda.body.asUnion(self.buf, self.nodes).Spore, .lambda);
                return self.nodeForces(lambda.body);
            },
            .Lazy => |lazy| {
                if (lazy.body.tag == .Spore) return self.bodyIsVertical(lazy.body.asUnion(self.buf, self.nodes).Spore, .lambda);
                return self.nodeForces(lazy.body);
            },
            .Quote => |quote| return self.nodeForces(quote.body),
            else => return false,
        }
    }

    fn statementsForce(self: *Printer, spore: ast.Spore) bool {
        var it = SporeIterator{ .spore = spore };
        while (it.next()) |elem| switch (elem) {
            .loose => |node| switch (node.tag) {
                .Newline, .Comment => return true,
                else => {
                    if (self.nodeForces(node)) return true;
                },
            },
            .bind => |b| {
                if (self.nodeForces(b.value)) return true;
            },
        };
        return false;
    }

    fn bodyHasBareExprOrComment(self: *Printer, spore: ast.Spore) bool {
        var it = SporeIterator{ .spore = spore };
        while (it.next()) |elem| switch (elem) {
            .loose => return true,
            .bind => |b| {
                if (self.nodeForces(b.value)) return true;
            },
        };
        return false;
    }

    fn bodyIsVertical(self: *Printer, spore: ast.Spore, kind: BodyKind) bool {
        switch (kind) {
            .package => return true,
            .lambda => {
                if (sporeElementCount(spore) != 1) return true;
                var it = SporeIterator{ .spore = spore };
                return switch (it.next().?) {
                    .loose => |node| !isAtom(node),
                    .bind => true,
                };
            },
            .block => {
                if (countStatements(spore) > 1) return true;
                return self.statementsForce(spore);
            },
            .value => return self.bodyHasBareExprOrComment(spore),
        }
    }
};

const Span = struct {
    beg: usize,
    end: usize,
};

/// layoutRowNode returns a LUT case's layout node, or null for a real
/// key/value case. A comment case keeps its Comment node in both member
/// slots.
fn layoutRowNode(row: ast.Row) ?ast.Node {
    if (ast.isLayout(row[0])) return row[0];
    if (ast.isLayout(row[1])) return row[1];
    return null;
}

/// pairsHaveLayout reports whether any of a pair list's cases is layout (a
/// comment) rather than a key/value pair.
fn pairsHaveLayout(rows: []const ast.Row) bool {
    for (rows) |row| {
        if (layoutRowNode(row) != null) return true;
    }
    return false;
}

fn unionSpan(a: ?Span, b: ?Span) ?Span {
    if (a) |x| {
        if (b) |y| {
            return .{ .beg = @min(x.beg, y.beg), .end = @max(x.end, y.end) };
        }
        return x;
    }
    return b;
}

/// SporeIterator walks a Spore's elements. A bind occupies three child Nodes
/// (the .Bind node, its label, and its value); a loose statement is one Node.
const SporeIterator = struct {
    spore: ast.Spore,
    i: u32 = 0,

    fn next(self: *SporeIterator) ?ast.Spore.Element {
        if (self.i >= self.spore.nodes.len) return null;
        const elem = self.spore.get(self.i);
        switch (elem) {
            .bind => self.i += 3,
            .loose => self.i += 1,
        }
        return elem;
    }
};

fn sporeElementCount(spore: ast.Spore) usize {
    var n: usize = 0;
    var it = SporeIterator{ .spore = spore };
    while (it.next() != null) n += 1;
    return n;
}

fn collectElements(spore: ast.Spore, out: []ast.Spore.Element) void {
    var it = SporeIterator{ .spore = spore };
    var n: usize = 0;
    while (it.next()) |elem| : (n += 1) {
        out[n] = elem;
    }
}

fn isBindElem(elem: ast.Spore.Element) bool {
    return switch (elem) {
        .bind => true,
        .loose => false,
    };
}

fn countStatements(spore: ast.Spore) usize {
    var n: usize = 0;
    var it = SporeIterator{ .spore = spore };
    while (it.next()) |elem| switch (elem) {
        .bind => n += 1,
        .loose => |node| switch (node.tag) {
            .Newline, .Comment => {},
            else => n += 1,
        },
    };
    return n;
}

fn trimComment(comment: []const u8) []const u8 {
    return std.mem.trimEnd(u8, comment, "\r");
}

fn isAtom(node: ast.Node) bool {
    return switch (node.tag) {
        .Symbol, .DotPair, .ColonPair, .CID, .Prim, .String, .Number => true,
        else => false,
    };
}

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

test "package body: alignment, underscore, and return separation" {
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
            "\\(fs: FS) Init {\n\t{.memfd = fs}\n}",
            "\\(fs: FS) Init {\n\t{.memfd = fs}\n}\n",
        },
        .{
            "(#Struct {.mode = B32})",
            "(#Struct {.mode = B32})\n",
        },
        .{
            "(#Struct {.a = A .b = B})",
            "(#Struct {\n\t.a = A\n\t.b = B\n})\n",
        },
    };
    for (cases) |case| {
        try expectFormat(allocator, case[0], case[1]);
    }
}

test "quotes format and round trip" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "'foo", "'foo\n" },
        .{ "'(a b)", "'(a b)\n" },
        .{ "''x", "''x\n" },
        .{ "x = 'foo", "x = 'foo\n" },
        .{ "x = '(#add 1 2)", "x = '(#add 1 2)\n" },
        .{ "x = '[1, 2]", "x = '[1, 2]\n" },
        // A quoted spore body keeps its block layout.
        .{ "x = '{a = 1\na}", "x = '{\n\ta = 1\n\n\ta\n}\n" },
    };
    for (cases) |case| try expectFormat(allocator, case[0], case[1]);
}

test "collections and comments" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "[1, 2, 3]", "[1, 2, 3]\n" },
        .{ "{1, 2}", "{1, 2}\n" },
        .{ "{x: 1, y: 2}", "{x: 1, y: 2}\n" },
        .{ "{x: 1, y: 2,}", "{\n\tx: 1,\n\ty: 2,\n}\n" },
        .{ "{0: \"a\", 1: \"b\",}", "{\n\t0: \"a\",\n\t1: \"b\",\n}\n" },
        .{ "[1, 2, 3,]", "[\n\t1,\n\t2,\n\t3,\n]\n" },
        .{ "{\"a\", \"b\",}", "{\n\t\"a\",\n\t\"b\",\n}\n" },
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

test "lookup tables format with fat arrows" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "{\"a\" => 1, \"b\" => 2}", "{\"a\" => 1, \"b\" => 2}\n" },
        .{ "{\"a\" => 1, \"b\" => 2,}", "{\n\t\"a\" => 1,\n\t\"b\" => 2,\n}\n" },
        .{ "{0 => \"a\", 1 => \"b\",}", "{\n\t0 => \"a\",\n\t1 => \"b\",\n}\n" },
        // A comment case forces the vertical form and stays on its line.
        .{
            "x = {0 => 1, // c\n 1 => 2}",
            "x = {\n\t0 => 1, // c\n\t1 => 2,\n}\n",
        },
        // An empty literal case value must not strand the enclosing S-expr:
        // the LUT span is recovered past the `=>`.
        .{
            "f = \\() Unit {\n\t(#match (#eq code (B8 0)) {\n\t\t0 => 1,\n\t\t1 => {},\n\t})\n}\n",
            "f = \\() Unit {\n\t(#match (#eq code (B8 0)) {\n\t\t0 => 1,\n\t\t1 => {},\n\t})\n}\n",
        },
    };
    for (cases) |case| {
        try expectFormat(allocator, case[0], case[1]);
    }
}

test "strings are emitted verbatim" {
    const allocator = std.testing.allocator;
    try expectFormat(allocator, "x = \"a\\nb\"", "x = \"a\\nb\"\n");
    // Both delimiters and their contents round-trip: escape sequences are
    // not normalized, and a backtick string's newlines are contents.
    try expectFormat(allocator, "x = `a\\nb`", "x = `a\\nb`\n");
    try expectFormat(allocator, "x = `a\nb`", "x = `a\nb`\n");
    try expectFormat(allocator, "[\"a\", `b\nc`, \"d\"]", "[\n\t\"a\",\n\t`b\nc`,\n\t\"d\",\n]\n");
    try expectFormat(allocator, "[\n\t\"a\",\n\t`b\nc`,\n\t\"d\",\n]\n", "[\n\t\"a\",\n\t`b\nc`,\n\t\"d\",\n]\n");
}

test "comments force vertical layouts and are preserved" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        // A comment in a body keeps its own line; the body goes vertical.
        .{
            "x = \\(a: B32) B32 {\n\t// note\n\t(a)\n}",
            "x = \\(a: B32) B32 {\n\t// note\n\n\t(a)\n}\n",
        },
        .{
            "x = \\(a: B32) B32 {\n\ty = a // trailing\n\t(y)\n}",
            "x = \\(a: B32) B32 {\n\ty = a // trailing\n\n\t(y)\n}\n",
        },
        // A body with only a comment (and no result) stays comment-only.
        .{
            "x = \\(a: B32) B32 {\n\t// only\n}",
            "x = \\(a: B32) B32 {\n\t// only\n}\n",
        },
        // A comment in a table forces it vertical even without a trailing
        // comma, and a trailing comment stays on its row's line.
        .{
            "x = {a: 1, // c\n  b: 2}",
            "x = {\n\ta: 1, // c\n\tb: 2,\n}\n",
        },
        .{
            "x = {\n\t// before\n\ta: 1,\n\t// after\n\tb: 2,\n}",
            "x = {\n\t// before\n\ta: 1,\n\t// after\n\tb: 2,\n}\n",
        },
        // A comment in an array without a trailing comma forces vertical.
        .{
            "x = [\n\t// c\n\t1\n]",
            "x = [\n\t// c\n\t1,\n]\n",
        },
        .{
            "x = [1, // c\n  2]",
            "x = [\n\t1, // c\n\t2,\n]\n",
        },
        // A blank line between comment lines survives (as one blank line) and
        // stays blank: an indent between the newlines would break the run.
        .{
            "x = [\n\t// first\n\n\t// second\n\t1,\n]",
            "x = [\n\t// first\n\n\t// second\n\t1,\n]\n",
        },
        // A forced nested list breaks the enclosing list too.
        .{
            "x = [[1, // c\n 2], 3]",
            "x = [\n\t[\n\t\t1, // c\n\t\t2,\n\t],\n\t3,\n]\n",
        },
        // Comments in a struct type body (an S-expr argument block).
        .{
            "x = (#Struct {\n\t// field\n\t.a = B32\n})",
            "x = (#Struct {\n\t// field\n\t.a = B32\n})\n",
        },
    };
    for (cases) |case| {
        try expectFormat(allocator, case[0], case[1]);
    }
}

test "colon pairs format with a single colon" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "a: b", "a: b\n" },
        // Pairs fold right, so the printed chain re-parses unchanged.
        .{ "a: b: c", "a: b: c\n" },
        // A left-nested pair prints parenthesized so it re-parses the same way.
        .{ "(a: b): c", "(a: b): c\n" },
        .{ "x = {a: 1, b: 2}", "x = {a: 1, b: 2}\n" },
    };
    for (cases) |case| {
        try expectFormat(allocator, case[0], case[1]);
    }
}

test "formatting is idempotent" {
    const allocator = std.testing.allocator;
    const source = "a = 1\nbb = 2\n_ = (f 3)\nccc = 4\n\n(result)\n";

    var nodes: std.ArrayList(ast.Node) = .empty;
    defer nodes.deinit(allocator);
    var diags: std.ArrayList(Diagnostic) = .empty;
    defer diags.deinit(allocator);
    try parser.parse(allocator, source, &nodes, &diags);

    var out1: std.Io.Writer.Allocating = .init(allocator);
    defer out1.deinit();
    try printAST(&out1.writer, allocator, source, nodes.items, nodes.items[nodes.items.len - 1]);

    var nodes2: std.ArrayList(ast.Node) = .empty;
    defer nodes2.deinit(allocator);
    try parser.parse(allocator, out1.written(), &nodes2, &diags);
    var out2: std.Io.Writer.Allocating = .init(allocator);
    defer out2.deinit();
    try printAST(&out2.writer, allocator, out1.written(), nodes2.items, nodes2.items[nodes2.items.len - 1]);

    try std.testing.expectEqualStrings(out1.written(), out2.written());
}

fn expectFormat(allocator: std.mem.Allocator, source: []const u8, expected: []const u8) anyerror!void {
    var nodes: std.ArrayList(ast.Node) = .empty;
    defer nodes.deinit(allocator);
    var diags: std.ArrayList(Diagnostic) = .empty;
    defer diags.deinit(allocator);
    try parser.parse(allocator, source, &nodes, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try printAST(&out.writer, allocator, source, nodes.items, nodes.items[nodes.items.len - 1]);
    try std.testing.expectEqualStrings(expected, out.written());

    // Formatting the output again must be a no-op.
    var nodes2: std.ArrayList(ast.Node) = .empty;
    defer nodes2.deinit(allocator);
    try parser.parse(allocator, out.written(), &nodes2, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
    var out2: std.Io.Writer.Allocating = .init(allocator);
    defer out2.deinit();
    try printAST(&out2.writer, allocator, out.written(), nodes2.items, nodes2.items[nodes2.items.len - 1]);
    try std.testing.expectEqualStrings(out.written(), out2.written());
}
