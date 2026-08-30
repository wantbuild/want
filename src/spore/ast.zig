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
        Ref: Ref,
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

    pub const Ref = struct {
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

    pub const Prim = union(enum) {
        eval,
        apply,
        let,
        _const,
        interact,
        post,
        load,
        _proc,
        closure,

        def,
        import,
        main,
        match,
        cond,
        condNot,
        concat,
        unite,
        xor,
        add,
        eq,
        field,
        listslot,
        typed,

        Array,
        Sum,
        Product,
        List,
        Distinct,
        Struct,
        TaggedUnion,
        Bit,
        Lazy,
        Proc,
        Port,

        lazy,
        macro,
    };

    /// primFromName resolves a symbol's text to its primitive, or null when
    /// the name is not a primitive. It is the single name->Prim mapping used
    /// both by the parser (for `#name` tokens) and by the compiler (to resolve
    /// Symbols to primitives at compile time).
    pub fn primFromName(name: []const u8) ?Prim {
        const prims = .{
            .{ "eval", Prim.eval },
            .{ "apply", Prim.apply },
            .{ "let", Prim.let },
            .{ "const", Prim._const },
            .{ "interact", Prim.interact },
            .{ "post", Prim.post },
            .{ "load", Prim.load },
            .{ "proc", Prim._proc },
            .{ "closure", Prim.closure },
            .{ "def", Prim.def },
            .{ "import", Prim.import },
            .{ "main", Prim.main },
            .{ "match", Prim.match },
            .{ "cond", Prim.cond },
            .{ "condNot", Prim.condNot },
            .{ "concat", Prim.concat },
            .{ "unite", Prim.unite },
            .{ "xor", Prim.xor },
            .{ "add", Prim.add },
            .{ "eq", Prim.eq },
            .{ "field", Prim.field },
            .{ "listslot", Prim.listslot },
            .{ "typed", Prim.typed },
            .{ "Array", Prim.Array },
            .{ "Sum", Prim.Sum },
            .{ "Product", Prim.Product },
            .{ "List", Prim.List },
            .{ "Distinct", Prim.Distinct },
            .{ "Struct", Prim.Struct },
            .{ "TaggedUnion", Prim.TaggedUnion },
            .{ "Bit", Prim.Bit },
            .{ "Lazy", Prim.Lazy },
            .{ "Proc", Prim.Proc },
            .{ "Port", Prim.Port },
            .{ "lazy", Prim.lazy },
            .{ "macro", Prim.macro },
        };
        inline for (prims) |p| {
            if (std.mem.eql(u8, name, p[0])) return p[1];
        }
        return null;
    }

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
            .Newline, .Comment, .Ref, .Prim, .Symbol, .String, .Number => {},
        }
    }
};
