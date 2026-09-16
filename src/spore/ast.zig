const std = @import("std");

pub const AST = struct {
    pub const Tag = enum {
        SExpr,
        Newline,
        Comment,
        Tuple,
        Array,
        Table,
        CID,
        Prim,
        Symbol,
        String,
        Number,
        Lambda,
        Lazy,
        Body,
    };

    beg: u32,
    end: u32,
    parsed: union(Tag) {
        SExpr: SExpr,
        Newline,
        Comment: Comment,
        Tuple: Tuple,
        Array: Array,
        Table: Table,
        CID: CID,
        Prim: Prim,
        Symbol: Symbol,
        String: String,
        Number: Number,
        Lambda: Lambda,
        Lazy: Lazy,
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

    pub const Table = struct {
        rows: []const Pair,
        trailing_comma: bool,
    };

    /// Body is a `{expr...}` node: a sequence of expressions without commas,
    /// used for a Lambda's body. The expressions are evaluated in order and
    /// the last one is the result.
    pub const Body = []const AST;

    /// Lambda is a `\args ret body` node holding exactly three child nodes:
    /// the arguments table, the return type expression, and the body Body.
    /// It compiles to a spore Proc and does not need to be wrapped in an
    /// SExpr.
    pub const Lambda = *[3]AST;

    /// e.g. \Array[Bit, 32] { 123 }
    pub const Lazy = *[2]AST;

    /// Prim is a `#name` primitive token: a slice into source carrying the
    /// primitive's name. The AST makes no judgement about whether the name
    /// denotes a real primitive; that is a semantic concern (the compiler
    /// resolves names to its own Prim enum), so an unknown `#name` parses
    /// fine and fails only when it is compiled.
    pub const Prim = []const u8;
};
