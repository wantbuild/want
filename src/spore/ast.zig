const std = @import("std");

pub const AST = struct {
    pub const Node = enum {
        SExpr,
        Newline,
        Comment,
        Product,
        Array,
        Table,
        CID,
        Prim,
        Symbol,
        String,
        Number,
        Lambda,
        Body,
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
        CID: CID,
        Prim: Prim,
        Symbol: Symbol,
        String: String,
        Number: Number,
        Lambda: Lambda,
        Body: Body,
    },

    pub const SExpr = []const AST;
    pub const Comment = []const u8;
    pub const Tuple = []const AST;
    pub const Array = []const AST;
    pub const Symbol = []const u8;
    pub const String = []const u8;
    pub const Number = []const u8;

    /// CID is a content address literal `@<64 hex digits>`: a raw 256-bit
    /// hash. It is not itself a reference; in a `(Ref T)` position it coerces
    /// to the typed reference (same 256 bits, tagged with T).
    pub const CID = struct {
        cid: [32]u8,
    };

    pub const Pair = struct {
        left: AST,
        right: AST,
    };

    pub const Table = []Pair;

    /// Body is a `{expr...}` node: a sequence of expressions without commas,
    /// used for a Lambda's body. The expressions are evaluated in order and
    /// the last one is the result.
    pub const Body = []const AST;

    /// Lambda is a `\args ret body` node holding exactly three child nodes:
    /// the arguments table, the return type expression, and the body Body.
    /// It compiles to a spore Proc and does not need to be wrapped in an
    /// SExpr.
    pub const Lambda = []const AST;

    /// Prim is a `#name` primitive token: a slice into source carrying the
    /// primitive's name. The AST makes no judgement about whether the name
    /// denotes a real primitive; that is a semantic concern (the compiler
    /// resolves names to its own Prim enum), so an unknown `#name` parses
    /// fine and fails only when it is compiled.
    pub const Prim = []const u8;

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
            .Lambda => |children| {
                for (children) |*child| {
                    @constCast(child).deinit(allocator);
                }
                allocator.free(children);
            },
            .Body => |nodes| {
                for (nodes) |*node| {
                    @constCast(node).deinit(allocator);
                }
                allocator.free(nodes);
            },
            .Newline, .Comment, .CID, .Prim, .Symbol, .String, .Number => {},
        }
    }
};
