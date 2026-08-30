const std = @import("std");
const ast_mod = @import("ast.zig");

pub fn printAst(writer: *std.Io.Writer, ast: ast_mod.AST) !void {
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
        .Product => |nodes| {
            try writer.writeByte('{');
            try printNodeList(writer, nodes, ", ");
            try writer.writeByte('}');
        },
        .Body => |nodes| {
            try writer.writeByte('{');
            try printNodeList(writer, nodes, " ");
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
            .eval => try writer.writeAll("#eval"),
            .apply => try writer.writeAll("#apply"),
            .let => try writer.writeAll("#let"),
            ._const => try writer.writeAll("#const"),
            .interact => try writer.writeAll("#interact"),
            .post => try writer.writeAll("#post"),
            .load => try writer.writeAll("#load"),
            ._proc => try writer.writeAll("#proc"),
            .closure => try writer.writeAll("#closure"),
            .def => try writer.writeAll("#def"),
            .import => try writer.writeAll("#import"),
            .main => try writer.writeAll("#main"),
            .match => try writer.writeAll("#match"),
            .cond => try writer.writeAll("#cond"),
            .condNot => try writer.writeAll("#condNot"),
            .concat => try writer.writeAll("#concat"),
            .unite => try writer.writeAll("#unite"),
            .xor => try writer.writeAll("#xor"),
            .add => try writer.writeAll("#add"),
            .eq => try writer.writeAll("#eq"),
            .field => try writer.writeAll("#field"),
            .listslot => try writer.writeAll("#listslot"),
            .typed => try writer.writeAll("#typed"),
            .Array => try writer.writeAll("#Array"),
            .Sum => try writer.writeAll("#Sum"),
            .Product => try writer.writeAll("#Product"),
            .List => try writer.writeAll("#List"),
            .Distinct => try writer.writeAll("#Distinct"),
            .Struct => try writer.writeAll("#Struct"),
            .TaggedUnion => try writer.writeAll("#TaggedUnion"),
            .Bit => try writer.writeAll("#Bit"),
            .Lazy => try writer.writeAll("#Lazy"),
            .Proc => try writer.writeAll("#Proc"),
            .Port => try writer.writeAll("#Port"),
            .lazy => try writer.writeAll("#lazy"),
            .macro => try writer.writeAll("#macro"),
        },
        .Symbol => |symbol| try writer.writeAll(symbol),
        .Lambda => |children| {
            try writer.writeByte('\\');
            try printNode(writer, children[0], false);
            try writer.writeByte(' ');
            try printNode(writer, children[1], false);
            try writer.writeByte(' ');
            try printNode(writer, children[2], false);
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
