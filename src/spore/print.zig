const std = @import("std");
const root = @import("root.zig");

pub fn printAst(writer: *std.Io.Writer, ast: root.AST) !void {
    try printNode(writer, ast, true);
}

fn printNode(writer: *std.Io.Writer, ast: root.AST, top_level: bool) anyerror!void {
    switch (ast.tag) {
        .SExpr => |nodes| {
            if (!top_level) try writer.writeByte('(');
            try printNodeList(writer, nodes, " ");
            if (!top_level) try writer.writeByte(')');
        },
        .Newline => try writer.writeAll("\n\n"),
        .Comment => |comment| try writer.writeAll(comment),
        .Product => |nodes| {
            try writer.writeByte('{');
            try printNodeList(writer, nodes, ", ");
            try writer.writeByte('}');
        },
        .Array => |nodes| {
            try writer.writeByte('[');
            try printNodeList(writer, nodes, ", ");
            try writer.writeByte(']');
        },
        .Table => |pairs| {
            try writer.writeByte('{');
            for (pairs, 0..) |pair, i| {
                if (i != 0) try writer.writeAll(", ");
                try printNode(writer, pair.left, false);
                try writer.writeAll(": ");
                try printNode(writer, pair.right, false);
            }
            try writer.writeByte('}');
        },
        .Ref => |ref| {
            try writer.writeByte('@');
            for (ref.cid) |byte| {
                try writer.print("{x:0>2}", .{byte});
            }
        },
        .Prim => |prim| switch (prim) {
            .eval => try writer.writeAll("!eval"),
            .apply => try writer.writeAll("!apply"),
            .let => try writer.writeAll("!let"),
            .def => try writer.writeAll("!def"),
            .interact => try writer.writeAll("!interact"),
            .post => try writer.writeAll("!post"),
            .load => try writer.writeAll("!load"),
            .proc_bang => try writer.writeAll("!proc!"),
        },
        .Symbol => |symbol| try writer.writeAll(symbol),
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
        .Number => |number| try writer.print("{d}", .{number}),
    }
}

fn printNodeList(writer: *std.Io.Writer, nodes: []const root.AST, separator: []const u8) anyerror!void {
    for (nodes, 0..) |node, i| {
        if (i != 0) try writer.writeAll(separator);
        try printNode(writer, node, false);
    }
}
