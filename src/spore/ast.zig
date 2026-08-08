const std = @import("std");

pub const AST = struct {
    pub const Node = enum {
        SExpr,
        Newline,
        Comment,
        Product,
        Array,
        Table,
        Ref,
        Prim,
        Symbol,
        String,
        Number,
    };

    beg: u32,
    end: u32,
    parsed: union(Node) {
        SExpr: SExpr,
        Newline,
        Comment: Comment,
        Product: Tuple,
        Array: Array,
        Table: Table,
        Ref: Ref,
        Prim: Prim,
        Symbol: Symbol,
        String: String,
        Number: Number,
    },

    pub const SExpr = []const AST;
    pub const Comment = []const u8;
    pub const Tuple = []const AST;
    pub const Array = []const AST;
    pub const Symbol = []const u8;
    pub const String = []const u8;
    pub const Number = []const u8;

    pub const Ref = struct {
        cid: [32]u8,
    };

    pub const Pair = struct {
        left: AST,
        right: AST,
    };

    pub const Table = []Pair;

    pub const Prim = union(enum) {
        eval,
        apply,
        let,
        _const,
        interact,
        post,
        load,
        _proc,

        Array,
        Sum,
        Product,
        List,
        Distinct,
    };

    pub fn deinit(self: *AST, allocator: std.mem.Allocator) void {
        switch (self.parsed) {
            .SExpr => |nodes| {
                for (nodes) |*node| {
                    @constCast(node).deinit(allocator);
                }
                allocator.free(nodes);
            },
            .Product => |nodes| {
                for (nodes) |*node| {
                    @constCast(node).deinit(allocator);
                }
                allocator.free(nodes);
            },
            .Array => |nodes| {
                for (nodes) |*node| {
                    @constCast(node).deinit(allocator);
                }
                allocator.free(nodes);
            },
            .Table => |pairs| {
                for (pairs) |*pair| {
                    pair.left.deinit(allocator);
                    pair.right.deinit(allocator);
                }
                allocator.free(pairs);
            },
            .Newline, .Comment, .Ref, .Prim, .Symbol, .String, .Number => {},
        }
    }
};
