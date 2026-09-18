const std = @import("std");

pub const AST = struct {
    pub const Tag = enum {
        SExpr,
        Newline,
        Comment,
        Tuple,
        Array,
        Table,
        Inputs,
        CID,
        Prim,
        Symbol,
        QSymbol,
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
        Inputs: Inputs,
        CID: CID,
        Prim: Prim,
        Symbol: Symbol,
        QSymbol: QSymbol,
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

    /// QSymbol is a qualified symbol `qual.sym`: `qual` is the part before the
    /// single dot and `sym` is the part after it. In expression position a
    /// qualified symbol names a value or type exported by an imported module.
    /// As an assignment label, a QSymbol with an empty qualifier (`.sym`)
    /// writes to the body's exported symbols; any other qualifier is a
    /// compile error.
    pub const QSymbol = struct {
        qual: Symbol,
        sym: Symbol,
    };

    /// The size of the buffer symbolName joins a QSymbol's `qual.sym` into.
    pub const symbol_name_buf_len = 1024;

    /// symbolName returns the name a Symbol or QSymbol node denotes. A
    /// QSymbol's joined `qual.sym` form is written into `buf`, which must
    /// outlive the returned slice. Returns null for any other node.
    pub fn symbolName(self: AST, buf: []u8) ?[]const u8 {
        return switch (self.parsed) {
            .Symbol => |s| s,
            .QSymbol => |q| std.fmt.bufPrint(buf, "{s}.{s}", .{ q.qual, q.sym }) catch null,
            else => null,
        };
    }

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

    /// Inputs is a Lambda's parameter list: `(name: Type, ...)`, like a
    /// Table but paren-delimited with commas between inputs. An empty input
    /// list is `()`.
    pub const Inputs = []const Pair;

    /// Body is a sequence of statements: `{stmt...}` inside braces, or a
    /// whole file when parsed as a Body. Statements are evaluated in order.
    /// A statement is either a binding (`label = expr`) or a single
    /// expression. The body's value is its last single expression.
    pub const Body = []const BodyElem;

    /// BodyElem is one statement of a Body: an assignment binding or a
    /// single expression.
    pub const BodyElem = union(enum(u2)) {
        assign: Assign,
        single: *AST,
    };

    /// AssignLabel is the left side of a `label = expr` binding: a plain
    /// Symbol (a local, or `_` to discard the value) or a QSymbol (an
    /// export when its qualifier is empty, an error otherwise).
    pub const AssignLabel = union(enum) {
        sym: Symbol,
        qsym: QSymbol,
    };

    /// Assign is a `label = expr` binding statement. Its value sees the
    /// bindings earlier in the same Body. `beg`/`end` cover the whole
    /// statement (label through value), so diagnostics can point at it.
    pub const Assign = struct {
        beg: u32,
        end: u32,
        label: AssignLabel,
        value: AST,
    };

    /// labelName returns the name the label's symbol part denotes: the bare
    /// symbol itself, or a QSymbol's `sym` (a `.sym` export binds the local
    /// name `sym` too).
    pub fn labelName(label: AssignLabel) []const u8 {
        return switch (label) {
            .sym => |s| s,
            .qsym => |q| q.sym,
        };
    }

    /// isExportLabel reports whether the label writes to the body's exports:
    /// a QSymbol with an empty qualifier (`.sym`).
    pub fn isExportLabel(label: AssignLabel) bool {
        return switch (label) {
            .sym => false,
            .qsym => |q| q.qual.len == 0,
        };
    }

    /// Lambda is a `\inputs ret body` node holding exactly three child
    /// nodes: the inputs list, the return type expression, and the body
    /// Body. It compiles to a spore Proc and does not need to be wrapped in
    /// an SExpr.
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
