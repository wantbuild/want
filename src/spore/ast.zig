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

    /// DotPair is a dotted name: one or more symbols separated by `.`, e.g.
    /// `alpha.beta`. In expression position it names something exported by an
    /// imported module (via its first segments) or follows a chain of
    /// symbolically named field accesses on a value (e.g. `st.field`). An
    /// assignment label with an empty first segment (`.sym`) writes to the
    /// body's exported symbols; any other qualified label is a compile error.
    pub const DotPair = []const Symbol;
    pub const QSymbol = DotPair;

    /// The size of the buffer symbolName joins a DotPair into.
    pub const symbol_name_buf_len = 1024;

    /// joinDotPair writes `parts` joined with `.` into `buf`, returning the
    /// slice of `buf` used, or null if it does not fit. `buf` must outlive
    /// the returned slice.
    pub fn joinDotPair(parts: []const Symbol, buf: []u8) ?[]const u8 {
        var len: usize = 0;
        for (parts, 0..) |p, i| {
            if (i != 0) {
                if (len >= buf.len) return null;
                buf[len] = '.';
                len += 1;
            }
            if (len + p.len > buf.len) return null;
            @memcpy(buf[len .. len + p.len], p);
            len += p.len;
        }
        return buf[0..len];
    }

    /// isExportDotPair reports whether a DotPair is the export form `.sym`:
    /// exactly two segments with an empty first segment.
    pub fn isExportDotPair(parts: DotPair) bool {
        return parts.len == 2 and parts[0].len == 0;
    }

    /// symbolName returns the name a Symbol or QSymbol node denotes. A
    /// QSymbol's joined dotted form is written into `buf`, which must outlive
    /// the returned slice. Returns null for any other node.
    pub fn symbolName(self: AST, buf: []u8) ?[]const u8 {
        return switch (self.parsed) {
            .Symbol => |s| s,
            .QSymbol => |parts| joinDotPair(parts, buf),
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
    /// symbol itself, or a DotPair's last segment (a `.sym` export binds the
    /// local name `sym` too).
    pub fn labelName(label: AssignLabel) []const u8 {
        return switch (label) {
            .sym => |s| s,
            .qsym => |parts| parts[parts.len - 1],
        };
    }

    /// isExportLabel reports whether the label writes to the body's exports:
    /// the export DotPair `.sym`.
    pub fn isExportLabel(label: AssignLabel) bool {
        return switch (label) {
            .sym => false,
            .qsym => |parts| isExportDotPair(parts),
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
