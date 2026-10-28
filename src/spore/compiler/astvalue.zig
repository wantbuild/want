//! astvalue.zig is the mycelium value form of a spore AST node: the value a
//! quoted expression (`'expr`) evaluates to and the value the `#AST`
//! primitive names. A node is a case of a TaggedUnion Distinct, one case per
//! ast.Tag (plus `bind` for a Spore statement); composite cases hold their
//! children as AnyValue-wrapped AstValues, which keeps the type descriptor
//! finite while the value stays a tree. Because the type is a TaggedUnion,
//! spore code can construct one (`(#AST {.symbol = "x"})`), inspect it
//! (`(#which ast)`, `ast.case`), and compare it (`#eq`).
const std = @import("std");
const ast = @import("../ast.zig");
const astx = @import("astx.zig");
const myc = @import("mycelium");
const stores = @import("stores");
const zmyc = @import("zigcelium");

/// ast_text_name is the synthetic source name decoded leaf text is recorded
/// under, so a diagnostic on a decoded node still has a location.
const ast_text_name = "<ast>";

/// StringPayload is a String literal's raw contents plus whether it was
/// backtick-delimited (a raw string). The contents stay raw: escapes in a
/// double-quoted literal are decoded by its consumer, so the value round
/// trips back to the same literal.
pub const StringPayload = myc.Product(&.{ myc.String, bool });

/// AstValue is the value of one AST node. Leaf cases carry the node's text
/// (raw, undecoded), a Newline carries its run length, and a CID its 32
/// bytes. Composite cases carry their child nodes in order, each an
/// AnyValue-wrapped AstValue.
pub const AstValue = union(enum) {
    fail: myc.String,
    newline: u32,
    comment: myc.String,
    symbol: myc.String,
    prim: myc.String,
    cid: [32]u8,
    string: StringPayload,
    number: myc.String,
    sexpr: []const myc.AnyValue,
    tuple: []const myc.AnyValue,
    array: []const myc.AnyValue,
    lut: []const myc.AnyValue,
    inputs: []const myc.AnyValue,
    dotpair: []const myc.AnyValue,
    colonpair: []const myc.AnyValue,
    /// bind is a Spore statement: children are its label and value.
    bind: []const myc.AnyValue,
    lambda: []const myc.AnyValue,
    lazy: []const myc.AnyValue,
    spore: []const myc.AnyValue,
    quote: []const myc.AnyValue,
};

/// marshaledType is the mycelium (marshaled) type of an AstValue. It is the
/// Distinct a value of the #AST type carries.
pub const marshaledType = zmyc.typeOfMarshal(AstValue);

/// anyType derives and posts the #AST descriptor: the AnyType a quoted
/// value's `_type` is.
pub fn anyType(io: std.Io, wo: stores.WO) !myc.AnyType {
    return zmyc.deriveAnyType(marshaledType, io, wo);
}

/// makeAnyValue encodes `node` and wraps it as an AnyValue of the #AST type.
/// It is the value a quote evaluates to.
pub fn makeAnyValue(alloc: std.mem.Allocator, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, tree: astx.Tree, node: ast.Node) anyerror!myc.AnyValue {
    return zmyc.makeAnyValueCtx(zctx, AstValue, io, try encode(alloc, zctx, io, wo, tree, node));
}

/// encode translates `node` of `tree` into an AstValue, posting each child
/// as its own AnyValue. The result's slices are page-allocated and live for
/// the process, like the compiler's other compile-time data: the compiler is
/// not a long-lived server and frees no per-node compile temporaries.
pub fn encode(alloc: std.mem.Allocator, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, tree: astx.Tree, node: ast.Node) anyerror!AstValue {
    return switch (tree.asUnion(node)) {
        .Fail => |s| .{ .fail = try myc.String.init(io, wo, s) },
        .Newline => |n| .{ .newline = n },
        .Comment => |s| .{ .comment = try myc.String.init(io, wo, s) },
        .Symbol => |s| .{ .symbol = try myc.String.init(io, wo, s) },
        .Prim => |s| .{ .prim = try myc.String.init(io, wo, s) },
        .CID => |c| .{ .cid = c.cid },
        .String => |s| .{ .string = .{ .data = .{
            .@"0" = try myc.String.init(io, wo, s),
            .@"1" = node.backticks,
        } } },
        .Number => |s| .{ .number = try myc.String.init(io, wo, s) },
        .SExpr => |kids| .{ .sexpr = try encodeKids(alloc, zctx, io, wo, tree, kids) },
        .Tuple => |kids| .{ .tuple = try encodeKids(alloc, zctx, io, wo, tree, kids) },
        .Array => |kids| .{ .array = try encodeKids(alloc, zctx, io, wo, tree, kids) },
        .LUT => |cases| .{ .lut = try encodePairs(alloc, zctx, io, wo, tree, cases) },
        .Inputs => |pairs| .{ .inputs = try encodePairs(alloc, zctx, io, wo, tree, pairs) },
        .DotPair => |pair| .{ .dotpair = try encodeKids(alloc, zctx, io, wo, tree, &pair) },
        .ColonPair => |pair| .{ .colonpair = try encodeKids(alloc, zctx, io, wo, tree, &pair) },
        .Bind => |bind| .{ .bind = try encodeKids(alloc, zctx, io, wo, tree, &.{ bind.label, bind.value }) },
        .Lambda => |lam| .{ .lambda = try encodeKids(alloc, zctx, io, wo, tree, &.{ lam.input, lam.out_type, lam.body }) },
        .Lazy => |lazy| .{ .lazy = try encodeKids(alloc, zctx, io, wo, tree, &.{ lazy.out_type, lazy.body }) },
        .Spore => |spore| .{ .spore = try encodeSpore(alloc, zctx, io, wo, tree, spore) },
        .Quote => |quote| .{ .quote = try encodeKids(alloc, zctx, io, wo, tree, &.{quote.body}) },
    };
}

fn encodeKids(alloc: std.mem.Allocator, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, tree: astx.Tree, kids: []const ast.Node) anyerror![]const myc.AnyValue {
    const page = alloc;
    const out = try page.alloc(myc.AnyValue, kids.len);
    for (kids, 0..) |kid, i| out[i] = try makeAnyValue(alloc, zctx, io, wo, tree, kid);
    return out;
}

/// encodePairs flattens the pair-valued composites (LUT cases and Lambda
/// inputs) into one child list, two entries per pair, matching the compact
/// AST's storage order.
fn encodePairs(alloc: std.mem.Allocator, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, tree: astx.Tree, pairs: []const [2]ast.Node) anyerror![]const myc.AnyValue {
    const page = alloc;
    const out = try page.alloc(myc.AnyValue, pairs.len * 2);
    for (pairs, 0..) |pair, i| {
        out[i * 2] = try makeAnyValue(alloc, zctx, io, wo, tree, pair[0]);
        out[i * 2 + 1] = try makeAnyValue(alloc, zctx, io, wo, tree, pair[1]);
    }
    return out;
}

/// encodeSpore encodes a Spore's statements in order: each bind becomes a
/// `bind` case carrying its label and value, and each loose expression its
/// own node. The compact form's Bind pseudo-nodes exist only inside the
/// Spore's child range, so the element iterator is the way to read them.
fn encodeSpore(alloc: std.mem.Allocator, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, tree: astx.Tree, spore: ast.Spore) anyerror![]const myc.AnyValue {
    const page = alloc;
    var out: std.ArrayList(myc.AnyValue) = .empty;
    defer out.deinit(page);
    var it = astx.ElementIterator{ .tree = tree, .spore = spore };
    while (it.next()) |elem| {
        const v: AstValue = switch (elem) {
            .bind => |b| .{ .bind = try encodeKids(alloc, zctx, io, wo, tree, &.{ b.label, b.value }) },
            .loose => |n| try encode(alloc, zctx, io, wo, tree, n),
        };
        try out.append(page, try zmyc.makeAnyValueCtx(zctx, AstValue, io, v));
    }
    return out.toOwnedSlice(page);
}

/// decodeAnyValue checks `av` against the #AST descriptor and rebuilds the
/// node it holds in `builder`: leaf text is appended to the builder's buffer
/// (under a synthetic source name) and composite children to its node array,
/// contiguously, so the returned Node's range is valid. The appended bytes
/// stay owned by the builder for the rest of the compile.
pub fn decodeAnyValue(
    builder: *astx.Builder,
    zctx: *zmyc.Ctx,
    io: std.Io,
    ro: stores.RO,
    alloc: std.mem.Allocator,
    av: myc.AnyValue,
) anyerror!ast.Node {
    const expected = try zctx.anyTypeOf(marshaledType, io);
    // Decoding allocates unmarshalled child values and temporary text; only
    // the builder's buffer and node array outlive the call.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var dec = Decoder{ .builder = builder, .io = io, .ro = ro, .alloc = arena.allocator(), .expected = expected };
    return dec.decodeNode(try dec.decodeChild(av));
}

/// Decoder turns an encoded AstValue back into ast.Nodes in a Builder.
const Decoder = struct {
    builder: *astx.Builder,
    io: std.Io,
    ro: stores.RO,
    alloc: std.mem.Allocator,
    expected: myc.AnyType,

    /// kid checks one child AnyValue's type against #AST and loads it.
    fn decodeChild(self: *Decoder, av: myc.AnyValue) anyerror!AstValue {
        if (av._type.type2 != self.expected.type2 or av._type.ref.cid != self.expected.ref.cid) {
            return error.InvalidASTValue;
        }
        const raw = try myc.load(marshaledType, self.io, self.ro, av.ref.cast(marshaledType));
        return zmyc.unmarshal(AstValue, self.alloc, self.io, self.ro, raw);
    }

    fn decodeNode(self: *Decoder, v: AstValue) anyerror!ast.Node {
        return switch (v) {
            .fail => |s| self.leaf(.Fail, s, "", ""),
            .newline => |n| self.newline(n),
            .comment => |s| self.leaf(.Comment, s, "//", ""),
            .symbol => |s| self.leaf(.Symbol, s, "", ""),
            .prim => |s| self.leaf(.Prim, s, "#", ""),
            .cid => |c| self.cidNode(c),
            .string => |p| self.stringNode(p),
            .number => |s| self.leaf(.Number, s, "", ""),
            .sexpr => |kids| self.list(.SExpr, kids),
            .tuple => |kids| self.list(.Tuple, kids),
            .array => |kids| self.list(.Array, kids),
            .lut => |kids| self.pairList(.LUT, kids),
            .inputs => |kids| self.pairList(.Inputs, kids),
            .dotpair => |kids| self.fixed(.DotPair, kids, 2),
            .colonpair => |kids| self.fixed(.ColonPair, kids, 2),
            // A bind is only meaningful as a spore element; it has no node
            // form on its own.
            .bind => return error.InvalidASTValue,
            .lambda => |kids| self.fixed(.Lambda, kids, 3),
            .lazy => |kids| self.fixed(.Lazy, kids, 2),
            .spore => |kids| self.spore(kids),
            .quote => |kids| self.fixed(.Quote, kids, 1),
        };
    }

    /// leaf writes `before ++ text ++ after` into the builder's buffer and
    /// returns the node spanning it. The decoration is what the Node's
    /// asUnion strips again (`#` for a Prim, `//` for a Comment, delimiters
    /// for a String).
    fn leaf(self: *Decoder, tag: ast.Tag, s: myc.String, before: []const u8, after: []const u8) anyerror!ast.Node {
        const text = try self.stringBytes(s);
        defer self.alloc.free(text);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.alloc);
        try buf.appendSlice(self.alloc, before);
        try buf.appendSlice(self.alloc, text);
        try buf.appendSlice(self.alloc, after);
        const base = try self.builder.addText(ast_text_name, buf.items);
        return astx.makeNode(tag, base, base + buf.items.len, false);
    }

    fn newline(self: *Decoder, n: u32) anyerror!ast.Node {
        if (n == 0) return error.InvalidASTValue;
        const text = try self.alloc.alloc(u8, n);
        defer self.alloc.free(text);
        @memset(text, '\n');
        const base = try self.builder.addText(ast_text_name, text);
        return astx.makeNode(.Newline, base, base + n, false);
    }

    fn cidNode(self: *Decoder, c: [32]u8) anyerror!ast.Node {
        const hex = std.fmt.bytesToHex(c, .lower);
        var buf: [65]u8 = undefined;
        buf[0] = '@';
        @memcpy(buf[1..], &hex);
        const base = try self.builder.addText(ast_text_name, &buf);
        return astx.makeNode(.CID, base, base + buf.len, false);
    }

    fn stringNode(self: *Decoder, p: StringPayload) anyerror!ast.Node {
        const raw = try self.stringBytes(p.data.@"0");
        defer self.alloc.free(raw);
        const backticks = p.data.@"1";
        const delim: u8 = if (backticks) '`' else '"';
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.alloc);
        try buf.append(self.alloc, delim);
        try buf.appendSlice(self.alloc, raw);
        try buf.append(self.alloc, delim);
        const base = try self.builder.addText(ast_text_name, buf.items);
        var node = astx.makeNode(.String, base, base + buf.items.len, false);
        node.backticks = backticks;
        return node;
    }

    fn stringBytes(self: *Decoder, s: myc.String) anyerror![]u8 {
        const buf = try self.alloc.alloc(u8, s.len);
        errdefer self.alloc.free(buf);
        if (s.len == 0) return buf;
        const n = try myc.readString(self.io, self.ro, s, buf);
        if (n != s.len) return error.InvalidASTValue;
        return buf;
    }

    /// list decodes every child and appends the child nodes contiguously, so
    /// the returned composite's range covers exactly them.
    fn list(self: *Decoder, tag: ast.Tag, kids: []const myc.AnyValue) anyerror!ast.Node {
        const nodes = try self.alloc.alloc(ast.Node, kids.len);
        defer self.alloc.free(nodes);
        for (kids, 0..) |kid, i| nodes[i] = try self.decodeNode(try self.decodeChild(kid));
        return self.appendList(tag, nodes);
    }

    fn pairList(self: *Decoder, tag: ast.Tag, kids: []const myc.AnyValue) anyerror!ast.Node {
        if (kids.len % 2 != 0) return error.InvalidASTValue;
        return self.list(tag, kids);
    }

    fn fixed(self: *Decoder, tag: ast.Tag, kids: []const myc.AnyValue, want: usize) anyerror!ast.Node {
        if (kids.len != want) return error.InvalidASTValue;
        return self.list(tag, kids);
    }

    fn appendList(self: *Decoder, tag: ast.Tag, nodes: []const ast.Node) anyerror!ast.Node {
        const beg = self.builder.nodes.items.len;
        try self.builder.nodes.appendSlice(self.builder.gpa, nodes);
        return astx.makeNode(tag, beg, self.builder.nodes.items.len, false);
    }

    fn spore(self: *Decoder, kids: []const myc.AnyValue) anyerror!ast.Node {
        const beg = self.builder.nodes.items.len;
        for (kids) |kid| {
            switch (try self.decodeChild(kid)) {
                .bind => |members| {
                    if (members.len != 2) return error.InvalidASTValue;
                    // Decode label and value before laying the bind out: a
                    // composite's descendants are appended while it decodes,
                    // and the bind's three nodes must be adjacent.
                    const label = try self.decodeNode(try self.decodeChild(members[0]));
                    const value = try self.decodeNode(try self.decodeChild(members[1]));
                    const rel: u32 = @intCast(self.builder.nodes.items.len - beg);
                    try self.builder.nodes.append(self.builder.gpa, .{
                        .beg = rel + 1,
                        .end = rel + 3,
                        .tag = .Bind,
                        .trailing_comma = false,
                        .backticks = false,
                    });
                    try self.builder.nodes.append(self.builder.gpa, label);
                    try self.builder.nodes.append(self.builder.gpa, value);
                },
                else => |v| {
                    const n = try self.decodeNode(v);
                    try self.builder.nodes.append(self.builder.gpa, n);
                },
            }
        }
        return astx.makeNode(.Spore, beg, self.builder.nodes.items.len, false);
    }
};
