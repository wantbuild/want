const std = @import("std");
const ast_mod = @import("ast.zig");

pub fn printAST(writer: *std.Io.Writer, ast: ast_mod.AST) !void {
    try printNode(writer, ast, true);
}

fn printNode(writer: *std.Io.Writer, node: ast_mod.AST, top_level: bool) anyerror!void {
    switch (node.parsed) {
        .SExpr => |nodes| {
            if (!top_level) try writer.writeByte('(');
            try printNodeList(writer, nodes, " ");
            if (!top_level) try writer.writeByte(')');
        },
        .Newline => try writer.writeAll("\n\n"),
        .Comment => |comment| try writer.writeAll(comment),
        .Tuple => |nodes| {
            try writer.writeByte('{');
            try printNodeList(writer, nodes, ", ");
            try writer.writeByte('}');
        },
        .Body => |elems| {
            if (!top_level) try writer.writeByte('{');
            for (elems, 0..) |elem, i| {
                if (i != 0) try writer.writeAll(" ");
                switch (elem) {
                    .assign => |a| {
                        try printLabel(writer, a.label);
                        try writer.writeAll(" = ");
                        try printNode(writer, a.value, false);
                    },
                    .single => |expr| try printNode(writer, expr.*, false),
                }
            }
            if (!top_level) try writer.writeByte('}');
        },
        .Array => |nodes| {
            try writer.writeByte('[');
            try printNodeList(writer, nodes, ", ");
            try writer.writeByte(']');
        },
        .Table => |table| {
            try writer.writeByte('{');
            for (table.rows, 0..) |pair, i| {
                if (i != 0) try writer.writeAll(", ");
                try printNode(writer, pair.left, false);
                try writer.writeAll(": ");
                try printNode(writer, pair.right, false);
            }
            if (table.trailing_comma) try writer.writeByte(',');
            try writer.writeByte('}');
        },
        .Inputs => |rows| {
            try writer.writeByte('(');
            for (rows, 0..) |pair, i| {
                if (i != 0) try writer.writeAll(", ");
                try printNode(writer, pair.left, false);
                try writer.writeAll(": ");
                try printNode(writer, pair.right, false);
            }
            try writer.writeByte(')');
        },
        .CID => |cid| {
            try writer.writeByte('@');
            for (cid.cid) |byte| {
                try writer.print("{x:0>2}", .{byte});
            }
        },
        .Prim => |prim| {
            try writer.writeByte('#');
            try writer.writeAll(prim);
        },
        .Symbol => |symbol| try writer.writeAll(symbol),
        .QSymbol => |q| {
            try writer.writeAll(q.qual);
            try writer.writeByte('.');
            try writer.writeAll(q.sym);
        },
        .Lambda => |children| {
            try writer.writeByte('\\');
            try printNode(writer, children[0], false);
            try writer.writeByte(' ');
            try printNode(writer, children[1], false);
            try writer.writeByte(' ');
            try printNode(writer, children[2], false);
        },
        .Lazy => |children| {
            try writer.writeByte('~');
            try printNode(writer, children[0], false);
            try writer.writeByte(' ');
            try printNode(writer, children[1], false);
        },
        .String => |string| {
            try writer.writeByte('"');
            for (string) |ch| {
                switch (ch) {
                    '\\' => try writer.writeAll("\\\\"),
                    '"' => try writer.writeAll("\\\""),
                    '\n' => try writer.writeAll("\\n"),
                    '\r' => try writer.writeAll("\\r"),
                    '\t' => try writer.writeAll("\\t"),
                    else => try writer.writeByte(ch),
                }
            }
            try writer.writeByte('"');
        },
        .Number => |number| try writer.writeAll(number),
    }
}

fn printNodeList(writer: *std.Io.Writer, nodes: []const ast_mod.AST, separator: []const u8) anyerror!void {
    for (nodes, 0..) |node, i| {
        if (i != 0) try writer.writeAll(separator);
        try printNode(writer, node, false);
    }
}

/// printLabel writes an assignment label: a plain symbol, an export
/// (`.sym`), or a qualified symbol (`qual.sym`).
fn printLabel(writer: *std.Io.Writer, label: ast_mod.AST.AssignLabel) !void {
    switch (label) {
        .sym => |s| try writer.writeAll(s),
        .qsym => |q| {
            if (q.qual.len > 0) {
                try writer.writeAll(q.qual);
                try writer.writeByte('.');
            } else {
                try writer.writeByte('.');
            }
            try writer.writeAll(q.sym);
        },
    }
}
