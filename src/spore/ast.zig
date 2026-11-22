const std = @import("std");

/// Tag discriminates the various types of AST Nodes
pub const Tag = enum(u5) {
    Fail,
    // buf based
    Newline,
    Comment,
    Symbol,
    Prim,
    CID,
    String,
    Number,

    // node based,
    SExpr,
    Tuple,
    Array,

    LUT,
    Inputs,
    DotPair,
    ColonPair,
    Bind,

    Lambda,
    Lazy,
    Spore,
    Quote,

    _,
};

/// Node is the most compact/efficient form of an AST.
/// Also see Union for the more ergonomic form.
/// beg and end will either be indexes into the slice of nodes, or into the buffer.
/// Node does not own any memory
pub const Node = packed struct(u72) {
    /// beg is the first byte offset in the buffer for buf based tags, or the
    /// index of the first child Node for node based tags.
    beg: u32,
    /// end is one past the last byte offset in the buffer for buf based
    /// tags, or one past the last child Node for node based tags.
    end: u32,
    tag: Tag,
    /// trailing_comma records whether a comma separated literal (Tuple,
    /// Array, LUT) had a comma after its last element.
    trailing_comma: bool,
    /// backticks records whether a String literal was delimited with
    /// backticks rather than with `"`. It is only meaningful for .String
    /// nodes: a backtick string's contents are the value verbatim, while a
    /// double-quoted string's contents hold escape sequences.
    backticks: bool,
    _: u1 = 0, // padding

    /// InitError is returned by init when a Union cannot be turned into a
    /// Node over the given buffer and node array.
    pub const InitError = error{
        /// A slice in the Union does not point into the buffer or the node
        /// array, or the offsets do not fit in u32.
        OutOfBounds,
        /// A Comment, String, or Prim is missing the decoration ("//",
        /// quotes, "#") its tag implies.
        MissingDecoration,
        /// The Union cannot be represented as a Node: CIDs hold raw bytes,
        /// and Bind, DotPair, ColonPair, Lambda, Lazy, and Quote hold their
        /// child Nodes by value, so no offset can be derived for them.
        Unrepresentable,
    };

    /// init builds a Node from a Union. Slices in `x` must already point
    /// into `buf` (buf based tags) or into `nodes` (node based tags): init
    /// records their relative position, it does not copy.
    pub fn init(buf: []const u8, nodes: []const Node, x: Union) InitError!Node {
        return switch (x) {
            // buf based
            .Fail => |s| fromBuf(.Fail, buf, s, "", ""),
            .Symbol => |s| fromBuf(.Symbol, buf, s, "", ""),
            .Number => |s| fromBuf(.Number, buf, s, "", ""),
            .Comment => |s| fromBuf(.Comment, buf, s, "//", "\n"),
            // A Union cannot say which delimiter a String had; init always
            // builds the `"` form. The parser sets backticks directly.
            .String => |s| fromBuf(.String, buf, s, "\"", "\""),
            .Prim => |s| fromBuf(.Prim, buf, s, "#", ""),
            .Newline => |n| make(.Newline, 0, n),

            // node based
            .SExpr => |s| fromNodes(.SExpr, nodes, s),
            .Tuple => |s| fromNodes(.Tuple, nodes, s),
            .Array => |s| fromNodes(.Array, nodes, s),
            .Spore => |s| fromNodes(.Spore, nodes, s.nodes),
            .LUT => |cases| fromPairNodes(.LUT, nodes, cases),
            .Inputs => |pairs| fromPairNodes(.Inputs, nodes, pairs),

            else => error.Unrepresentable,
        };
    }

    /// asUnion returns a Union from this Node.
    /// buf must be the buffer passed to the Parser.
    /// nodes is the additional memory allocated by the parser.
    pub fn asUnion(self: Node, buf: []const u8, nodes: []const Node) Union {
        return switch (self.tag) {
            // An unknown tag has no payload; surface the raw span as Fail.
            _ => .{ .Fail = buf[self.beg..self.end] },
            .Fail => .{ .Fail = buf[self.beg..self.end] },

            // buf based
            .Newline => .{ .Newline = self.end - self.beg },
            // need to remove the proceeding // and, when present, the
            // trailing newline.
            .Comment => blk: {
                const end = if (self.end > self.beg + 2 and buf[self.end - 1] == '\n')
                    self.end - 1
                else
                    self.end;
                break :blk .{ .Comment = buf[self.beg + 2 .. end] };
            },
            .Number => .{ .Number = buf[self.beg..self.end] },
            // need to remove the leading and trailing delimiter, either
            // `"` or a backtick (both one byte). The contents stay raw:
            // for a double-quoted string the caller must decode the escapes
            // (see decodeStringEscapes); a backtick string is the value.
            .String => .{ .String = buf[self.beg + 1 .. self.end - 1] },
            // need to remove leading #
            .Prim => .{ .Prim = buf[self.beg + 1 .. self.end] },
            .Symbol => .{ .Symbol = buf[self.beg..self.end] },
            // need to remove leading @ and decode the hex digits
            .CID => .{ .CID = cidFromHex(buf[self.beg + 1 .. self.end]) },

            // node based
            .SExpr => .{ .SExpr = nodes[self.beg..self.end] },
            .Tuple => .{ .Tuple = nodes[self.beg..self.end] },
            .Array => .{ .Array = nodes[self.beg..self.end] },
            .Spore => .{ .Spore = .{ .nodes = nodes[self.beg..self.end] } },

            // node pair based
            .DotPair => .{ .DotPair = .{ nodes[self.beg], nodes[self.beg + 1] } },
            // ColonPair children are at beg and beg + 1, like DotPair.
            .ColonPair => .{ .ColonPair = .{ nodes[self.beg], nodes[self.beg + 1] } },
            // since Case is just a pair, reinterpret nodes from beg..end as []const Case
            .LUT => .{ .LUT = pairSlice(Case, nodes[self.beg..self.end]) },
            // since Input is just a pair, reinterpret nodes from beg..end as []const Input
            .Inputs => .{ .Inputs = pairSlice(Input, nodes[self.beg..self.end]) },
            // Bind children are relative to the containing Spore's child
            // range; prefer Spore.get to decode them.
            .Bind => .{ .Bind = .{
                .label = nodes[self.beg],
                .value = nodes[self.beg + 1],
            } },
            .Lambda => .{ .Lambda = .{
                .input = nodes[self.beg],
                .out_type = nodes[self.beg + 1],
                .body = nodes[self.beg + 2],
            } },
            .Lazy => .{ .Lazy = .{
                .out_type = nodes[self.beg],
                .body = nodes[self.beg + 1],
            } },
            .Quote => .{ .Quote = .{ .body = nodes[self.beg] } },
        };
    }

    fn make(tag: Tag, beg: u32, end: u32) Node {
        return .{ .beg = beg, .end = end, .tag = tag, .trailing_comma = false, .backticks = false };
    }

    /// fromBuf locates `before ++ s ++ after` in `buf` at the position of
    /// `s`, validating that the decoration is really there.
    fn fromBuf(
        tag: Tag,
        buf: []const u8,
        s: []const u8,
        comptime before: []const u8,
        comptime after: []const u8,
    ) InitError!Node {
        if (s.len == 0 and before.len == 0 and after.len == 0) {
            return make(tag, 0, 0);
        }
        const base = @intFromPtr(buf.ptr);
        const addr = @intFromPtr(s.ptr);
        if (addr < base + before.len) return error.OutOfBounds;
        const off = addr - base;
        if (off > buf.len or s.len > buf.len - off) return error.OutOfBounds;
        const end = off + s.len + after.len;
        if (end > buf.len) return error.OutOfBounds;
        const beg = off - before.len;
        if (!std.mem.eql(u8, buf[beg..off], before)) return error.MissingDecoration;
        if (!std.mem.eql(u8, buf[off + s.len .. end], after)) return error.MissingDecoration;
        return make(tag, try castU32(beg), try castU32(end));
    }

    fn fromNodes(tag: Tag, nodes: []const Node, s: []const Node) InitError!Node {
        if (s.len == 0) return make(tag, 0, 0);
        const base = @intFromPtr(nodes.ptr);
        const addr = @intFromPtr(s.ptr);
        if (addr < base) return error.OutOfBounds;
        const offset = addr - base;
        if (offset % @sizeOf(Node) != 0) return error.OutOfBounds;
        const beg = offset / @sizeOf(Node);
        if (beg > nodes.len or s.len > nodes.len - beg) return error.OutOfBounds;
        return make(tag, try castU32(beg), try castU32(beg + s.len));
    }

    /// fromPairNodes handles the pair valued composites (LUT and Inputs),
    /// whose elements are [2]Node pairs rather than single Nodes.
    fn fromPairNodes(tag: Tag, nodes: []const Node, pairs: []const [2]Node) InitError!Node {
        if (pairs.len == 0) return make(tag, 0, 0);
        const ptr: [*]const Node = @ptrCast(pairs.ptr);
        return fromNodes(tag, nodes, ptr[0 .. pairs.len * 2]);
    }

    fn castU32(x: usize) InitError!u32 {
        return std.math.cast(u32, x) orelse error.OutOfBounds;
    }

    fn pairSlice(comptime T: type, child_nodes: []const Node) []const T {
        const ptr: [*]const T = @ptrCast(child_nodes.ptr);
        return ptr[0 .. child_nodes.len / 2];
    }
};

/// isLayout reports whether a Node is source layout rather than a value: a
/// comment or a run of blank lines. The parser keeps layout nodes in Spore
/// bodies and LUT cases so the source round-trips through the printer;
/// consumers that only want values skip them.
pub fn isLayout(node: Node) bool {
    return node.tag == .Newline or node.tag == .Comment;
}

// Fail is a failure to parse
pub const Fail = []const u8;

pub const Symbol = []const u8;
/// String is the raw contents of a string literal, excluding its delimiters.
/// For a double-quoted literal (`"abc"`) the contents hold escape sequences;
/// decodeStringEscapes turns them into the value. A backtick-delimited
/// literal (Node.backticks) holds the value itself, verbatim.
pub const String = []const u8;
/// Number is a run of numerals, including hex characters, . and _.
pub const Number = []const u8;
/// Prim points to the name of the primitive, not including the proceeding #
pub const Prim = []const u8;
/// Newline is a consequtive run of newlines.
/// 0 is invalid, and never emitted.
pub const Newline = u32;
/// Comment is the text of a comment excluding the proceeding // and trailing newline.
pub const Comment = []const u8;
/// CID is a content address literal `@<64 hex digits>`: a raw 256-bit
/// hash. It is not itself a reference; in a `(Ref T)` position it coerces
/// to the typed reference (same 256 bits, tagged with T).
pub const CID = struct {
    cid: [32]u8,
};

pub const SExpr = []const Node;
/// {a, b, c, ... , x, y, z}
pub const Tuple = []const Node;
/// [a, b, c, ..., x, y, z]
pub const Array = []const Node;
/// Row is a two-node pair as stored by the pair-valued composites (LUT and
/// Inputs). It is not a proper Node.
pub const Row = [2]Node;

/// Case is two nodes separated by a `=>` contained in a LUT.
/// It is not a proper Node.
pub const Case = [2]Node;
/// { ak => av, bk => bv, ... yk => yv, zk => zv}
pub const LUT = []const Case;

// Input is two nodes separated by a : contained in an Inputs
// It is not a proper Node
pub const Input = [2]Node;
/// Inputs is the Input block for a Lambda
/// (a: A, b: B, ... y: Y, z: Z)
pub const Inputs = []const Input;

/// Lambda is a `\inputs ret body` node holding exactly three child
/// nodes: the inputs list (an Inputs node), the return type expression,
/// and the body. It compiles to a spore Proc and does not need to be
/// wrapped in an SExpr.
pub const Lambda = struct {
    /// input is the Inputs node with the lambda's parameters.
    input: Node,
    out_type: Node,
    body: Node,
};

/// e.g. \Array[Bit, 32] { 123 }
pub const Lazy = struct {
    out_type: Node,
    body: Node,
};

/// Quote is a `'node` node: the single child is the quoted expression. It
/// has no compilation of its own: the compiler translates the child into a
/// mycelium value of the #AST type (see DESIGN.md).
pub const Quote = struct {
    body: Node,
};

/// DotPair is two Nodes separated by a `.`: the first is nodes[beg] and the
/// second is nodes[beg + 1]. Each of the two Nodes is a Symbol, or another
/// DotPair when the name has more than two segments. In expression position
/// it names something exported by an imported package (via its first
/// segments) or follows a chain of symbolically named field accesses on a
/// value (e.g. `st.field`). An assignment label with an empty first segment
/// (`.sym`) writes to the body's exported symbols; any other qualified
/// label is a compile error.
pub const DotPair = [2]Node;

/// ColonPair is two value Nodes separated by a `:`. The first is nodes[beg]
/// and the second is nodes[beg + 1]. Its natural type is the two-field
/// Product of the sides' types, and it compiles as a sum literal
/// (`index: payload`) when the expected type is a Sum and the left side is a
/// Number.
pub const ColonPair = [2]Node;

/// Bind is a pair of Nodes separated by an `=` sign: a Node for the label
/// and a Node for the value. A Bind is only found inside a Spore, tagged
/// .Bind; its children are at beg and beg + 1 in the Spore's child range.
pub const Bind = struct {
    /// label is a Symbol node for a local, or a DotPair node for a `.sym`
    /// export.
    label: Node,
    value: Node,
};

/// Spore is a {} delimited section of statements. nodes is the Spore's
/// child range; get decodes the statements from it.
pub const Spore = struct {
    /// nodes is the range of the Spore's child Nodes.
    nodes: []const Node,

    /// Element is a decoded statement of a Spore: a Bind or a loose
    /// expression.
    pub const Element = union(enum) {
        bind: Bind,
        loose: Node,
    };

    /// get returns the element at index i of the Spore's child range. A
    /// .Bind node's label and value are at beg and beg + 1 in the same
    /// range; any other Node is a loose expression.
    pub fn get(self: Spore, i: u32) Element {
        const node = self.nodes[i];
        if (node.tag == .Bind) {
            return .{ .bind = .{
                .label = self.nodes[node.beg],
                .value = self.nodes[node.beg + 1],
            } };
        }
        return .{ .loose = node };
    }
};

/// Union is an ergonomic view of a syntax tree.
/// It is created by the Node.asUnion method.
pub const Union = union(Tag) {
    // Fields must stay in the same order as Tag.
    Fail: Fail,
    Newline: Newline,
    Comment: Comment,
    Symbol: Symbol,
    Prim: Prim,
    CID: CID,
    String: String,
    Number: Number,

    SExpr: SExpr,
    Tuple: Tuple,
    Array: Array,

    LUT: LUT,
    Inputs: Inputs,
    DotPair: DotPair,
    ColonPair: ColonPair,
    Bind: Bind,

    Lambda: Lambda,
    Lazy: Lazy,
    Spore: Spore,
    Quote: Quote,
};

/// cidFromHex decodes the 64 hex digits of a CID literal. The parser has
/// already validated the digits, so invalid input is unreachable.
fn cidFromHex(hex: []const u8) CID {
    var cid: CID = undefined;
    _ = std.fmt.hexToBytes(&cid.cid, hex) catch unreachable;
    return cid;
}

/// escapeSeq decodes one escape sequence of a double-quoted string: `rest`
/// starts at the byte after the backslash. It returns the decoded byte and
/// how many bytes of `rest` the sequence consumed (3 for `\xHH`, 1 for the
/// single-character escapes), or null when `rest` does not start a valid
/// escape. The single table keeps the parser's validation and the decoder in
/// agreement.
pub fn escapeSeq(rest: []const u8) ?struct { byte: u8, len: usize } {
    if (rest.len == 0) return null;
    switch (rest[0]) {
        'n' => return .{ .byte = '\n', .len = 1 },
        't' => return .{ .byte = '\t', .len = 1 },
        'r' => return .{ .byte = '\r', .len = 1 },
        '0' => return .{ .byte = 0, .len = 1 },
        '\\' => return .{ .byte = '\\', .len = 1 },
        '"' => return .{ .byte = '"', .len = 1 },
        'x' => {
            if (rest.len < 3) return null;
            const hi = std.fmt.charToDigit(rest[1], 16) catch return null;
            const lo = std.fmt.charToDigit(rest[2], 16) catch return null;
            return .{ .byte = @as(u8, hi) * 16 + lo, .len = 3 };
        },
        else => return null,
    }
}

/// DecodeError is returned by decodeStringEscapes: an allocation failure, or
/// an escape sequence the parser would have diagnosed.
pub const DecodeError = std.mem.Allocator.Error || error{InvalidStringEscape};

/// decodeStringEscapes returns the value a double-quoted string's raw
/// contents denote: every `\n`, `\t`, `\r`, `\0`, `\\`, `\"`, and `\xHH`
/// sequence becomes its byte. The parser diagnoses invalid escapes as it
/// scans, so this only fails for a caller that ignored its diagnostics; the
/// result is owned by `alloc`.
pub fn decodeStringEscapes(alloc: std.mem.Allocator, raw: []const u8) DecodeError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '\\') {
            out.appendAssumeCapacity(raw[i]);
            i += 1;
            continue;
        }
        const e = escapeSeq(raw[i + 1 ..]) orelse return error.InvalidStringEscape;
        out.appendAssumeCapacity(e.byte);
        i += 1 + e.len;
    }
    return out.toOwnedSlice(alloc);
}
