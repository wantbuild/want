const std = @import("std");

pub const AST = struct {
    beg: u32,
    end: u32,
    tag: Node,

    pub const SExpr = []const AST;
    pub const Product = []const AST;
    pub const Array = []const AST;
    pub const Symbol = []const u8;
    pub const String = []const u8;
    pub const Number = f64;

    pub const Node = union(enum) {
        SExpr: SExpr,
        Newline,
        Comment: Comment,
        Product: Product,
        Array: Array,
        Table: Table,
        Ref: Ref,
        Prim: Prim,
        Symbol: Symbol,
        String: String,
        Number: Number,
    };

    pub const Ref = struct {
        cid: [32]u8,
    };

    pub const Pair = struct {
        left: AST,
        right: AST,
    };

    pub const Comment = []const u8;

    pub const Table = []Pair;

    pub const Prim = enum {
        eval,
        apply,
        let,
        @"const",
        interact,
        post,
        load,
        _proc,

        Array,
        Product,
        List,
        Sum,
        Distinct,
    };

    pub fn deinit(self: *AST, allocator: std.mem.Allocator) void {
        switch (self.tag) {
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
