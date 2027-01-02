pub const std = @import("std");
pub const ast_mod = @import("../ast.zig");
pub const astx = @import("astx.zig");
pub const myc = @import("mycelium");
pub const stores = @import("stores");
pub const zmyc = @import("zigcelium");
pub const myccanon = @import("myccanon");
pub const diag = @import("../diag.zig");
pub const Diagnostics = diag.Diagnostics;
pub const errors = @import("errors.zig");
pub const sc = @import("scope.zig");
pub const astvalue = @import("astvalue.zig");
const full_adder = @import("full_adder.zig");

pub const Scope = sc.Scope;
pub const FileScope = sc.FileScope;
pub const AstIndex = sc.AstIndex;
pub const ValueIndex = sc.ValueIndex;
pub const MacroIndex = sc.MacroIndex;
pub const Capture = sc.Capture;
pub const StructLayout = sc.StructLayout;
pub const StructLayoutField = sc.StructLayoutField;
pub const UnionLayout = sc.UnionLayout;
pub const collectCaptures = sc.collectCaptures;
pub const buildClosureType = sc.buildClosureType;
pub const ClosureParts = sc.ClosureParts;
pub const resolveType = sc.resolveType;
pub const resolveStructLayout = sc.resolveStructLayout;
pub const resolveUnionLayout = sc.resolveUnionLayout;
pub const buildStructType = sc.buildStructType;
pub const buildUnionType = sc.buildUnionType;
pub const retExpected = sc.retExpected;
pub const resolveRetType = sc.resolveRetType;
pub const paramWidth = sc.paramWidth;
pub const expandMacroSyntax = sc.expandMacroSyntax;
pub const resolveHeadPrim = sc.resolveHeadPrim;
pub const classifyLabel = sc.classifyLabel;

/// symbol_name_buf_len is the size of the buffer symbolName/joinDotPair join
/// a dotted name into.
pub const symbol_name_buf_len = astx.symbol_name_buf_len;

/// MVM is the interface to a Mycelium VM: the one operation constant folding
/// and compile-time macro expansion need. codegen owns the type so a Gen can
/// hold a handle (macro expansion evaluates the macro function mid-compile);
/// the Compiler re-exports it as `compiler.MVM`. The compiler never imports
/// mvm; a Session supplies a LocalEval that drives the VM in-process, and the
/// spore executor a RemoteEval that routes each eval through a cacheable
/// mvm.eval job.
pub const MVM = struct {
    data: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// eval evaluates `lazy`, a compiled program together with the
        /// descriptor of the value it produces, and returns the result as an
        /// AnyValue (a lazy whose output is AnyValue yields the boxed value it
        /// produced; any other output is boxed under `lazy.out`).
        /// Temporaries come from `alloc`; `ro`/`wo` are the compilation's
        /// store.
        eval: *const fn (
            data: *anyopaque,
            io: std.Io,
            alloc: std.mem.Allocator,
            ro: stores.RO,
            wo: stores.WO,
            lazy: myc.AnyLazy,
        ) anyerror!myc.AnyValue,
    };

    pub fn eval(self: MVM, io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, lazy: myc.AnyLazy) anyerror!myc.AnyValue {
        return self.vtable.eval(self.data, io, alloc, ro, wo, lazy);
    }
};

/// NodeSpan is a [beg, end] source range.
const NodeSpan = struct { beg: u32, end: u32 };

/// dupeNodes copies a node slice so it stays valid across a macro expansion,
/// which appends to the Builder's node array and can reallocate it.
fn dupeNodes(alloc: std.mem.Allocator, nodes: []const ast_mod.Node) ![]ast_mod.Node {
    return alloc.dupe(ast_mod.Node, nodes);
}

fn nodeSpan(gen: *const Gen, node: ast_mod.Node) NodeSpan {
    const sp = gen.ab.tree().diagSpan(node);
    return .{ .beg = sp[0], .end = sp[1] };
}

fn bindSpan(gen: *const Gen, bind: ast_mod.Bind) NodeSpan {
    const sp = gen.ab.tree().diagBindSpan(bind.label, bind.value);
    return .{ .beg = sp[0], .end = sp[1] };
}

/// recordNodeErr records `e` at `node`'s source range.
fn recordNodeErr(diags: *Diagnostics, gen: *const Gen, e: anyerror, node: ast_mod.Node) !void {
    const sp = nodeSpan(gen, node);
    try errors.recordErr(diags, e, sp.beg, sp.end);
}

/// recordBindErr records `e` at an assignment's source range.
fn recordBindErr(diags: *Diagnostics, gen: *const Gen, e: anyerror, bind: ast_mod.Bind) !void {
    const sp = bindSpan(gen, bind);
    try errors.recordErr(diags, e, sp.beg, sp.end);
}

/// decodeBody decodes a Spore's elements into an owned list of Node-valued
/// elements. Iteration must survive macro expansion, which appends to the
/// Builder's node array and invalidates a Spore's node slice.
fn decodeBody(gen: *Gen, body: ast_mod.Node) !std.ArrayList(ast_mod.Spore.Element) {
    var out: std.ArrayList(ast_mod.Spore.Element) = .empty;
    errdefer out.deinit(gen.alloc);
    const tree = gen.ab.tree();
    const spore = tree.spore(body);
    var it = astx.ElementIterator{ .tree = tree, .spore = spore };
    while (it.next()) |elem| try out.append(gen.alloc, elem);
    return out;
}

/// lastLooseIndex returns the index of the body's last loose expression, or
/// null when the body has none (only assignments and layout). Comments and
/// blank lines are layout, never the result.
fn lastLooseIndex(elems: []const ast_mod.Spore.Element) ?usize {
    var i = elems.len;
    while (i > 0) {
        i -= 1;
        switch (elems[i]) {
            .loose => |n| if (!ast_mod.isLayout(n)) return i,
            .bind => {},
        }
    }
    return null;
}

/// dotSegments flattens a dotted name into its segments in order, appending
/// each segment's Node to `out`. `a.b.c` parses as `((a.b).c)`, so an in-order
/// walk recovers [a, b, c].
fn dotSegments(alloc: std.mem.Allocator, tree: astx.Tree, node: ast_mod.Node, out: *std.ArrayList(ast_mod.Node)) anyerror!void {
    switch (tree.asUnion(node)) {
        .DotPair => |pair| {
            try dotSegments(alloc, tree, pair[0], out);
            try dotSegments(alloc, tree, pair[1], out);
        },
        else => try out.append(alloc, node),
    }
}

/// resolveAnnotation resolves a lambda parameter's type annotation, expanding
/// a syntactic macro (`(Maybe T)`) first. Parameter annotations previously
/// skipped macro expansion, so a macro-typed parameter fell back to an erased
/// AnyValue cell even though the same annotation worked as a return type;
/// that made `#base`/`#which` on the parameter fail and forced callers to
/// wrap a distinct-typed argument in `#anyValue`.
fn resolveAnnotation(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, asts: *const AstIndex, ab: *astx.Builder, macros: *const MacroIndex, annot: ast_mod.Node) anyerror!myc.DynType {
    var ast = annot;
    if (annot.tag == .SExpr) {
        if (try expandMacroSyntax(ab, macros, annot)) |expanded| ast = expanded;
    }
    return resolveType(alloc, io, wo, ro, file_scope, asts, ab.tree(), ast);
}

/// declaredParamsAt builds the declared parameter product of a lambda: each
/// parameter resolves via resolveType to its real type (String, FS, Port,
/// ...), and a parameter whose annotation fails to resolve (or is AnyValue)
/// becomes an opaque 544-bit AnyValue cell. It is the user-visible In of a
/// multi-parameter proc (and of a closure's In field).
pub fn declaredParamsAt(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, asts: *const AstIndex, ab: *astx.Builder, macros: *const MacroIndex, tree: astx.Tree, params: []const [2]ast_mod.Node) !myc.AnyType {
    _ = tree;
    const fields = try alloc.allocWithOptions(myc.AnyType, params.len, std.mem.Alignment.@"1", null);
    defer alloc.free(fields);
    for (params, 0..) |pair, k| {
        const ty = resolveAnnotation(alloc, io, wo, ro, file_scope, asts, ab, macros, pair[1]) catch myc.DynType{ .any_value = .{} };
        fields[k] = try anyTypeFor(io, wo, ty);
    }
    return structAnyType(alloc, io, wo, .product, fields);
}

/// paramCellAt resolves a single parameter's declared type to its AnyType
/// descriptor. A one-parameter proc's input is the parameter cell itself (the
/// mvm apply hands the marshalled argument as the proc's whole input), so the
/// "product" is not nested for a single parameter. A parameter whose annotation
/// fails to resolve (or is AnyValue) becomes an opaque AnyValue cell.
pub fn paramCellAt(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, asts: *const AstIndex, ab: *astx.Builder, macros: *const MacroIndex, tree: astx.Tree, pair: [2]ast_mod.Node) !myc.AnyType {
    _ = tree;
    const ty = resolveAnnotation(alloc, io, wo, ro, file_scope, asts, ab, macros, pair[1]) catch myc.DynType{ .any_value = .{} };
    return anyTypeFor(io, wo, ty);
}

/// declaredInputAt is the full input descriptor of a proc/closure lambda: the
/// declared parameter cell for a one-parameter proc, the declared parameter
/// product for a multi-parameter proc, the empty product for a zero-parameter
/// proc, and Product[Ctx, In] for closures. Ctx is the single capture's type
/// when exactly one variable is captured, otherwise the product of the
/// captured variables' types (the empty product when nothing is captured).
/// A parameter whose annotation fails to resolve (or is AnyValue) becomes an
/// opaque AnyValue cell.
pub fn declaredInputAt(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, asts: *const AstIndex, ab: *astx.Builder, macros: *const MacroIndex, tree: astx.Tree, params: []const [2]ast_mod.Node, closure: bool, captures: []const Capture) !myc.AnyType {
    const in_at = if (params.len == 1)
        try paramCellAt(alloc, io, wo, ro, file_scope, asts, ab, macros, tree, params[0])
    else
        try declaredParamsAt(alloc, io, wo, ro, file_scope, asts, ab, macros, tree, params);
    if (!closure) return in_at;
    const k = captures.len;
    const ctx_fields = try alloc.allocWithOptions(myc.AnyType, k, std.mem.Alignment.@"1", null);
    defer alloc.free(ctx_fields);
    for (captures, 0..) |cap, i| ctx_fields[i] = capType(io, wo, cap) catch try anyTypeFor(io, wo, .{ .any_value = .{} });
    // A one-capture context is the capture cell itself; every other arity is
    // a product (the empty product for zero captures).
    const ctx_at = if (k == 1) ctx_fields[0] else try structAnyType(alloc, io, wo, .product, ctx_fields);
    const fields = try alloc.allocWithOptions(myc.AnyType, 2, std.mem.Alignment.@"1", null);
    defer alloc.free(fields);
    fields[0] = ctx_at;
    fields[1] = in_at;
    return structAnyType(alloc, io, wo, .product, fields);
}

/// MaxParams bounds the number of parameters a lambda may declare; the
/// comptime dispatch below is bounded by it.
pub const MaxParams = 32;

/// MaxFields bounds the number of members one value may have — struct fields,
/// union cases, and product/list elements. A value's shape is data, not
/// dispatch arity, so this is deliberately larger than `MaxParams`; 255 matches
/// the field index's width and the `StructTooManyFields` diagnostic.
pub const MaxFields = 2048;

/// proc_input_flag is recorded in a Proc value's type2.data to mark a proc
/// whose input is In-only, i.e. compiled without the closure-context first
/// parameter (a plain lambda). Closures keep data at 0: their input is
/// Product[Ctx, In]. Call sites read the flag to build the right input shape.
/// type2.data is otherwise unused for PROC types.
pub const proc_input_flag: u24 = 1;

/// LambdaKind selects how a Lambda is compiled (an internal knob; the
/// `#proc`/`#closure` directives were removed):
///
///   * `.auto` — compile a closure only when the lambda closes over any
///     enclosing-scope variable; otherwise compile a plain proc.
///   * `.closure` — always compile a closure (Product[Ctx, In] input), even
///     when the closure context is empty; used to auto-wrap a non-capturing
///     lambda in a closure-typed position.
///   * `.proc` — always compile a plain proc (In-only input); a lambda that
///     closes over enclosing-scope variables is an error.
pub const LambdaKind = enum { auto, closure, proc };

/// numWidth returns the natural bit width of the number `v`: 1 bit for 0/1,
/// otherwise the value's significant bits (42 is 6 bits, not 8). A value that
/// must be a particular width gets it from its expected type (see DESIGN.md,
/// Natural Types).
pub fn numWidth(v: u64) u8 {
    if (v <= 1) return 1;
    return @intCast(64 - @clz(v));
}

/// Code is a compiled expression: the program node it lowered to plus its
/// statically-known bit width (null when the width is dynamic, e.g. an
/// untyped parameter or a function call).
pub const Code = struct {
    node: myc.Builder.Node,
    bits: ?u16 = null,
    /// ty is the statically-known mycelium type of the expression, used by
    /// compileAST to check or coerce an expression against an expected type.
    /// null when the type is dynamic (an untyped parameter, a call) or not
    /// tracked by the (width-based) type model.
    ty: ?myc.DynType = null,
    /// erased marks a binding whose declared type annotation did not resolve.
    /// The declared input descriptor treats it as an AnyValue cell (see
    /// declaredParamsAt), so coercing it to a concrete type must UNWRAP the
    /// cell rather than CAST it.
    erased: bool = false,
    /// ast is the compile-time AST a code value carries, when it has one: a
    /// quote's quoted node, or an AST-valued constant decoded from the store.
    /// `#compileAST` and `#TypeOfEval` consume it; every other lowering
    /// leaves it null.
    ast: ?ast_mod.Node = null,
};

/// ApplyKind selects the instruction a call lowers to: APPLY, or the
/// fault-catching BRACE_APPLY a `#brace` form compiles to.
pub const ApplyKind = enum { apply, brace };

/// Expect classifies a mycelium expected type into what the spore compiler
/// can statically check against. spore's type model tracks bit widths, so an
/// expected `bit` or `Array[Bit, n]` becomes a concrete width; `any_value`,
/// `any_type` and opaque accept anything; anything else spore cannot
/// synthesize from an expression and is `other`.
pub const Expect = union(enum) {
    any,
    bitwidth: u16,
    other,
};

/// isBottom reports whether `ty` is the bottom type: the empty Sum, the type
/// of a `#panic` that never returns a value. It conforms to any expected type
/// because no value is ever produced.
fn isBottom(ty: myc.DynType) bool {
    return switch (ty) {
        .sum => |fs| fs.len == 0,
        else => false,
    };
}

/// classifyExpected maps a mycelium type descriptor to an Expect.
pub fn classifyExpected(exp: myc.DynType) Expect {
    const tag = std.meta.activeTag(exp);
    return switch (tag) {
        .bit => .{ .bitwidth = 1 },
        .array => blk: {
            const a = exp.array;
            if (a.len > 0xffff) break :blk .other;
            if (a.elem.type2.code != .BIT) break :blk .other;
            break :blk .{ .bitwidth = @intCast(a.len) };
        },
        .any_value, .any_type, .opaque_ => .any,
        .port => .other,
        else => .other,
    };
}

/// typesMatch reports whether two static mycelium types are equal in the
/// coarse structural model the compiler reasons about.
pub fn typesMatch(got: myc.DynType, want: myc.DynType) bool {
    const gt = std.meta.activeTag(got);
    if (gt != std.meta.activeTag(want)) return false;
    switch (gt) {
        .array => {
            const g = got.array;
            const w = want.array;
            return g.len == w.len and g.elem.type2.code == w.elem.type2.code;
        },
        else => return true,
    }
}

/// isOneBit reports whether a statically-known type holds a single bit: the
/// leaf Bit or a width-1 Array[Bit, 1] (a B1 unsigned integer). The two are
/// bit-identical, and the analyzer accepts either as a COND gate.
fn isOneBit(t: myc.DynType) bool {
    return switch (t) {
        .bit => true,
        .array => |a| a.len == 1 and a.elem.type2.code == .BIT,
        else => false,
    };
}

/// sameStaticType reports whether two statically-known types are the same
/// for comparison purposes: exact descriptor equality, with the Bit ↔
/// Array[Bit, 1] equivalence. It is stricter than typesMatch (which treats
/// any two Products or Distincts as equal), so `#eq` rejects operands whose
/// runtime layouts are known to differ.
fn sameStaticType(a: myc.DynType, b: myc.DynType) bool {
    if (a.eql(b)) return true;
    return isOneBit(a) and isOneBit(b);
}

/// pipeCompatible reports whether a pipeline's value of type `from` may feed
/// the next step's declared input type `to`: the compiler's usual coarse
/// compatibility, plus the Bit ↔ Array[Bit, 1] equivalence (the two hold the
/// same bit, so a literal compiled into a Bit slot comes back as B1).
fn pipeCompatible(from: myc.DynType, to: myc.DynType) bool {
    return typesMatch(from, to) or (isOneBit(from) and isOneBit(to));
}

/// listCatType returns the common static type of two List-typed operands
/// (their element types must match), or null when either operand is not a
/// statically-known List. It drives the `concat` lowering: two Strings
/// concatenate to a flat List rather than a nested Product.
pub fn listCatType(a: ?myc.DynType, b: ?myc.DynType) ?myc.DynType {
    if (a == null or b == null) return null;
    const at = a.?;
    const bt = b.?;
    if (at != .list or bt != .list) return null;
    if (at.list.elem.type2.code != bt.list.elem.type2.code) return null;
    if (at.list.elem.ref.cid != bt.list.elem.ref.cid) return null;
    return at;
}

/// bitWidthTy returns the mycelium type of a width-n bit string: Array[Bit,
/// n] for every width, including 1 (a bit string is never the leaf Bit). The
/// Bit element descriptor is posted (rather than a zero-ref placeholder),
/// since the runtime type model loads descriptors out of the store.
pub fn bitWidthTy(io: std.Io, wo: stores.WO, width: u32) !myc.DynType {
    return .{ .array = .{ .elem = try anyTypeFor(io, wo, .{ .bit = .{} }), .len = width } };
}

/// canonicalListDynType is the canonical cell a List[T] casts to (and from):
/// Product[Ref[Run[T]], Array[Bit, 32]].
fn canonicalListDynType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, elem: myc.AnyType) !myc.DynType {
    const run = try anyTypeFor(io, wo, .{ .run = .{ .elem = elem } });
    const ref = try myc.AnyType.init(myc.RefType, io, wo, .{ .elem = run });
    // The slice outlives the compile; allocate from the page allocator, as
    // the other resolved-type fields do.
    const fields = try alloc.allocWithOptions(myc.AnyType, 2, std.mem.Alignment.@"1", null);
    fields[0] = ref;
    fields[1] = try anyTypeFor(io, wo, try bitWidthTy(io, wo, 32));
    return .{ .product = fields };
}

/// portType returns the structural spore Port type: both motor and sensor are
/// opaque AnyTypes (void), matching what `myc.Port(void, void)` produces.
/// Spore has no first-class motor/sensor types yet, so every `(Port M S)`
/// reference collapses to the same opaque structural type.
pub fn portType(io: std.Io, wo: stores.WO) !myc.DynType {
    return .{ .port = .{ .motor = try anyTypeFor(io, wo, .{ .product = &.{} }), .sensor = try anyTypeFor(io, wo, .{ .product = &.{} }) } };
}

/// opaqueRefType is the natural type of a bare CID literal: a reference to an
/// opaque pointee (`Ref(Opaque)`), i.e. a 256-bit content address with no
/// statically-known pointee type. In a `(Ref T)` position a CID coerces to the
/// typed reference instead.
pub fn opaqueRefType(io: std.Io, wo: stores.WO) !myc.DynType {
    return .{ .ref = .{ .elem = try anyTypeFor(io, wo, .{ .opaque_ = .{} }) } };
}

/// anyTypeBytes is the tight (padding-free) byte length of an AnyType value.
pub const anyTypeBytes = (@bitSizeOf(myc.AnyType) + 7) / 8;

/// tightBytes returns the packed (padding-free) byte representation of a
/// packed struct value: `@sizeOf` includes alignment padding, but mycelium
/// values are serialized back-to-back at their packed bit size, so constants
/// must be recorded without that trailing padding.
pub fn tightBytes(comptime T: type, x: *const T) []const u8 {
    return std.mem.asBytes(x)[0 .. @bitSizeOf(T) / 8];
}

/// structAnyType packs `fields` into a Product/Sum type descriptor and returns
/// the resulting AnyType.
pub fn structAnyType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, comptime kind: enum { product, sum }, fields: []align(1) const myc.AnyType) !myc.AnyType {
    const n = fields.len;
    const buf = try alloc.alloc(u8, n * anyTypeBytes);
    defer alloc.free(buf);
    for (fields, 0..) |f, i| {
        const fb = std.mem.asBytes(&f);
        @memcpy(buf[i * anyTypeBytes ..][0..anyTypeBytes], fb[0..anyTypeBytes]);
    }
    // The descriptor payload is keyed by the cid of posting its Type2 tag
    // (see dyn.Type.post's sum/product path).
    const sk = stores.hash(0, std.mem.asBytes(&switch (kind) {
        .product => myc.Type2.Product(@intCast(n)),
        .sum => myc.Type2.Sum(@intCast(n)),
    }));
    const cid = try wo.post(io, sk, buf);
    return .{
        .ref = .{ .cid = cid },
        .type2 = switch (kind) {
            .product => myc.Type2.Product(@intCast(n)),
            .sum => myc.Type2.Sum(@intCast(n)),
        },
    };
}

/// anyTypeFor serializes a resolved dyn.Type into its AnyType descriptor,
/// posting any composite descriptors it needs.
/// TODO: remove this and call postAnyType directly.
pub fn anyTypeFor(io: std.Io, wo: stores.WO, ty: myc.DynType) !myc.AnyType {
    return ty.toAnyType(io, wo);
}

/// descAnyType returns the AnyType of a types.zig descriptor value of kind t2:
/// a node holding the descriptor has this static type (`.type2 = t2`).
fn descAnyType(io: std.Io, wo: stores.WO, t2: myc.Type2) !myc.AnyType {
    return anyTypeFor(io, wo, .{ .type2 = t2 });
}

/// bitCastBytes returns a fresh buffer holding the bytes of `x`.
fn bitCastBytes(a: std.mem.Allocator, comptime n: usize, x: anytype) ![]u8 {
    const raw: [n]u8 = @bitCast(x);
    const out = try a.alloc(u8, n);
    @memcpy(out, &raw);
    return out;
}

/// arrayDescBytes encodes a types.Array descriptor (elem AnyType + u32 len).
fn arrayDescBytes(a: std.mem.Allocator, elem: myc.AnyType, len: u32) ![]u8 {
    const out = try a.alloc(u8, 40);
    const eb: [36]u8 = @bitCast(elem);
    @memcpy(out[0..36], &eb);
    std.mem.writeInt(u32, out[36..40], len, .little);
    return out;
}

/// twoAnyTypes encodes a two-AnyType descriptor payload (Proc In/Out, Port
/// motor/sensor).
fn twoAnyTypes(a: std.mem.Allocator, x: myc.AnyType, y: myc.AnyType) ![]u8 {
    const out = try a.alloc(u8, 72);
    const xb: [36]u8 = @bitCast(x);
    const yb: [36]u8 = @bitCast(y);
    @memcpy(out[0..36], &xb);
    @memcpy(out[36..72], &yb);
    return out;
}

/// distinctDescBytes encodes a types.Distinct descriptor (base AnyType + mark
/// AnyValue).
fn distinctDescBytes(a: std.mem.Allocator, x: myc.DistinctType) ![]u8 {
    const out = try a.alloc(u8, 104);
    const bb: [36]u8 = @bitCast(x.base);
    const mb: [68]u8 = @bitCast(x.mark);
    @memcpy(out[0..36], &bb);
    @memcpy(out[36..104], &mb);
    return out;
}

/// packAnyTypes returns a fresh buffer holding the back-to-back AnyType
/// encodings of `fields` (the payload of a types.Product(n)/Sum(n) descriptor).
fn packAnyTypes(a: std.mem.Allocator, fields: []align(1) const myc.AnyType) ![]u8 {
    const bytes = try a.alloc(u8, fields.len * 36);
    for (fields, 0..) |f, k| {
        const fb: [36]u8 = @bitCast(f);
        @memcpy(bytes[k * 36 ..][0..36], &fb);
    }
    return bytes;
}

/// descriptorForType encodes a resolved type `dt` as a types.zig descriptor
/// value: the little-endian bytes a TYPE2 descriptor of the matching kind
/// is built from, plus that descriptor's own AnyType. It is a free function
/// so tests can round-trip it (see the descriptor round-trip test below).
pub fn descriptorForType(a: std.mem.Allocator, io: std.Io, wo: stores.WO, dt: myc.DynType) !Gen.Descriptor {
    switch (dt) {
        .bit => return .{ .bytes = try a.alloc(u8, 0), .ty = try descAnyType(io, wo, myc.Type2.Bit) },
        .opaque_ => return .{ .bytes = try a.alloc(u8, 0), .ty = try descAnyType(io, wo, myc.Type2.Opaque) },
        .any_prog => return .{ .bytes = try a.alloc(u8, 0), .ty = try descAnyType(io, wo, myc.Type2.AnyProg) },
        .any_type => return .{ .bytes = try a.alloc(u8, 0), .ty = try descAnyType(io, wo, myc.Type2.AnyType) },
        .any_value => return .{ .bytes = try a.alloc(u8, 0), .ty = try descAnyType(io, wo, myc.Type2.AnyValue) },
        .any_lazy => return .{ .bytes = try a.alloc(u8, 0), .ty = try descAnyType(io, wo, myc.Type2.AnyLazy) },
        .type2 => |t2| return .{ .bytes = try bitCastBytes(a, 4, t2), .ty = try descAnyType(io, wo, myc.Type2._Type2) },
        .array => |x| return .{ .bytes = try arrayDescBytes(a, x.elem, x.len), .ty = try descAnyType(io, wo, myc.Type2.Array) },
        .ref => |x| return .{ .bytes = try bitCastBytes(a, 36, x.elem), .ty = try descAnyType(io, wo, myc.Type2.Ref) },
        .run => |x| return .{ .bytes = try bitCastBytes(a, 36, x.elem), .ty = try descAnyType(io, wo, myc.Type2.Run) },
        .list => |x| return .{ .bytes = try bitCastBytes(a, 36, x.elem), .ty = try descAnyType(io, wo, myc.Type2.List) },
        .lazy => |x| return .{ .bytes = try bitCastBytes(a, 36, x.out), .ty = try descAnyType(io, wo, myc.Type2.Lazy) },
        .tree => |x| return .{ .bytes = try bitCastBytes(a, 36, x.node), .ty = try descAnyType(io, wo, myc.Type2.Tree) },
        .proc => |x| return .{ .bytes = try twoAnyTypes(a, x.in, x.out), .ty = try descAnyType(io, wo, myc.Type2.Proc) },
        .port => |x| return .{ .bytes = try twoAnyTypes(a, x.motor, x.sensor), .ty = try descAnyType(io, wo, myc.Type2.Port) },
        .distinct => |x| return .{ .bytes = try distinctDescBytes(a, x), .ty = try descAnyType(io, wo, myc.Type2.Distinct) },
        .sum => |fields| return .{ .bytes = try packAnyTypes(a, fields), .ty = try descAnyType(io, wo, myc.Type2.Sum(@intCast(fields.len))) },
        .product => |fields| return .{ .bytes = try packAnyTypes(a, fields), .ty = try descAnyType(io, wo, myc.Type2.Product(@intCast(fields.len))) },
    }
}

pub const distinctTypeBytes = @bitSizeOf(myc.DistinctType) / 8;

/// distinctAnyType posts a Distinct descriptor (base type plus StructDesc
/// mark) and returns the AnyType for it. The descriptor is a plain blob
/// posted directly, since types.post does not recognize Distinct.
pub fn distinctAnyType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, d: myc.DistinctType) !myc.AnyType {
    const buf = try alloc.alloc(u8, distinctTypeBytes);
    defer alloc.free(buf);
    @memcpy(buf, std.mem.asBytes(&d)[0..distinctTypeBytes]);
    // The descriptor payload is keyed by the cid of posting its Type2 tag.
    const sk = stores.hash(0, std.mem.asBytes(&myc.Type2.Distinct));
    const cid = try wo.post(io, sk, buf);
    return .{ .ref = .{ .cid = cid }, .type2 = myc.Type2.Distinct };
}
/// byteType returns the mycelium type of a Byte (Array[Bit, 8]).
pub fn byteType(io: std.Io, dst: stores.WO) !myc.DynType {
    const at = try myc.AnyType.init(myc.BitType, io, dst, myc.BitType{});
    return .{ .array = .{
        .elem = at,
        .len = 8,
    } };
}

/// makeProcValue posts a Proc value whose descriptor names `input_at` as its
/// input type and `out_at` as its output type. `flag` is the In-only probe
/// flag recorded in the type's type2.data for proc-shaped lambdas (0 for
/// closures, whose input is Product[Ctx, In]). Call sites and the static
/// analyzer read the descriptor, so a real return type propagates to callers.
pub fn makeProcValue(io: std.Io, wo: stores.WO, input_at: myc.AnyType, out_at: myc.AnyType, anyprog: myc.AnyProg, flag: u24) !myc.AnyValue {
    const proc_at = try myc.AnyType.init(myc.ProcType, io, wo, .{ .in = input_at, .out = out_at });
    const PT = myc.Proc(anyopaque, anyopaque);
    const val = PT{ .prog = anyprog };
    // The value blob is keyed by the cid of posting the value's type
    // descriptor (values.storeKey); values.post(PT) would key by PT's own
    // opaque-parameterized descriptor, which the erased sync cannot recover.
    const cid = try wo.post(io, proc_at.ref.cid, std.mem.asBytes(&val)[0 .. myc.ANY_PROG_BITS / 8]);
    var v = myc.AnyValue{ .ref = .{ .cid = cid }, ._type = proc_at };
    v._type.type2.data = flag;
    return v;
}

/// lambdaOutType is the resolved return AnyType of a lambda: the full return
/// type when it resolves, else the simpler expected type, else AnyValue.
pub fn lambdaOutType(io: std.Io, wo: stores.WO, ret_ty: ?myc.DynType, expected: ?myc.DynType) !myc.AnyType {
    if (ret_ty) |rt| return try anyTypeFor(io, wo, rt);
    if (expected) |et| return try anyTypeFor(io, wo, et);
    return try anyTypeFor(io, wo, .{ .any_value = .{} });
}

/// capType returns the declared type of a captured variable's Ctx slot: the
/// binding's statically-known mycelium type when tracked, else an AnyValue.
pub fn capType(io: std.Io, wo: stores.WO, cap: Capture) !myc.AnyType {
    const ty = cap.code.ty orelse return anyTypeFor(io, wo, .{ .any_value = .{} });
    return anyTypeFor(io, wo, ty);
}

/// typeFromAnyType recovers a mycelium dyn.Type from its posted descriptor.
/// The descriptor's composite product/sum field slices are read out of the
/// store and deep-copied into `alloc`, so the returned type outlives the
/// short-lived ManType used to decode it.
pub fn typeFromAnyType(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, at: myc.AnyType) !myc.DynType {
    var ht = try myc.ManagedType.init(io, alloc, ro, at);
    defer ht.deinit();
    return dupDynType(alloc, ht.x);
}

/// flatParamType builds a flat Product descriptor of a lambda's declared
/// parameter types, or null when any annotation is unresolvable. Call sites of
/// 3+ parameter procs cast their concat-built input into this shape so the
/// callee's FIELD parameter bindings (flat indices) resolve correctly.
pub fn flatParamType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, ab: *astx.Builder, macros: *const MacroIndex, tree: astx.Tree, params: []const [2]ast_mod.Node) ?myc.AnyType {
    _ = tree;
    if (params.len < 2) return null;
    const fields = alloc.allocWithOptions(myc.AnyType, params.len, std.mem.Alignment.@"1", null) catch return null;
    defer alloc.free(fields);
    for (params, 0..) |pair, k| {
        const ty = resolveAnnotation(alloc, io, wo, ro, file_scope, ast_index, ab, macros, pair[1]) catch return null;
        fields[k] = anyTypeFor(io, wo, ty) catch return null;
    }
    return structAnyType(alloc, io, wo, .product, fields) catch null;
}

/// fitsWidth reports whether value `v` can be represented at bit width `w`
/// without truncation.
pub fn fitsWidth(v: u64, w: u16) bool {
    if (w >= 64) return true;
    return v < (@as(u64, 1) << @intCast(w));
}

/// boundParam builds the scope Code for a lambda parameter bound to `node`:
/// when the parameter's type annotation declares a static type the binding
/// carries it, so later uses — a `#add` size check, container call syntax
/// `(xs i)`, or a Sum variant payload — can reason about it. `B<n>`
/// annotations carry a bit width; Array/List/Product/Sum/Distinct annotations
/// resolve to their container type; a Port annotation carries the Port type
/// so the token can be used as an Input/Output sum payload. Any other (or
/// unresolvable) annotation leaves the binding untyped.
pub fn boundParam(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, asts: *const AstIndex, ab: *astx.Builder, macros: *const MacroIndex, tree: astx.Tree, node: myc.Builder.Node, annot: ast_mod.Node) !Code {
    const bits = paramWidth(tree, annot);
    if (bits) |w| {
        return .{ .node = node, .bits = w, .ty = try bitWidthTy(io, wo, w) };
    }
    // Array/List/Product/Sum/Distinct annotations give the binding a
    // statically-known container type, enabling call-syntax access —
    // slot access for arrays/lists and field access for products, sums,
    // structs and tagged unions.
    // The resolved type closure outlives the binding; allocate from the
    // page allocator so per-test leak checking does not flag it.
    const ty = resolveAnnotation(alloc, io, wo, ro, file_scope, asts, ab, macros, annot) catch return .{ .node = node, .bits = null, .ty = null, .erased = true };
    return switch (ty) {
        // A Bit annotation carries the leaf Bit (its width is 1), so
        // `#check`, `#eq` and call sites can see the parameter's type.
        .bit, .array, .list, .product, .sum, .distinct, .tree => .{ .node = node, .bits = dynTypeBits(ty), .ty = ty },
        // Ports, Proc, Ref and Lazy have no static bit width, but the type is
        // known, so the binding checks against typed slots instead of being
        // rejected as untyped. A Proc binding in particular lets `#loop`/`#map`
        // take a runtime proc value whose descriptor is known at compile time.
        // AnyValue, AnyType and opaque are real types too: a captured or
        // passed variable of one of these types has a known (if erased)
        // layout, and `#unwrap T (#anyType T)` needs the AnyType binding.
        .port, .proc, .ref, .lazy, .any_value, .any_type, .any_lazy, .opaque_ => .{ .node = node, .bits = null, .ty = ty },
        else => .{ .node = node, .bits = null, .ty = null },
    };
}

/// dynTypeBits returns the statically-known bit width of a mycelium type:
/// 1 for Bit and n for Array[Bit, n]; every other type has a runtime size
/// and yields null.
pub fn dynTypeBits(ty: myc.DynType) ?u16 {
    return switch (ty) {
        .bit => 1,
        .array => |a| blk: {
            if (a.elem.type2.code != .BIT) break :blk null;
            break :blk @intCast(a.len);
        },
        else => null,
    };
}

/// dupDynType deep-copies a dynamic type into `alloc`, so a type loaded
/// from a ManType's arena (whose product/sum field slices live there)
/// outlives the loader.
pub fn dupDynType(alloc: std.mem.Allocator, ty: myc.DynType) !myc.DynType {
    return switch (ty) {
        .sum => |fs| .{ .sum = try dupAnyTypeSlice(alloc, fs) },
        .product => |fs| .{ .product = try dupAnyTypeSlice(alloc, fs) },
        else => ty,
    };
}

pub fn dupAnyTypeSlice(alloc: std.mem.Allocator, fs: []align(1) const myc.AnyType) ![]align(1) myc.AnyType {
    const out = try alloc.allocWithOptions(myc.AnyType, fs.len, std.mem.Alignment.@"1", null);
    @memcpy(out, fs);
    return out;
}

/// Const is one compile-time constant a body references: its raw value bytes
/// (owned by the page allocator) and its AnyType. The bytes are never freed —
/// the page allocator owns them for the life of the compiler process, matching
/// how the constants product was recorded before.
pub const Const = struct {
    bytes: []u8,
    ty: myc.AnyType,
};

/// Gen is the state used to lower a single lambda body into a program. It owns
/// the Builder and the constants the body references (Procs, string
/// literals, type descriptors), packed into the program's data product.
pub const Gen = struct {
    alloc: std.mem.Allocator,
    pb: *myc.Builder,
    /// ab is the compilation's unified AST builder: every Node is absolute in
    /// its tree. Macro expansion appends to it and can reallocate the node
    /// array, so a Tree view must be re-taken after any expansion.
    ab: *astx.Builder,
    values: *const ValueIndex,
    builtins: *const ValueIndex,
    /// file_scope holds the importing file's namespace: imported packages dump
    /// `{pkg}.{symbol}` entries here (see dumpPackage), so a lambda body may
    /// reference and call them without a local alias.
    file_scope: *const FileScope,
    /// macros resolves Symbols to compile-time macro definitions.
    macros: *const MacroIndex,
    /// zctx caches runtime-derived mycelium type descriptors, needed to
    /// compile a Lambda (a nested Proc) to a value.
    zctx: *zmyc.Ctx,
    /// asts resolves type-constructor symbols to their `def` ASTs, needed to
    /// resolve named type expressions (e.g. a def'd `CSpec`) in a type application.
    asts: *const AstIndex,
    /// ro reads type descriptors (posted to the store during compilation)
    /// when sizing cast exemplars.
    ro: stores.RO,
    /// analyzer is the compilation's shared program-analysis cache; every
    /// emitted program is validated through it, so an identical program (e.g.
    /// a shared import compiled more than once) is analyzed only once.
    analyzer: *myc.Analyzer,
    /// ret_ty is the lambda's resolved return type, used to normalize a
    /// recursion's result (live and dead arms) into the declared return shape
    /// by casting. null when the declared return type does not resolve.
    ret_ty: ?myc.DynType = null,
    /// input_flat is a flat Product descriptor of the lambda's declared
    /// parameter types. A recursion call site casts its concat-built input
    /// into this flat product so the callee's FIELD parameter bindings (which
    /// index the input flat) resolve correctly for 3+ parameters.
    input_flat: ?myc.AnyType = null,
    /// implicit_anyvalue allows the Unit/unconstrained-return convention: a
    /// lambda with no resolved return type (Unit) has an AnyValue output, and
    /// its body's concrete result is erased into it. An explicitly declared
    /// `AnyValue` return is strict: a concrete result must be wrapped with
    /// `#anyValue`.
    implicit_anyvalue: bool = false,
    /// erase_out erases the body's final result into an AnyValue cell, so the
    /// compiled Lazy's output is AnyValue regardless of the body's type. The
    /// body still compiles against its declared expected type.
    erase_out: bool = false,
    /// mvm evaluates compile-time macro expansions. It is borrowed from the
    /// caller (the Compiler's MVM, or the enclosing Gen for a nested
    /// program); null means function macros cannot be expanded here.
    mvm: ?MVM = null,
    /// consts holds the raw value bytes and types of the compile-time
    /// constants a body references (referenced Proc values, string literals,
    /// type descriptors). They are packed into the program's data product so a
    /// DATA node's `field` picks each one out. The list is growable: nothing
    /// downstream needs a fixed cap — the constants product is bounded only by
    /// the store's max blob size (stores.MAX_BLOB_SIZE) and the u32 field
    /// index that addConst emits per constant.
    consts: std.ArrayList(Const) = .empty,

    fn init(alloc: std.mem.Allocator, pb: *myc.Builder, ab: *astx.Builder, values: *const ValueIndex, builtins: *const ValueIndex, file_scope: *const FileScope, macros: *const MacroIndex, zctx: *zmyc.Ctx, asts: *const AstIndex, ro: stores.RO, analyzer: *myc.Analyzer) Gen {
        return .{ .alloc = alloc, .pb = pb, .ab = ab, .values = values, .builtins = builtins, .file_scope = file_scope, .macros = macros, .zctx = zctx, .asts = asts, .ro = ro, .analyzer = analyzer };
    }

    fn deinit(self: *Gen) void {
        for (self.consts.items) |c| self.alloc.free(c.bytes);
        self.consts.deinit(self.alloc);
    }

    /// refConst records a referenced value (e.g. a Proc) as a compile-time
    /// constant and returns a `field(DATA, i)` node evaluating to it. It shares
    /// the constants product with addConst, so a body may both reference
    /// values and build literals. The constant's bytes are the referenced
    /// value's own blob (typed by `v._type`), so a FIELD yields the inner
    /// value.
    fn refConst(self: *Gen, io: std.Io, v: myc.AnyValue) !myc.Builder.Node {
        var buf: [4096]u8 = undefined;
        const n = try self.ro.get(io, v.ref.cid, &buf);
        return self.addConst(buf[0..n], v._type);
    }

    /// addConst records a compile-time constant by its raw value bytes and
    /// its AnyType, returning a `field(DATA, i)` node evaluating to it, where
    /// DATA is the program's constants product. Each constant emits a fresh
    /// DATA opcode node rather than sharing one: bodies larger than 255 nodes
    /// would otherwise reference a shared DATA node from beyond the ISA's
    /// 8-bit relative operand range. The constant list is growable; the field
    /// index is a u32 (indexConst emits it as a size literal, or a concat
    /// chain of 4-bit literals), so any index fits.
    fn addConst(self: *Gen, bytes: []const u8, ty: myc.AnyType) !myc.Builder.Node {
        const owned = try self.alloc.alloc(u8, bytes.len);
        @memcpy(owned, bytes);
        const i = self.consts.items.len;
        try self.consts.append(self.alloc, .{ .bytes = owned, .ty = ty });
        const dn = try self.pb.data();
        return try self.pb.field(dn, try self.pb.indexConst(@intCast(i)));
    }

    /// imm emits a constant of `bits` bits holding `v` as a data-section
    /// constant: the value bytes are packed into the program's data product
    /// and the node is a field(DATA, i) read of it. The Bit element cell is
    /// recorded structurally rather than posted, so small values add no
    /// descriptors to the store. `bits` may be 0, yielding an empty (0-bit)
    /// Array used as a Ctx placeholder.
    fn imm(self: *Gen, io: std.Io, wo: stores.WO, bits: u32, v: u64) !myc.Builder.Node {
        if (bits > 64) return error.InvalidImmediate;
        const at = try anyTypeFor(io, wo, try bitWidthTy(io, wo, bits));
        var buf: [8]u8 = undefined;
        @memset(&buf, 0);
        // Copy `bits` low bits of `v`, little-endian.
        for (0..bits) |k| {
            const b: u64 = (v >> @intCast(k)) & 1;
            buf[k / 8] |= @as(u8, @intCast(b)) << @intCast(k % 8);
        }
        return self.addConst(buf[0 .. (bits + 7) / 8], at);
    }
    /// typeNode builds a node whose value is a types.zig descriptor for the
    /// resolved type `at` (its static type is the descriptor kind, e.g.
    /// `.type2 = Type2.Array`). It is the type operand for CAST, PROC, and
    /// UNWRAP. Encoding the type as a descriptor value
    /// keeps the program data free of target-typed values: descriptors carry
    /// only AnyType/Type2 bits, never a `Ref[Run]` or other value that cannot
    /// be synced.
    fn typeNode(self: *Gen, io: std.Io, wo: stores.WO, at: myc.AnyType) !myc.Builder.Node {
        const dt = try self.loadDynType(io, wo, at);
        const desc = try self.descriptorFor(io, wo, dt);
        defer self.alloc.free(desc.bytes);
        return self.addConst(desc.bytes, desc.ty);
    }

    /// listLenNode evaluates to the B32 length of the List `list` (whose
    /// static type must be `list_ty.list`): it casts the list to its
    /// canonical cell Product[Ref[Run[T]], B32] and reads the length field.
    fn listLenNode(self: *Gen, io: std.Io, wo: stores.WO, list: myc.Builder.Node, list_ty: myc.DynType) !myc.Builder.Node {
        const cell_ty = try canonicalListDynType(self.alloc, io, wo, list_ty.list.elem);
        const exemplar = try self.typeNode(io, wo, try anyTypeFor(io, wo, cell_ty));
        const cell = try self.pb.cast(exemplar, list);
        return self.pb.field(cell, try self.pb.indexConst(1));
    }

    pub const Descriptor = struct { bytes: []u8, ty: myc.AnyType };

    /// descriptorFor encodes a resolved type as a types.zig descriptor value
    /// (the bytes) plus the descriptor's own AnyType.
    fn descriptorFor(self: *Gen, io: std.Io, wo: stores.WO, dt: myc.DynType) !Descriptor {
        return descriptorForType(self.alloc, io, wo, dt);
    }

    /// finalData builds the program's data value: the product of any recorded
    /// constants, else the empty product.
    fn finalData(self: *Gen, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO) !myc.AnyValue {
        if (self.consts.items.len > 0) return try self.buildConstProduct(io, wo);
        const P = myc.Product(&.{});
        return zmyc.makeAnyValueCtx(zctx, P, io, P{ .data = .{} });
    }

    /// buildConstProduct packs the recorded constants (value bytes and types)
    /// into a single Product data value and returns it.
    fn buildConstProduct(self: *Gen, io: std.Io, wo: stores.WO) !myc.AnyValue {
        const n = self.consts.items.len;
        const tys = try self.alloc.allocWithOptions(myc.AnyType, n, std.mem.Alignment.@"1", null);
        defer self.alloc.free(tys);
        for (0..n) |i| tys[i] = self.consts.items[i].ty;
        const prod_type = try structAnyType(self.alloc, io, wo, .product, tys);

        // Constant fields are bit-packed into the data product, matching the
        // VM's bit-sliced FIELD reads (opField/sliceBits slice a Product at
        // bit offsets). Byte-aligned constants coincide with bit-packing; a
        // non-byte-aligned constant (a narrow 4-bit or single-bit value) does
        // not, so pack by bit size.
        const sizes = try self.alloc.alloc(myc.Size, n);
        defer self.alloc.free(sizes);
        var total_bits: myc.Size = 0;
        for (0..n) |i| {
            var ht = try myc.ManagedType.init(io, self.alloc, self.ro, self.consts.items[i].ty);
            defer ht.deinit();
            sizes[i] = try ht.x.sizeOf(io, self.alloc, self.ro);
            total_bits += sizes[i];
        }
        const value = try self.alloc.alloc(u8, (total_bits + 7) / 8);
        defer self.alloc.free(value);
        @memset(value, 0);
        var bit_off: myc.Size = 0;
        for (0..n) |i| {
            writeBitsConcat(value, bit_off, sizes[i], self.consts.items[i].bytes);
            bit_off += sizes[i];
        }
        // The DATA product is keyed by its own type descriptor (values.storeKey)
        // when its constants carry refs, else 0 — matching the erased-cell
        // sync's salt derivation for the value's type.
        var dht = try myc.ManagedType.init(io, self.alloc, self.ro, prod_type);
        defer dht.deinit();
        const dsk: stores.CID = if (try dht.x.containsRefs(io, self.alloc, self.ro)) prod_type.ref.cid else 0;
        const cid = try wo.post(io, dsk, value);
        return .{ .ref = .{ .cid = cid }, ._type = prod_type };
    }

    /// loadDynType loads a type descriptor's dynamic structure from the
    /// store, copying slice-backed variants (product/sum field lists) into
    /// the compile allocator so the result outlives the loader's arena.
    pub fn loadDynType(self: *Gen, io: std.Io, wo: stores.WO, at: myc.AnyType) !myc.DynType {
        return self.loadDynTypeCtx(io, wo, at, null);
    }

    pub fn loadDynTypeCtx(self: *Gen, io: std.Io, wo: stores.WO, at: myc.AnyType, binder: ?myc.AnyType) !myc.DynType {
        _ = try wo.post(io, 0, &.{}); // Bit's empty descriptor blob
        var ht = myc.ManagedType.initCtx(io, self.alloc, self.ro, at, binder) catch return error.CannotInfer;
        defer ht.deinit();
        // The loaded structure outlives the loader's arena; allocate from
        // the page allocator so per-test leak checking does not flag it.
        return try dupDynType(self.alloc, ht.x);
    }

    /// atSize computes the packed bit width of a type descriptor, recursively
    /// resolving nested product/sum/list/ref/port cases. It handles arbitrary
    /// runtime-sized types (String, Port, nested Products, Struct/TaggedUnion
    /// Distincts), so a Sum or TaggedUnion case whose payload is an FS or a
    /// Port can be laid out when constructing the value.
    pub fn atSize(self: *Gen, io: std.Io, at: myc.AnyType) !myc.Size {
        var ht = try myc.ManagedType.init(io, self.alloc, self.ro, at);
        defer ht.deinit();
        return try ht.x.sizeOf(io, self.alloc, self.ro);
    }

    /// buildListValue assembles a mycelium List from concatenated element
    /// bits: post the bits as one blob (a Ref to the packed element array),
    /// then cast a {ref, len} List value naming that blob.
    pub fn buildListValue(self: *Gen, io: std.Io, wo: stores.WO, bits: myc.Builder.Node, len: usize, elem_at: myc.AnyType) anyerror!myc.Builder.Node {
        // An empty list is a compile-time constant over a genuinely empty data
        // blob: the POST of a zero-width immediate writes a byte-rounded
        // register, and LIST_CONCAT joins cells' blobs whole, so a padded empty
        // seed would leak a zero byte into every concatenation.
        if (len == 0) {
            const et = try self.loadDynType(io, wo, elem_at);
            const refs = et.containsRefs(io, self.alloc, self.ro) catch false;
            const sk: stores.CID = if (refs)
                (try anyTypeFor(io, wo, .{ .run = .{ .elem = elem_at } })).ref.cid
            else
                0;
            const data_cid = try wo.post(io, sk, &.{});
            const lv = myc.List(myc.Opaque){ .ref = .{ .cid = data_cid }, .len = 0 };
            const list_ty: myc.DynType = .{ .list = .{ .elem = elem_at } };
            const list_at = try anyTypeFor(io, wo, list_ty);
            return self.addConst(std.mem.asBytes(&lv), list_at);
        }
        // Re-type the packed element bits as their Array[elem, len] shape
        // before POST_RUN: the blob's salt derives from the element's Run type
        // (values.storeKey), independent of len, so every list of this element
        // type shares one storeKey.
        const arr_at = try anyTypeFor(io, wo, .{ .array = .{ .elem = elem_at, .len = @intCast(len) } });
        const arr_exemplar = try self.typeNode(io, wo, arr_at);
        const arr_node = try self.pb.cast(arr_exemplar, bits);
        const ref = try self.pb.postRun(arr_node);
        const len_node = try self.imm(io, wo, 32, @intCast(len));
        const run_at = try anyTypeFor(io, wo, .{ .run = .{ .elem = elem_at } });
        const ref_unit = try wrapCellAsUnit(io, wo, self, ref, .{ .ref = .{ .elem = run_at } });
        const len_unit = try wrapCellAsUnit(io, wo, self, len_node, try bitWidthTy(io, wo, 32));
        const list_bits = try self.pb.concat(ref_unit, len_unit);
        const list_ty: myc.DynType = .{ .list = .{ .elem = elem_at } };
        const list_at = try anyTypeFor(io, wo, list_ty);
        const exemplar = try self.typeNode(io, wo, list_at);
        return self.pb.cast(exemplar, list_bits);
    }
};

/// writeBitsConcat copies `count` bits from the little-endian `src` into
/// `out` at bit offset `bit_off`, matching the VM's Product bit layout.
pub fn writeBitsConcat(out: []u8, bit_off: myc.Size, count: myc.Size, src: []const u8) void {
    for (0..count) |k| {
        const d = bit_off + k;
        const mask: u8 = @as(u8, 1) << @intCast(d % 8);
        out[d / 8] &= ~mask;
        if ((src[k / 8] >> @intCast(k % 8)) & 1 == 1) {
            out[d / 8] |= mask;
        }
    }
}

/// compileBinding compiles one Body assignment statement. The label's kind
/// selects the behavior: `_` compiles the value for its effects and binds
/// nothing; a plain symbol binds a checked local (it must be read later); a
/// `.sym` label binds the local `sym` — a body's exports are also local
/// names, exempt from the usage check — and any other qualified label is
/// rejected: only the export namespace is writable. `exp` is the expected
/// type the value is compiled against (a struct/union field's declared type
/// in those bodies; null elsewhere).
///
/// A discarded (`_`) value returns its Code instead of dropping it: the
/// value is unread, so the caller must sequence it into the program's result
/// (see sequenceStatements) or the VM would drop its effects — a `#check` or
/// a call that faults — as dead code. Every other label returns null.
fn compileBinding(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, bind: ast_mod.Bind, exp: ?myc.DynType) anyerror!?Code {
    switch (classifyLabel(gen.ab.tree(), bind.label)) {
        .discard => return try compileAST(io, wo, gen, scope, diags, bind.value, null),
        .qualifier_error => return error.ExportQualifier,
        .local => {
            const res = try compileAST(io, wo, gen, scope, diags, bind.value, exp);
            const tree = gen.ab.tree();
            const sp = tree.diagBindSpan(bind.label, bind.value);
            try scope.put(tree.labelName(bind.label), res, true, sp[0], sp[1]);
            return null;
        },
        .@"export" => {
            // A `.sym` export binds the local `sym` (checked=false: exports
            // do not need to be used). Exports of `_` are meaningless.
            const nm = gen.ab.tree().labelName(bind.label);
            if (std.mem.eql(u8, nm, "_")) return error.ExportQualifier;
            const res = try compileAST(io, wo, gen, scope, diags, bind.value, exp);
            const tree = gen.ab.tree();
            const sp = tree.diagBindSpan(bind.label, bind.value);
            try scope.put(nm, res, false, sp[0], sp[1]);
            return null;
        },
    }
}

/// reportUnusedLocals appends an UnusedLocal diagnostic for every local
/// variable bound in `scope` that was never read. Temporary allocations use
/// `alloc` and are freed before returning.
fn reportUnusedLocals(scope: *const Scope, diags: *Diagnostics, alloc: std.mem.Allocator) !void {
    const unused = try scope.reportUnused(alloc);
    defer alloc.free(unused);
    for (unused) |u| {
        const msg = try std.fmt.allocPrint(alloc, "local variable '{s}' is never used", .{u.name});
        defer alloc.free(msg);
        try diags.append(msg, u.beg, u.end);
    }
}
/// AnalysisStore adapts the compiler's read store and write store into the
/// single stores.RW myc.analyze/check want: descriptors are read from `ro`
/// (which sees everything posted to `wo`, since the compiler's input and
/// output share a store) and new descriptors are posted to `wo`.
const AnalysisStore = struct {
    ro: stores.RO,
    wo: stores.WO,

    fn rw(self: *AnalysisStore) stores.RW {
        return .{ .ptr = self, .getFn = get, .postFn = post, .hashFn = hash, .existsFn = exists };
    }
    fn get(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        const self: *AnalysisStore = @ptrCast(@alignCast(ptr));
        return self.ro.get(io, cid, buf);
    }
    fn post(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const []const u8) anyerror!stores.CID {
        const self: *AnalysisStore = @ptrCast(@alignCast(ptr));
        return self.wo.postv(io, key, data);
    }
    fn hash(salt: stores.CID, data: []const u8) stores.CID {
        return stores.hash(salt, data);
    }
    fn exists(ptr: *anyopaque, io: std.Io, cids: []const stores.CID, dst: *stores.BitSet) anyerror!void {
        const self: *AnalysisStore = @ptrCast(@alignCast(ptr));
        for (cids, 0..) |cid, i| {
            const one = [_]stores.CID{cid};
            dst.setValue(i, try self.ro.existsAll(io, &one));
        }
    }
};

/// emitBodyProgram compiles a Body into a flushed, validated AnyProg. The
/// body's last single expression is the program's result and is checked
/// against `expected`; every other statement (assignments and earlier single
/// expressions) is a statement with no expected type. A failed statement is
/// recorded in `diags` and skipped so later statements still compile. After
/// the statements compile, every local variable that was never read is
/// diagnosed. The program's constants product is built after the body
/// compiles, then the program is validated by mycelium's checker against
/// `ctx`. `diag_beg`/`diag_end` locate an internal-checker diagnostic.
pub fn emitBodyProgram(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, body: ast_mod.Node, expected: ?myc.DynType, ctx: myc.ProgCtx, diag_beg: u32, diag_end: u32, top: bool) anyerror!myc.AnyProg {
    // A bare body is a single expression: it is the program's result, checked
    // against `expected`, with no statements or locals to decode.
    if (body.tag != .Spore) {
        var body_scope = Scope.init(gen.alloc, scope);
        defer body_scope.deinit();
        const code = compileAST(io, wo, gen, &body_scope, diags, body, expected) catch |e| {
            try recordNodeErr(diags, gen, e, body);
            return error.CompileFailed;
        };
        return finishBodyProgram(io, wo, gen, diags, &.{}, code, false, ctx, diag_beg, diag_end);
    }

    // The body's elements are decoded to Node values up front: compiling a
    // statement can expand a macro and reallocate the Builder's node array.
    var elems = try decodeBody(gen, body);
    defer elems.deinit(gen.alloc);

    // A body that holds only assignments can still be a value: a Struct or
    // TaggedUnion value body typed by the expected Distinct (its exports
    // name the fields).
    const result_idx = lastLooseIndex(elems.items) orelse {
        if (expected) |exp| {
            if (exp == .distinct) {
                const base = gen.loadDynType(io, wo, exp.distinct.base) catch null;
                if (base) |b| {
                    switch (b) {
                        .product => |fs| {
                            if (try structLayoutFromMark(io, wo, gen, exp.distinct, fs, StructLayout)) |layout| {
                                defer gen.alloc.free(layout.fields);
                                return finishBodyProgram(io, wo, gen, diags, &.{}, try compileStructLiteral(io, wo, gen, scope, diags, body, layout, null, top), false, ctx, diag_beg, diag_end);
                            }
                        },
                        .sum => |cases| {
                            if (try structLayoutFromMark(io, wo, gen, exp.distinct, cases, UnionLayout)) |layout| {
                                defer gen.alloc.free(layout.fields);
                                return finishBodyProgram(io, wo, gen, diags, &.{}, try compileUnionLiteral(io, wo, gen, scope, diags, body, layout, null, top), false, ctx, diag_beg, diag_end);
                            }
                        },
                        else => {},
                    }
                }
            }
        }
        return error.EmptyBody;
    };

    var body_scope = Scope.init(gen.alloc, scope);
    defer body_scope.deinit();

    var last: ?Code = null;
    // The body's non-final loose expressions, in source order: sequencing
    // them with the result keeps their effects (a mid-body `#check`, for
    // example) from being dropped as dead code.
    var stmts: std.ArrayList(Code) = .empty;
    defer stmts.deinit(gen.alloc);
    var had_error = false;
    for (elems.items, 0..) |elem, i| {
        switch (elem) {
            .bind => |b| {
                // A binding value sees the bindings earlier in the body, so
                // it compiles against the body scope and only then binds. A
                // discarded (`_`) value is unread by construction: keep its
                // Code in `stmts` so sequencing preserves its effects.
                if (compileBinding(io, wo, gen, &body_scope, diags, b, null)) |maybe| {
                    if (maybe) |code| try stmts.append(gen.alloc, code);
                } else |e| {
                    had_error = true;
                    try recordBindErr(diags, gen, e, b);
                }
            },
            .loose => |node| {
                if (ast_mod.isLayout(node)) continue;
                // The result expression is checked against the declared return
                // type; every other expression is a statement with no expected
                // type.
                const expr_expected: ?myc.DynType = if (i == result_idx) expected else null;
                const res = compileAST(io, wo, gen, &body_scope, diags, node, expr_expected);
                if (res) |code| {
                    if (i == result_idx) {
                        last = code;
                    } else {
                        try stmts.append(gen.alloc, code);
                    }
                } else |e| {
                    had_error = true;
                    try recordNodeErr(diags, gen, e, node);
                }
            },
        }
    }
    // A body's locals must each be read at least once.
    try reportUnusedLocals(&body_scope, diags, gen.alloc);
    return finishBodyProgram(io, wo, gen, diags, stmts.items, last, had_error, ctx, diag_beg, diag_end);
}

/// finishBodyProgram re-emits `last` as the program's final node when
/// needed, builds the constants product, walks the program through mvm's
/// static analyzer, and flushes the program.
fn finishBodyProgram(io: std.Io, wo: stores.WO, gen: *Gen, diags: *Diagnostics, stmts: []const Code, last: ?Code, had_error: bool, ctx: myc.ProgCtx, diag_beg: u32, diag_end: u32) anyerror!myc.AnyProg {
    var out = last;
    // A statement that nothing reads would be dead code (the VM lowers only
    // the program's last node), so sequence the body's non-final statements
    // before the result; see sequenceStatements.
    if (out) |code| {
        if (stmts.len > 0 and code.ty != null) out = try sequenceStatements(io, wo, gen, stmts, code);
    }
    // A body compiled with erase_out returns an AnyValue: box its concrete
    // result before it becomes the program's final node.
    if (gen.erase_out) {
        if (out) |code| {
            const ty = code.ty orelse return error.CannotInfer;
            if (std.meta.activeTag(ty) != .any_value) {
                const cell = try anyValueCell(io, wo, gen, code);
                out = .{ .node = cell, .ty = .{ .any_value = .{} } };
            }
        }
    }

    // The program's result is its final node. When the body's result is a
    // node emitted before the last one (e.g. a body that is just a captured
    // variable or a value bound after the result), re-emit it so it is the
    // final node.
    if (out) |code| {
        if (code.node != gen.pb.len() - 1) {
            _ = try gen.pb.identity(code.node);
        }
    }

    const data = try gen.finalData(gen.zctx, io, wo);

    // Flush the program so it exists in the store under its content address;
    // the analyzer loads and caches it by that address, then validates it.
    gen.pb.setData(data);
    const anyprog = try gen.pb.flush(io, wo);

    // Static analysis: every compiled program is validated by mycelium's
    // checker through the compilation-wide analyzer cache (analyze + check +
    // the Opaque rejection). A rejection means the codegen produced a program
    // the checker cannot walk — an internal compiler error — so it is
    // diagnosed and this def's compile fails. A body whose expressions failed
    // to compile produces a partial program; the per-expression diagnostics
    // already explain it, so there is nothing meaningful to validate.
    if (anyprog.len > 0 and !had_error) {
        var analysis_store = AnalysisStore{ .ro = gen.ro, .wo = gen.zctx.wo };
        const rw = analysis_store.rw();
        var fail: myc.CheckFail = undefined;
        _ = gen.analyzer.checkReport(io, rw, ctx, anyprog, &fail) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            // The shared analyzer must key an analysis by every context it
            // depends on. If a key is incomplete, valid code can be rejected
            // against a stale entry. Re-analyze with a private analyzer before
            // treating the rejection as an internal error, so a cache miss
            // cannot stop correct code from compiling.
            var fresh = myc.Analyzer.init(gen.alloc);
            defer fresh.deinit();
            _ = fresh.checkReport(io, rw, ctx, anyprog, &fail) catch |e2| {
                if (e2 == error.OutOfMemory) return error.OutOfMemory;
                const msg = try std.fmt.allocPrint(gen.alloc, "internal compiler error: node {d} ({s}): {s}", .{ fail.node, fail.op, @errorName(fail.err) });
                defer gen.alloc.free(msg);
                try diags.append(msg, diag_beg, diag_end);
                return e2;
            };
        };
    }

    return anyprog;
}

/// compileScriptProgram lowers a script's Body to a Lazy value: the body
/// compiles into a zero-input program (no parameters, no captures), which is
/// validated and then wrapped as `myc.Lazy(MT)`, where `MT = typeOfMarshal(T)`
/// is the mycelium type of the script's result. The expected type for the
/// body is derived from `MT`, so the Lazy's output descriptor is exactly `MT`
/// (matching `unwrapAnyValue(myc.Lazy(MT))`), letting the compiler infer
/// literals whose type is only known from context.
///
/// The body is the script's whole Body (its statements in source order). A
/// body whose last statement is a single expression evaluates to it, as
/// before; a body of assignments only is a value when the expected type is a
/// Distinct Struct or TaggedUnion — its exports name the fields/cases (a
/// `.want` file's `.input`/`.do`). `diag_beg`/`diag_end` locate
/// internal-checker diagnostics.
/// compileScriptProgramAt is compileScriptProgram with the expected result
/// type given as an already-posted `myc.AnyType` descriptor instead of a
/// comptime Zig type. This is the type-erased entry point a Compilation
/// service uses (the caller knows `T` and derives `expected_at` from it, but
/// the service signature cannot name `T`). The returned Lazy's output
/// descriptor is exactly `expected_at` (or AnyValue when `erase` is set or no
/// expected type is given), so it matches `unwrapAnyValue(myc.Lazy(MT))` for
/// the caller's `MT`.
pub fn compileScriptProgramAt(ro: stores.RO, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, diags: *Diagnostics, ab: *astx.Builder, body: ast_mod.Node, diag_beg: u32, diag_end: u32, values: *const ValueIndex, builtins: *const ValueIndex, file_scope: *const FileScope, macros: *const MacroIndex, asts: *const AstIndex, expected_at: ?myc.AnyType, analyzer: *myc.Analyzer, erase: bool, mvm: ?MVM) anyerror!myc.AnyValue {
    const pb = try alloc.create(myc.Builder);
    defer alloc.destroy(pb);
    pb.* = myc.Builder.init(alloc);
    defer pb.deinit();
    var gen = Gen.init(alloc, pb, ab, values, builtins, file_scope, macros, zctx, asts, ro, analyzer);
    defer gen.deinit();
    gen.erase_out = erase;
    gen.mvm = mvm;

    var scope = Scope.init(alloc, null);
    defer scope.deinit();

    // The expected dyn.Type may own duplicated slice-backed fields; a
    // dedicated arena holds it for the duration of the expression's compile.
    var expected_arena = std.heap.ArenaAllocator.init(alloc);
    defer expected_arena.deinit();
    const expected: ?myc.DynType = if (expected_at) |at|
        try typeFromAnyType(expected_arena.allocator(), io, ro, at)
    else
        null;
    // The script is a Lazy whose output is `expected_at`, or AnyValue when
    // the body's result is erased (or compiled by inference with no expected
    // type).
    const out_at: myc.AnyType = if (erase or expected_at == null)
        try (myc.DynType{ .any_value = .{} }).toAnyType(io, wo)
    else
        expected_at.?;
    const ctx: myc.ProgCtx = .{ .lazy = .{ .out = out_at } };

    const anyprog = try emitBodyProgram(io, wo, &gen, &scope, diags, body, expected, ctx, diag_beg, diag_end, true);

    // Wrap the AnyProg as a Lazy at runtime, exactly as makeLazyValue(T, ...)
    // would for the T whose marshaled descriptor is `expected_at`: derive the
    // Lazy descriptor, then post the program blob keyed by that descriptor's
    // cid (storeKey of a Lazy value), which is the key AnyValue.sync uses.
    const at = try (myc.DynType{ .lazy = .{ .out = out_at } }).toAnyType(io, wo);
    var prog = anyprog;
    const cid = try wo.post(io, at.ref.cid, myc.asBytes(myc.AnyProg, &prog));
    return .{ .ref = .{ .cid = cid }, ._type = at };
}

/// compileScriptProgram is compileScriptProgramAt with the expected result
/// type named as a comptime Zig type `T`: its marshaled descriptor is derived
/// and used as the expected output.
pub fn compileScriptProgram(comptime T: type, ro: stores.RO, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, diags: *Diagnostics, ab: *astx.Builder, body: ast_mod.Node, diag_beg: u32, diag_end: u32, values: *const ValueIndex, builtins: *const ValueIndex, file_scope: *const FileScope, macros: *const MacroIndex, asts: *const AstIndex, analyzer: *myc.Analyzer, mvm: ?MVM) anyerror!myc.AnyValue {
    const expected_at = try zmyc.deriveAnyType(scriptMarshaledType(T), io, wo);
    return compileScriptProgramAt(ro, zctx, io, wo, alloc, diags, ab, body, diag_beg, diag_end, values, builtins, file_scope, macros, asts, expected_at, analyzer, false, mvm);
}

/// scriptMarshaledType is the mycelium (marshaled) type a script result of Zig
/// type `T` is compiled as. It is the type information the compiler infers
/// against and the type a resulting Lazy carries as its output. `T` opts into
/// annotated (Distinct) marshaling via a `pub const marshaller` declaration;
/// without one the plain (default) Marshaller applies.
pub fn scriptMarshaledType(comptime T: type) type {
    return zmyc.marshallerOf(T).typeOfMarshal(T);
}

/// scriptExpectedType derives the `myc.DynType` a script's final expression is
/// compiled against, from the script's result type `T`.
pub fn scriptExpectedType(comptime T: type, io: std.Io, wo: stores.WO, ro: stores.RO, alloc: std.mem.Allocator) !?myc.DynType {
    const at = try zmyc.deriveAnyType(scriptMarshaledType(T), io, wo);
    return try typeFromAnyType(alloc, io, ro, at);
}

/// makeLazyValue wraps a compiled AnyProg as a `myc.Lazy(MT)` mycelium value,
/// where `MT` is the marshaled type of `T`. The descriptor and value are posted
/// through `zctx`'s store.
pub fn makeLazyValue(comptime T: type, zctx: *zmyc.Ctx, io: std.Io, anyprog: myc.AnyProg) !myc.AnyValue {
    const MT = scriptMarshaledType(T);
    return zmyc.makeAnyValueCtx(zctx, myc.Lazy(MT), io, myc.Lazy(MT){ .prog = anyprog });
}

/// compileLambda compiles a Lambda node to a Proc value, dispatching on
/// its runtime parameter count (the size of its arguments table). `kind`
/// selects the closure/proc shape (see LambdaKind); `parent` is the scope
/// at the lambda's position, used to determine which enclosing-scope
/// variables the lambda closes over.
pub fn compileLambda(ro: stores.RO, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, diags: *Diagnostics, ab: *astx.Builder, lambda_node: ast_mod.Node, values: *const ValueIndex, builtins: *const ValueIndex, file_scope: *const FileScope, macros: *const MacroIndex, asts: *const AstIndex, kind: LambdaKind, parent: ?*Scope, analyzer: *myc.Analyzer, mvm: ?MVM) anyerror!myc.AnyValue {
    const lam = ab.tree().lambda(lambda_node);
    const params = ab.tree().inputs(lam.input);
    const n = params.len;
    if (n > MaxParams) return error.TooManyParameters;
    // A lambda whose body is a lookup table is a table-defined proc: the
    // declared parameter list is its input, the declared return type is its
    // output, and the table's keys are matched against that input. The
    // parameters name the input fields but are not otherwise referenced.
    if (lam.body.tag == .LUT) {
        const in_at = try declaredInputAt(alloc, io, wo, ro, file_scope, asts, ab, macros, ab.tree(), params, false, &.{});
        // The return annotation is mandatory. `resolveRetType` handles named
        // types, B<n>, and macros; the fallback resolves a bare type Prim
        // (`#Bit`) and the AnyValue/Unit special symbols.
        const out_ty = (try resolveRetType(alloc, io, wo, ro, file_scope, asts, ab, macros, lam.out_type)) orelse
            (resolveType(alloc, io, wo, ro, file_scope, asts, ab.tree(), lam.out_type) catch null) orelse
            return error.CannotInfer;
        const out_at = try anyTypeFor(io, wo, out_ty);
        return compileLut(ro, zctx, io, wo, alloc, diags, ab, lam.body, values, builtins, file_scope, macros, asts, analyzer, in_at, out_at, mvm);
    }
    // Copy the parameter pairs: resolveRetType below can expand a macro and
    // reallocate the Builder's node array, invalidating the slice.
    var param_buf: [MaxParams][2]ast_mod.Node = undefined;
    for (params, 0..) |pair, i| param_buf[i] = pair;
    // The body's expected type: the simple expected type (bit widths,
    // AnyValue, Port) when the return type constrains one, else the fully
    // resolved return type (named products, sums, structs, unions, ...), so
    // a def body's tail literal is typed by its declared return type.
    const expected = try retExpected(alloc, io, wo, ro, file_scope, asts, ab.tree(), lam.out_type);
    const ret_ty = try resolveRetType(alloc, io, wo, ro, file_scope, asts, ab, macros, lam.out_type);
    const captures = try collectCaptures(alloc, ab.tree(), lambda_node, parent);
    defer alloc.free(captures);
    if (captures.len > MaxParams) return error.TooManyParameters;
    const closure = switch (kind) {
        .closure => true,
        .proc => if (captures.len > 0) return error.CannotCloseOver else false,
        .auto => captures.len > 0,
    };
    inline for (0..MaxParams + 1) |k| {
        if (n == k) return try compileLambdaN(ro, zctx, io, wo, alloc, diags, ab, k, param_buf[0..n], expected orelse ret_ty, ret_ty, lam.body, values, builtins, file_scope, macros, asts, closure, captures, analyzer, mvm);
    }
    return error.TooManyParameters;
}

/// compileLambdaN lowers a Lambda's arguments table and body Body to a
/// runnable Proc. `closure` selects the input shape: a closure's input is
/// Product[Ctx, In] — the closure context (the captured enclosing-scope
/// variables, Unit when there are none) as the first parameter — while a
/// proc's input is In itself. The return type expression is used to derive
/// an expected mycelium type for the body's last expression; it is passed
/// to compileAST so the body can be type-checked against it. The body's
/// expressions are compiled in order; the last one emitted is the
/// program's result. Each top-level body expression is compiled
/// independently: a failed one is recorded in `diags` and skipped so
/// later expressions still compile.
pub fn compileLambdaN(ro: stores.RO, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, diags: *Diagnostics, ab: *astx.Builder, comptime n: usize, params: []const [2]ast_mod.Node, expected: ?myc.DynType, ret_ty: ?myc.DynType, body: ast_mod.Node, values: *const ValueIndex, builtins: *const ValueIndex, file_scope: *const FileScope, macros: *const MacroIndex, asts: *const AstIndex, closure: bool, captures: []const Capture, analyzer: *myc.Analyzer, mvm: ?MVM) anyerror!myc.AnyValue {
    const pb = try alloc.create(myc.Builder);
    defer alloc.destroy(pb);
    pb.* = myc.Builder.init(alloc);
    defer pb.deinit();
    var gen = Gen.init(alloc, pb, ab, values, builtins, file_scope, macros, zctx, asts, ro, analyzer);
    gen.mvm = mvm;
    gen.ret_ty = ret_ty;
    if (!closure and n >= 2) {
        gen.input_flat = flatParamType(gen.alloc, io, wo, gen.ro, gen.file_scope, asts, ab, macros, ab.tree(), params);
    }
    defer gen.deinit();

    var scope = Scope.init(alloc, null);
    defer scope.deinit();

    if (n > 0 or captures.len > 0) {
        const tree = ab.tree();
        const input_node = try pb.input();
        if (closure) {
            // A closure's input is Product[Ctx, In]: the captured
            // variables are fields of Ctx (field 0), the parameters are
            // fields of In (field 1).
            if (captures.len > 0) {
                const ctx_node = try pb.field(input_node, try pb.indexConst(0));
                for (captures, 0..) |cap, i| {
                    // A one-capture context is the capture cell itself; a
                    // multi-capture context is the product of the capture
                    // cells, so each capture is one of its fields.
                    const nd = if (captures.len == 1)
                        ctx_node
                    else
                        try pb.field(ctx_node, try pb.indexConst(@intCast(i)));
                    // Captures are compiler-introduced: exempt from the
                    // usage check (the enclosing binding carries it).
                    try scope.put(cap.name, .{ .node = nd, .bits = cap.code.bits, .ty = cap.code.ty }, false, 0, 0);
                }
            }
            if (n > 0) {
                const in_prod = try pb.field(input_node, try pb.indexConst(1));
                for (params, 0..) |pair, k| {
                    const nm = tree.symbolText(pair[0]) orelse return error.ExpectedSymbol;
                    const nd = if (n == 1)
                        in_prod
                    else
                        try pb.field(in_prod, try pb.indexConst(@intCast(k)));
                    // Parameters are exempt from the usage check.
                    try scope.put(nm, try boundParam(gen.alloc, io, wo, gen.ro, gen.file_scope, asts, ab, macros, tree, nd, pair[1]), false, 0, 0);
                }
            }
        } else {
            // A proc's input is In itself: the parameters are its fields.
            for (params, 0..) |pair, k| {
                const nm = tree.symbolText(pair[0]) orelse return error.ExpectedSymbol;
                const nd = if (n == 1)
                    input_node
                else
                    try pb.field(input_node, try pb.indexConst(@intCast(k)));
                try scope.put(nm, try boundParam(gen.alloc, io, wo, gen.ro, gen.file_scope, asts, ab, macros, tree, nd, pair[1]), false, 0, 0);
            }
        }
    }

    // The declared input/output descriptors. Callers cast their inputs
    // against `in_at`, and `ctx` types the program's SELF and recursion.
    const in_at = try declaredInputAt(gen.alloc, io, wo, gen.ro, gen.file_scope, asts, ab, macros, ab.tree(), params, closure, captures);
    const out_at = try lambdaOutType(io, wo, ret_ty, expected);
    const ctx: myc.ProgCtx = .{ .proc = .{ .in = in_at, .out = out_at } };
    // When neither the simple expected type nor the resolved return type
    // constrains the body (Unit, unknown), the declared out falls back to
    // AnyValue and the body's concrete result is erased (the Unit convention).
    // An explicitly declared `AnyValue` passes a non-null `expected`, so its
    // body is strict and requires `#anyValue` for concrete results.
    gen.implicit_anyvalue = (expected == null and ret_ty == null);
    const body_expected: ?myc.DynType = expected orelse ret_ty orelse .{ .any_value = .{} };
    const body_spans = ab.tree().diagSpan(body);
    const anyprog = try emitBodyProgram(io, wo, &gen, &scope, diags, body, body_expected, ctx, body_spans[0], body_spans[1], false);

    return makeProcValue(io, wo, in_at, out_at, anyprog, if (closure) 0 else proc_input_flag);
}

/// compileAST lowers an expression AST to a program node. `expected` is an
/// optional mycelium type directing the compilation:
///
///   * `null` — the normal translation rules apply; the expression is
///     lowered to its natural type, or an error (e.g. Ambiguous) is
///     raised if it cannot be determined.
///   * set — the expression is compiled into that expected type, or a
///     CannotInfer error is raised if the compiler cannot figure out how
///     to compile the node into the desired type.
///
/// Errors are recorded into `diags` as well as returned, so callers that
/// recover (e.g. a definition's body) observe them.
/// treeNodeType resolves a Tree type to its unfolded node type, binding Self
/// to the Tree descriptor itself.
fn treeNodeType(io: std.Io, wo: stores.WO, gen: *Gen, ty: myc.DynType) !myc.DynType {
    const root = try myc.DynType.treeRoot(io, ty.tree);
    return gen.loadDynTypeCtx(io, wo, ty.tree.node, root);
}

const ShapeView = struct {
    ty: myc.DynType,
    binder: ?myc.AnyType = null,
    distinct: ?myc.DistinctType = null,
};

/// shapeView unfolds Tree wrappers and Distinct bases to the container shape
/// a field/case/slot access operates on, retaining the Tree binder and the
/// last Distinct mark.
fn shapeView(io: std.Io, wo: stores.WO, gen: *Gen, ty: myc.DynType) !ShapeView {
    var cur = ty;
    var binder: ?myc.AnyType = null;
    var distinct: ?myc.DistinctType = null;
    while (true) {
        switch (cur) {
            .tree => {
                const root = try myc.DynType.treeRoot(io, cur.tree);
                binder = root;
                cur = try gen.loadDynTypeCtx(io, wo, cur.tree.node, root);
            },
            .distinct => {
                distinct = cur.distinct;
                cur = try gen.loadDynTypeCtx(io, wo, cur.distinct.base, binder);
            },
            else => return .{ .ty = cur, .binder = binder, .distinct = distinct },
        }
    }
}

/// wrapTreeCode annotates a value of the unfolded node layout as the Tree
/// type without changing its bits.
fn wrapTreeCode(io: std.Io, wo: stores.WO, gen: *Gen, result: Code, tree_ty: myc.DynType) !Code {
    if (result.ty) |got| {
        if (got == .tree and got.tree.node == tree_ty.tree.node) return result;
    }
    const at = try anyTypeFor(io, wo, tree_ty);
    const exemplar = try gen.typeNode(io, wo, at);
    const cast = try gen.pb.castDyn(exemplar, result.node);
    return .{ .node = cast, .bits = result.bits, .ty = tree_ty };
}

pub fn compileAST(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    const tree = gen.ab.tree();
    const want = expected;
    var work_expected = expected;
    if (expected) |exp| {
        if (exp == .tree) work_expected = try treeNodeType(io, wo, gen, exp);
    }
    const code = try switch (tree.asUnion(node)) {
        .Number => |s| compileNumber(io, wo, gen, diags, node, s, work_expected),
        .Symbol => |s| compileSymbolRef(io, wo, gen, scope, diags, node, s, work_expected),
        // A dotted name resolves as a whole first (an imported package's
        // symbol, e.g. `ns.get`, or a type alias); failing that, its first
        // segment is a value and the rest are symbolically named field/case
        // accesses.
        .DotPair => |pair| blk: {
            var buf: [astx.symbol_name_buf_len]u8 = undefined;
            if (tree.symbolName(node, &buf)) |s| {
                if (scope.get(s) != null or gen.file_scope.get(s) != null or
                    gen.values.get(s) != null or gen.builtins.get(s) != null or
                    std.mem.eql(u8, s, "self"))
                {
                    break :blk try compileSymbolRef(io, wo, gen, scope, diags, node, s, work_expected);
                }
            }
            break :blk try compileDotAccess(io, wo, gen, scope, diags, node, pair, work_expected);
        },
        .SExpr => |children| compileSExpr(io, wo, gen, scope, diags, node, children, work_expected),
        // A Lambda compiles to a Proc value, referenced as the program's
        // data. A bare lambda uses the auto rule: a closure only when it
        // closes over enclosing-scope variables.
        .Lambda => compileLambdaExpr(io, wo, gen, scope, diags, node, work_expected, .auto),
        // A Lazy compiles to a zero-input program wrapped as a Lazy value
        // whose output type comes from the annotation (or the expected Lazy
        // type when one is given).
        .Lazy => compileLazyExpr(io, wo, gen, scope, diags, node, work_expected),
        .String => compileStringLiteral(io, wo, gen, scope, diags, node, work_expected),
        .Array => |items| compileListLiteral(io, wo, gen, scope, diags, node, items, work_expected),
        .Tuple => |items| compileProductLiteral(io, wo, gen, scope, diags, node, items, work_expected),
        .ColonPair => |pair| compileColonPair(io, wo, gen, scope, diags, node, pair, work_expected),
        // A LUT compiles to a Proc value: an expected Proc type supplies its
        // input/output types, otherwise they are inferred from the cases.
        .LUT => compileLutExpr(io, wo, gen, scope, diags, node, work_expected),
        // A `{stmt...}` block evaluates to its last single expression
        // (assignments and earlier expressions are statements with no
        // expected type). Against an expected Struct or TaggedUnion the
        // block is that type's value body: its exports name the fields.
        .Spore => blk: {
            if (work_expected) |exp| {
                if (exp == .distinct) {
                    if (gen.loadDynType(io, wo, exp.distinct.base)) |base| {
                        switch (base) {
                            .product => |fs| {
                                if (try structLayoutFromMark(io, wo, gen, exp.distinct, fs, StructLayout)) |layout| {
                                    defer gen.alloc.free(layout.fields);
                                    break :blk try compileStructLiteral(io, wo, gen, scope, diags, node, layout, work_expected, false);
                                }
                            },
                            .sum => |cases| {
                                if (try structLayoutFromMark(io, wo, gen, exp.distinct, cases, UnionLayout)) |layout| {
                                    defer gen.alloc.free(layout.fields);
                                    break :blk try compileUnionLiteral(io, wo, gen, scope, diags, node, layout, work_expected, false);
                                }
                            },
                            else => {},
                        }
                    } else |_| {}
                }
            }
            break :blk compileBodyExpr(io, wo, gen, scope, diags, node, work_expected);
        },
        .CID => |cid| compileCidLiteral(io, wo, gen, scope, diags, node, cid.cid, work_expected),
        // A quote stops compilation: the quoted node is translated into a
        // #AST value (recorded as a constant) instead of being compiled, and
        // its node rides along on the Code for #compileAST/#TypeOfEval.
        .Quote => |quote| compileQuote(io, wo, gen, quote),
        // A bare `#name` in value position has no lowering of its own
        // (primitives are only meaningful at the head of an SExpr). `#AST`
        // is the exception: it evaluates to the type of an AST node, boxed
        // as an AnyType (the same value `(#anyType #AST)` produces). Every
        // other primitive resolved at the head of an SExpr is handled by
        // compileSExpr.
        .Prim => |p| switch (sc.primFromName(p) orelse return error.UnknownPrim) {
            .AST => anyTypeBox(io, wo, gen, try astDynType(gen, io, wo)),
            else => error.UnknownPrim,
        },
        else => error.UnsupportedExpr,
    };
    // Enforce the expected type at the single point every expression flows
    // through: a concrete value in an AnyValue position is erased into a real
    // AnyValue cell, and a concrete mismatch is reported. Lowering functions
    // that already conform are unaffected (conform is idempotent).
    var out = code;
    if (want) |exp| {
        if (exp == .tree) out = try wrapTreeCode(io, wo, gen, out, exp);
    }
    return conform(io, wo, gen, scope, diags, out, want, node);
}

/// astAnyType returns the #AST AnyType descriptor for this compilation,
/// cached in the compilation's zctx.
pub fn astAnyType(gen: *Gen, io: std.Io) anyerror!myc.AnyType {
    return gen.zctx.anyTypeOf(astvalue.marshaledType, io);
}

/// astDynType loads the #AST type as a DynType.
pub fn astDynType(gen: *Gen, io: std.Io, wo: stores.WO) anyerror!myc.DynType {
    return gen.loadDynType(io, wo, try astAnyType(gen, io));
}

/// astConst decodes a constant value that carries #AST (a quote recorded as
/// a constant, a def, or an imported symbol) back into a node, or returns
/// null when the value is not of the #AST type. The decoded nodes are
/// appended to the compilation's builder under a synthetic source, so a
/// reference to an AST constant can carry its AST for #compileAST and
/// #TypeOfEval without a value round trip.
pub fn astConst(io: std.Io, gen: *Gen, v: myc.AnyValue) anyerror!?ast_mod.Node {
    const at = try astAnyType(gen, io);
    if (v._type.type2 != at.type2 or v._type.ref.cid != at.ref.cid) return null;
    return try astvalue.decodeAnyValue(gen.ab, gen.zctx, io, gen.ro, gen.alloc, v);
}

/// anyTypeBox records `ty` as an AnyType constant: the value `#anyType T`,
/// `#TypeOf`, and `#TypeOfEval` produce.
pub fn anyTypeBox(io: std.Io, wo: stores.WO, gen: *Gen, ty: myc.DynType) anyerror!Code {
    const at = try anyTypeFor(io, wo, ty);
    const box_ty: myc.DynType = .{ .any_type = .{} };
    const box = try gen.addConst(tightBytes(myc.AnyType, &at), try anyTypeFor(io, wo, box_ty));
    return .{ .node = box, .ty = box_ty };
}

/// compileQuote lowers a `'node` expression: the quoted node becomes a #AST
/// value constant, and the node rides on the Code so #compileAST and
/// #TypeOfEval can compile it directly, keeping its source spans.
pub fn compileQuote(io: std.Io, wo: stores.WO, gen: *Gen, quote: ast_mod.Quote) anyerror!Code {
    const av = try astvalue.makeAnyValue(gen.alloc, gen.zctx, io, wo, gen.ab.tree(), quote.body);
    return .{
        .node = try gen.refConst(io, av),
        .ty = try gen.loadDynType(io, wo, av._type),
        .ast = quote.body,
    };
}

/// resolveCompileTimeAst compiles `node` as a compile-time #AST expression
/// and returns the AST it denotes: a quote's node, or an AST constant from a
/// binding/def/import. It is the operand resolution shared by #compileAST
/// and #TypeOfEval; the runtime value itself is discarded.
pub fn resolveCompileTimeAst(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node) anyerror!ast_mod.Node {
    const opt = try compileAST(io, wo, gen, scope, diags, node, try astDynType(gen, io, wo));
    return opt.ast orelse return error.CompileTimeASTRequired;
}

/// evalLazyAny evaluates a compiled Lazy program through `mvm` and returns
/// the value it produced: an AnyValue carrying the result's own descriptor.
pub fn evalLazyAny(mvm: MVM, ro: stores.RO, alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, lazy_av: myc.AnyValue) anyerror!myc.AnyValue {
    const prog = try myc.load(myc.AnyProg, io, ro, lazy_av.ref.cast(myc.AnyProg));
    const desc = try myc.load(myc.LazyType, io, ro, lazy_av._type.ref.cast(myc.LazyType));
    return mvm.eval(io, alloc, ro, wo, .{ .prog = prog, .out = desc.out });
}

/// expandMacroCall expands a macro call: a `#fnr` template is substituted,
/// and a `#macro` function is evaluated at compile time (with each argument's
/// form as its AST) and the AST it returns is compiled at the call site.
/// Returns null when `node` is not a macro call.
pub fn expandMacroCall(io: std.Io, wo: stores.WO, gen: *Gen, diags: *Diagnostics, node: ast_mod.Node) anyerror!?ast_mod.Node {
    const call = sc.macroCall(gen.ab.tree(), gen.macros, node) orelse return null;
    return switch (call.def) {
        .fnr => |d| @as(?ast_mod.Node, try sc.expandFnr(gen.ab, d, call.args)),
        .func => |d| @as(?ast_mod.Node, try expandFuncMacro(gen.ro, gen.zctx, gen.mvm, io, wo, gen.alloc, diags, gen.ab, gen.values, gen.builtins, gen.macros, gen.asts, gen.analyzer, d, call.args)),
    };
}

/// expandFuncMacro expands a function macro call. The macro's function is
/// resolved and validated (parameters must be #AST, result #AST), each
/// argument form is wrapped in a Quote, and `(#apply fn <forms>)` is compiled
/// as a zero-input program whose output is #AST. That program is evaluated at
/// compile time through the compiler's MVM, and the AST it produces is
/// returned as a node for the caller to compile at the call site.
pub fn expandFuncMacro(
    ro: stores.RO,
    zctx: *zmyc.Ctx,
    mvm: ?MVM,
    io: std.Io,
    wo: stores.WO,
    alloc: std.mem.Allocator,
    diags: *Diagnostics,
    ab: *astx.Builder,
    values: *const ValueIndex,
    builtins: *const ValueIndex,
    macros: *const MacroIndex,
    asts: *const AstIndex,
    analyzer: *myc.Analyzer,
    def: sc.FuncDef,
    args: []const ast_mod.Node,
) anyerror!ast_mod.Node {
    const vm = mvm orelse return error.MacroNotSupportedHere;
    const lambda = sc.macroLambda(asts, ab.tree(), def.fn_node) orelse return error.ExpectedMacroFn;
    const nparams = try sc.validateMacroFn(alloc, io, wo, ro, def.scope, asts, ab.tree(), lambda);

    // Layout nodes between arguments are formatting, not arguments.
    var call_args: std.ArrayList(ast_mod.Node) = .empty;
    defer call_args.deinit(alloc);
    for (args) |a| {
        if (ast_mod.isLayout(a)) continue;
        try call_args.append(alloc, a);
    }
    if (call_args.items.len != nparams) return error.MacroArity;

    // Auto-quote every argument form: the function receives the AST of each
    // argument, not a compiled value of it.
    const quotes = try alloc.alloc(ast_mod.Node, call_args.items.len);
    defer alloc.free(quotes);
    for (call_args.items, 0..) |a, i| quotes[i] = try astx.finishList(ab, .Quote, &.{a});
    const arg_expr: ast_mod.Node = switch (call_args.items.len) {
        0 => try astx.finishList(ab, .Tuple, &.{}),
        1 => quotes[0],
        else => try astx.finishList(ab, .Tuple, quotes),
    };

    // Synthesize `(#apply lambda arg-expr)` and compile it as a zero-input
    // program with output #AST. `#apply` packs a multi-argument call into the
    // lambda's declared Product[#AST, ...] input.
    const apply_beg = try ab.addText("<macro>", "#apply");
    const apply_prim = astx.makeNode(.Prim, apply_beg, apply_beg + 6, false);
    const call = try astx.finishList(ab, .SExpr, &.{ apply_prim, lambda, arg_expr });
    const ast_at = try zctx.anyTypeOf(astvalue.marshaledType, io);
    const lazy_av = try compileScriptProgramAt(ro, zctx, io, wo, alloc, diags, ab, call, 0, 0, values, builtins, def.scope, macros, asts, ast_at, analyzer, false, vm);
    const result = try evalLazyAny(vm, ro, alloc, io, wo, lazy_av);
    if (result._type.type2 != ast_at.type2 or result._type.ref.cid != ast_at.ref.cid) {
        return error.MacroResultNotAST;
    }
    return astvalue.decodeAnyValue(ab, zctx, io, ro, alloc, result);
}

/// compileBodyExpr lowers a nested Body value: assignments and earlier single
/// expressions are statements, and the last single expression is the value,
/// checked against `expected`. Locals bound in the body must each be read at
/// least once. A Body with no single expression has no value.
fn compileBodyExpr(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, body: ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    var elems = try decodeBody(gen, body);
    defer elems.deinit(gen.alloc);
    const result_idx = lastLooseIndex(elems.items) orelse {
        // A body with no bare final expression but with `.field = value`
        // exports is a Struct literal. Without an expected Distinct to name
        // the layout, lower it as an anonymous Struct (see
        // compileInferredStructLiteral), so `s = {.x = v}` is an ordinary
        // binding.
        if (expected == null and hasExportBinds(gen.ab.tree(), elems.items)) {
            return compileInferredStructLiteral(io, wo, gen, scope, diags, body, expected);
        }
        return error.EmptyBody;
    };

    var body_scope = Scope.init(gen.alloc, scope);
    defer body_scope.deinit();

    var code: Code = undefined;
    var stmts: std.ArrayList(Code) = .empty;
    defer stmts.deinit(gen.alloc);
    for (elems.items, 0..) |elem, i| {
        switch (elem) {
            .bind => |b| {
                // A discarded (`_`) binding returns its Code; sequence it
                // with the rest so its effects are not dropped as dead code.
                if (try compileBinding(io, wo, gen, &body_scope, diags, b, null)) |discarded| {
                    try stmts.append(gen.alloc, discarded);
                }
            },
            .loose => |node| {
                if (ast_mod.isLayout(node)) continue;
                const exp: ?myc.DynType = if (i == result_idx) expected else null;
                const res = try compileAST(io, wo, gen, &body_scope, diags, node, exp);
                if (i == result_idx) code = res else try stmts.append(gen.alloc, res);
            },
        }
    }
    try reportUnusedLocals(&body_scope, diags, gen.alloc);
    // Sequence non-final statements with the result so their effects are not
    // dropped as dead code (see sequenceStatements).
    if (stmts.items.len > 0 and code.ty != null) return sequenceStatements(io, wo, gen, stmts.items, code);
    return code;
}

/// hasExportBinds reports whether a body's assignments include an export
/// (`.field = value`), the field syntax of a Struct/TaggedUnion literal.
fn hasExportBinds(tree: astx.Tree, elems: []const ast_mod.Spore.Element) bool {
    for (elems) |elem| switch (elem) {
        .bind => |b| if (classifyLabel(tree, b.label) == .@"export") return true,
        .loose => {},
    };
    return false;
}

/// compileInferredStructLiteral lowers a Struct literal that has no expected
/// Distinct type into an anonymous Struct. The body's `.field = value`
/// exports name the fields in source order and the values' natural types give
/// the field types; the result is a Distinct carrying a synthesized TypeInfo,
/// so `s.field` still reads by name. This makes a standalone `s = {.x = v}`
/// binding compile like any other value instead of failing with EmptyBody.
fn compileInferredStructLiteral(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, value: ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    const tree = gen.ab.tree();
    var elems = try decodeBody(gen, value);
    defer elems.deinit(gen.alloc);

    var body_scope = Scope.init(gen.alloc, scope);
    defer body_scope.deinit();
    var stmts: std.ArrayList(Code) = .empty;
    defer stmts.deinit(gen.alloc);

    // Pass one: bind the body's locals and discarded statements, so every
    // field value (compiled below) sees them regardless of source order.
    for (elems.items) |elem| switch (elem) {
        .bind => |b| switch (classifyLabel(tree, b.label)) {
            .@"export", .qualifier_error => {},
            .discard, .local => {
                if (try compileBinding(io, wo, gen, &body_scope, diags, b, null)) |discarded| {
                    try stmts.append(gen.alloc, discarded);
                }
            },
        },
        .loose => {},
    };

    // Pass two: compile the exported field values and collect their natural
    // types in source order.
    var fields: std.ArrayList(StructLayoutField) = .empty;
    defer fields.deinit(gen.alloc);
    var codes: std.ArrayList(Code) = .empty;
    defer codes.deinit(gen.alloc);
    for (elems.items) |elem| switch (elem) {
        .bind => |b| switch (classifyLabel(tree, b.label)) {
            .@"export" => {
                if (fields.items.len == MaxFields) return error.StructTooManyFields;
                const nm = tree.labelName(b.label);
                if (std.mem.eql(u8, nm, "_")) return error.ExportQualifier;
                for (fields.items) |f| {
                    if (std.mem.eql(u8, f.name, nm)) return error.StructDuplicateField;
                }
                const res = compileAST(io, wo, gen, &body_scope, diags, b.value, null) catch |e| {
                    try recordNodeErr(diags, gen, e, b.value);
                    return error.CompileFailed;
                };
                const ty = res.ty orelse return error.CannotInfer;
                try fields.append(gen.alloc, .{ .name = nm, .ty = ty });
                try codes.append(gen.alloc, res);
            },
            .discard, .local => {},
            .qualifier_error => return error.ExportQualifier,
        },
        .loose => |node| {
            if (!ast_mod.isLayout(node)) return error.StructBodyStatement;
        },
    };
    if (fields.items.len == 0) return error.EmptyBody;

    const built = try buildStructType(gen.alloc, io, wo, .{ .fields = fields.items });
    var bits: ?myc.Builder.Node = null;
    for (codes.items) |c| {
        const ty = c.ty.?;
        var node = c.node;
        if (concatCellNeedsWrap(ty)) node = try wrapCellAsUnit(io, wo, gen, node, ty);
        bits = if (bits) |b| try gen.pb.concat(b, node) else node;
    }
    const type_node = try gen.typeNode(io, wo, built.at);
    const cast = try gen.pb.cast(type_node, bits.?);
    try reportUnusedLocals(&body_scope, diags, gen.alloc);

    var result: Code = .{ .node = cast, .ty = .{ .distinct = built.d } };
    if (stmts.items.len > 0) result = try sequenceStatements(io, wo, gen, stmts.items, result);
    return conform(io, wo, gen, scope, diags, result, expected, value);
}

/// compileNumber lowers a number literal. When no expected type is given,
/// it is emitted at its natural width. When a bit-string type is expected
/// and the value fits, it is emitted at that width (widths beyond the
/// 24-bit immediate limit are built by concatenating two 16-bit halves);
/// otherwise CannotInfer.
pub fn compileNumber(io: std.Io, wo: stores.WO, gen: *Gen, diags: *Diagnostics, node: ast_mod.Node, s: []const u8, expected: ?myc.DynType) anyerror!Code {
    _ = .{ io, wo, diags, node };
    const v = try astx.parseInt(u64, s, 0);
    if (expected) |exp| {
        switch (classifyExpected(exp)) {
            .any => {},
            .bitwidth => |w| {
                if (!fitsWidth(v, w)) {
                    return error.CannotInfer;
                }
                const n = try gen.imm(io, wo, @intCast(w), v);
                // A `#Bit` expected type is the leaf Bit: emit the immediate
                // as the 1-bit constant it is, then CAST it to Bit (the bits
                // are identical, and codeFor gives both the same pool). The
                // node's analyzed type is what UNITE and typed call sites see,
                // so it must be the declared leaf, not Array[Bit, 1].
                if (std.meta.activeTag(exp) == .bit) {
                    const bit_at = try anyTypeFor(io, wo, .{ .bit = .{} });
                    const ex = try gen.typeNode(io, wo, bit_at);
                    return .{ .node = try gen.pb.cast(ex, n), .bits = 1, .ty = .{ .bit = .{} } };
                }
                return .{ .node = n, .bits = w, .ty = try bitWidthTy(io, wo, w) };
            },
            .other => {
                return error.CannotInfer;
            },
        }
    }
    // Natural type: 0 and 1 are Bit; every other value is the narrowest
    // Array[Bit, n] that holds it.
    if (v <= 1) {
        const n = try gen.imm(io, wo, 1, v);
        return .{ .node = n, .bits = 1, .ty = .{ .bit = .{} } };
    }
    const width: u8 = numWidth(v);
    const n = try gen.imm(io, wo, width, v);
    return .{ .node = n, .bits = width, .ty = try bitWidthTy(io, wo, width) };
}

/// treeMatchesExpected reports whether a Tree-typed value satisfies an
/// expected value of its unfolded node type (Tree is layout-transparent).
fn treeMatchesExpected(io: std.Io, wo: stores.WO, gen: *Gen, got: myc.DynType, exp: myc.DynType) bool {
    if (got != .tree or exp == .tree) return false;
    const node_ty = treeNodeType(io, wo, gen, got) catch return false;
    return typesMatch(node_ty, exp) and layoutsAgree(io, wo, gen, node_ty, exp);
}

/// compileSymbolRef resolves a symbol to a previously-bound Code. When a
/// static type is known it must match the expected type; a dynamic symbol
/// (e.g. an untyped parameter) is only acceptable under an `any` expected
/// type.
pub fn compileSymbolRef(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, s: []const u8, expected: ?myc.DynType) anyerror!Code {
    // `_` only ever appears as an assignment label: it discards a value and
    // can never be read.
    if (std.mem.eql(u8, s, "_")) return error.ReadUnderscore;
    // A `.sym` read (an export DotPair) reaches here under
    // its joined ".sym" name. Exports are reachable as plain names (a
    // body's exports are also locals), so reading the export namespace has
    // no valid form.
    if (node.tag == .DotPair) {
        const sym_tree = gen.ab.tree();
        if (sym_tree.isExportDotPair(sym_tree.asUnion(node).DotPair)) {
            return error.ReadExport;
        }
    }
    const b = scope.get(s) orelse {
        // `self` is the currently-running Proc: a recursion may apply it to
        // a new input. It has no scope binding (it refers to the Proc that
        // is running the very program being built), so it is recognized
        // here.
        if (std.mem.eql(u8, s, "self")) {
            if (expected) |exp| {
                switch (classifyExpected(exp)) {
                    .any => {},
                    // An apply whose callee is `self` only ever comes
                    // through the untyped `(apply self ...)` rule below.
                    else => return error.CannotInfer,
                }
            }
            return .{ .node = try gen.pb.selfNode() };
        }
        // An imported symbol (e.g. `ns.get`) dumped into the file's scope
        // by dumpPackage is a mycelium value; reference it directly, carrying
        // its static type when it has one.
        if (gen.file_scope.get(s)) |v| {
            const ty = typeFromAnyType(gen.alloc, io, gen.ro, v._type) catch null;
            if (expected) |exp| {
                if (ty) |got| {
                    if (!typesMatch(got, exp)) {
                        if (try castUnitWrap(io, wo, gen, .{ .node = try gen.refConst(io, v), .bits = null, .ty = ty }, got, exp)) |wrapped| return wrapped;
                        if (classifyExpected(exp) != .any) return error.CannotInfer;
                    }
                } else switch (classifyExpected(exp)) {
                    .any => {},
                    else => return error.CannotInfer,
                }
            }
            return .{ .node = try gen.refConst(io, v), .bits = if (ty) |t| dynTypeBits(t) else null, .ty = ty, .ast = try astConst(io, gen, v) };
        }
        // A def'd value of this package (e.g. a constant defined in another
        // file, or a preamble constant): reference it directly, carrying its
        // static type so the position's expected type is checked against it.
        if (gen.values.get(s) orelse gen.builtins.get(s)) |v| {
            const ty = typeFromAnyType(gen.alloc, io, gen.ro, v._type) catch null;
            return .{ .node = try gen.refConst(io, v), .bits = if (ty) |t| dynTypeBits(t) else null, .ty = ty, .ast = try astConst(io, gen, v) };
        }
        diags.setDetail(error.UndefinedSymbol, "undefined symbol '{s}'", .{s});
        return error.UndefinedSymbol;
    };
    if (expected) |exp| {
        if (b.ty) |got| {
            if (!typesMatch(got, exp)) {
                if (treeMatchesExpected(io, wo, gen, got, exp)) return b;
                if (try castUnitWrap(io, wo, gen, b, got, exp)) |wrapped| return wrapped;
                // An erased (any) expected type defers to conform, which
                // erases a concrete value into an AnyValue cell; only a
                // concrete mismatch is an error here.
                if (classifyExpected(exp) != .any) return error.CannotInfer;
            }
            return b;
        }
        switch (classifyExpected(exp)) {
            .any => return b,
            else => {
                return error.CannotInfer;
            },
        }
    }
    return b;
}

/// compileEnumValue compiles an enum value reference: `name` names one of the
/// expected Enum's allowed values. The value is emitted as a base-bit
/// immediate and typed as the Enum Distinct.
pub fn compileEnumValue(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, d: myc.DistinctType, name: []const u8, expected: ?myc.DynType) anyerror!Code {
    const info = try myccanon.getEnumInfo(io, gen.alloc, gen.ro, d);
    defer myccanon.freeEnumInfo(gen.alloc, info);
    var value: ?u32 = null;
    for (info.values) |v| {
        if (std.mem.eql(u8, v.name, name)) {
            value = v.value;
            break;
        }
    }
    const n = try gen.imm(io, wo, info.width, value orelse return error.UnknownEnumValue);
    // Cast the base bits into the Enum Distinct so the runtime value carries
    // the Distinct descriptor (the base bits are layout-identical).
    const at = try distinctAnyType(gen.alloc, io, wo, d);
    const type_node = try gen.typeNode(io, wo, at);
    const cast = try gen.pb.cast(type_node, n);
    const result: Code = .{ .node = cast, .bits = @intCast(info.width), .ty = .{ .distinct = d } };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// compileLambdaExpr compiles a Lambda node (a nested Proc) to a Proc
/// value, referenced as the program's data. `kind` selects the closure/
/// proc shape (see LambdaKind); the current scope is the lambda's
/// enclosing scope for capture analysis. Only an `any` or Proc expected
/// type is compatible.
/// ClosurePartsAt is the compile-time decomposition of a closure's Distinct
/// type: the context type, the user-visible input `In`, the output, and the
/// inner proc's full input `Product[Ctx, In]`.
pub const ClosurePartsAt = struct {
    /// base_at is the closure Distinct's base:
    /// Product[Ctx, Proc[Product[Ctx, In], Out]].
    base_at: myc.AnyType,
    ctx_at: myc.AnyType,
    in_at: myc.AnyType,
    out_at: myc.AnyType,
    proc_in_at: myc.AnyType,
    ctx_ty: myc.DynType,
    in_ty: myc.DynType,
    out_ty: myc.DynType,
};

/// closurePartsAt decomposes a closure Distinct type into its parts, or null
/// when `d` is not a closure.
pub fn closurePartsAt(io: std.Io, wo: stores.WO, gen: *Gen, d: myc.DistinctType) !?ClosurePartsAt {
    if (!try myccanon.isClosure(d)) return null;
    const base = try gen.loadDynType(io, wo, d.base);
    const base_fs = switch (base) {
        .product => |fs| fs,
        else => return null,
    };
    if (base_fs.len != 2) return null;
    const ctx_at = base_fs[0];
    const proc_at = base_fs[1];
    const pd = try gen.loadDynType(io, wo, proc_at);
    const p = switch (pd) {
        .proc => |p| p,
        else => return null,
    };
    const pin = try gen.loadDynType(io, wo, p.in);
    const pin_fs = switch (pin) {
        .product => |fs| fs,
        else => return null,
    };
    if (pin_fs.len != 2) return null;
    return .{
        .base_at = d.base,
        .ctx_at = ctx_at,
        .in_at = pin_fs[1],
        .out_at = p.out,
        .proc_in_at = p.in,
        .ctx_ty = try typeFromAnyType(gen.alloc, io, gen.ro, ctx_at),
        .in_ty = try typeFromAnyType(gen.alloc, io, gen.ro, pin_fs[1]),
        .out_ty = try typeFromAnyType(gen.alloc, io, gen.ro, p.out),
    };
}

/// isClosureType reports whether a static spore type is a closure Distinct.
pub fn isClosureType(io: std.Io, gen: *Gen, ty: ?myc.DynType) bool {
    _ = io;
    _ = gen;
    const t = ty orelse return false;
    if (t != .distinct) return false;
    return myccanon.isClosure(t.distinct) catch false;
}

/// buildCtxNode packs a lambda's captured values into its Ctx value: the
/// single capture cell for one capture, a Product of the capture cells for
/// several, or the empty product for a forced closure with none. Captures
/// must have statically-known types (spore is statically typed).
pub fn buildCtxNode(io: std.Io, wo: stores.WO, gen: *Gen, ctx_at: myc.AnyType, captures: []const Capture) anyerror!myc.Builder.Node {
    if (captures.len == 0) {
        const ex = try gen.typeNode(io, wo, ctx_at);
        return gen.pb.cast(ex, try gen.imm(io, wo, 0, 0));
    }
    if (captures.len == 1) {
        const c = captures[0];
        const ct = c.code.ty orelse return error.CaptureTypeUnknown;
        // A capture already typed as the context needs no re-type: the CAST
        // would be an identity.
        const ctx_ty = try gen.loadDynType(io, wo, ctx_at);
        if (ct.eql(ctx_ty)) return c.code.node;
        const ex = try gen.typeNode(io, wo, ctx_at);
        return gen.pb.cast(ex, c.code.node);
    }
    var acc: ?myc.Builder.Node = null;
    for (captures) |c| {
        const ct = c.code.ty orelse return error.CaptureTypeUnknown;
        const unit = try wrapCellAsUnit(io, wo, gen, c.code.node, ct);
        acc = if (acc) |a| try gen.pb.concat(a, unit) else unit;
    }
    const ex = try gen.typeNode(io, wo, ctx_at);
    return gen.pb.cast(ex, acc.?);
}

/// buildClosureValue builds a closure value from a compiled (closure-shaped)
/// proc and its captures: a Distinct value whose base is `Product[Ctx,
/// Proc[Product[Ctx, In], Out]]`. The captures are bound at creation time.
pub fn buildClosureValue(io: std.Io, wo: stores.WO, gen: *Gen, proc_value: myc.AnyValue, captures: []const Capture) anyerror!Code {
    const proc_dyn = try gen.loadDynType(io, wo, proc_value._type);
    if (std.meta.activeTag(proc_dyn) != .proc) return error.ExpectedProcType;
    const in_dyn = try gen.loadDynType(io, wo, proc_dyn.proc.in);
    const in_fs = switch (in_dyn) {
        .product => |fs| fs,
        else => return error.ExpectedProcType,
    };
    if (in_fs.len != 2) return error.ExpectedProcType;
    const ctx_at = in_fs[0];
    const inner_in_at = in_fs[1];
    const out_at = proc_dyn.proc.out;

    const ctx_ty = try typeFromAnyType(gen.alloc, io, gen.ro, ctx_at);
    const ctx_node = try buildCtxNode(io, wo, gen, ctx_at, captures);
    const proc_ty = try typeFromAnyType(gen.alloc, io, gen.ro, proc_value._type);
    const proc_node = try gen.refConst(io, proc_value);
    const pair_bits = try gen.pb.concat(
        try wrapCellAsUnit(io, wo, gen, ctx_node, ctx_ty),
        try wrapCellAsUnit(io, wo, gen, proc_node, proc_ty),
    );
    const built = try buildClosureType(gen.alloc, io, wo, inner_in_at, out_at, ctx_at);
    const exemplar = try gen.typeNode(io, wo, built.at);
    return .{ .node = try gen.pb.cast(exemplar, pair_bits), .ty = .{ .distinct = built.d } };
}

pub fn compileLambdaExpr(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, expected: ?myc.DynType, kind: LambdaKind) anyerror!Code {
    // A lookup-table body compiles to a closed proc: it has no capture
    // context, so an expected closure type cannot be satisfied.
    const is_lut = gen.ab.tree().lambda(node).body.tag == .LUT;
    // An expected closure type forces the closure shape even with no captures
    // (the context is then the empty product).
    const want_closure = isClosureType(io, gen, expected);
    if (is_lut and want_closure) return error.CannotInfer;
    if (expected) |exp| {
        switch (classifyExpected(exp)) {
            .any => {},
            .bitwidth => {
                return error.CannotInfer;
            },
            .other => {
                const is_proc = std.meta.activeTag(exp) == .proc;
                if (!is_proc and !want_closure) {
                    return error.CannotInfer;
                }
            },
        }
    }
    // A lambda compiled against a plain Proc expected type is a proc: procs
    // cannot capture, so its free variables must resolve at compile time
    // (the values index / file scope) rather than as enclosing-scope
    // captures. This is the shape package defs compile with (their lambdas
    // get a null parent), and the shape a script's exported do proc needs:
    // the script's top-level locals are compile-time values, so a reference
    // resolves without a capture, and the proc value conforms to the plain
    // Proc field type instead of tripping over a closure wrapper.
    const want_proc = if (expected) |exp| (std.meta.activeTag(exp) == .proc and !want_closure) else false;
    const captures = if (want_proc or is_lut) try gen.alloc.alloc(Capture, 0) else try collectCaptures(gen.alloc, gen.ab.tree(), node, scope);
    defer gen.alloc.free(captures);
    const actual_kind: LambdaKind = if (is_lut) .proc else if (kind == .closure or want_closure) .closure else kind;
    const proc_value = try compileLambda(gen.ro, gen.zctx, io, wo, gen.alloc, diags, gen.ab, node, gen.values, gen.builtins, gen.file_scope, gen.macros, gen.asts, actual_kind, if (want_proc) null else scope, gen.analyzer, gen.mvm);
    if (captures.len > 0 or actual_kind == .closure) {
        return buildClosureValue(io, wo, gen, proc_value, captures);
    }
    const proc_ty = try typeFromAnyType(gen.alloc, io, gen.ro, proc_value._type);
    return .{ .node = try gen.refConst(io, proc_value), .bits = null, .ty = proc_ty };
}

/// compileLazyExpr compiles a Lazy node (`\T { body }`) to a Lazy value: the
/// body becomes a zero-input program whose output type is the annotation's
/// resolved type (or the expected Lazy type's output when one is given), and
/// the program is referenced as the program's data.
pub fn compileLazyExpr(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    _ = scope;
    const lazy = gen.ab.tree().asUnion(node).Lazy;
    var out_ty = try resolveRetType(gen.alloc, io, wo, gen.ro, gen.file_scope, gen.asts, gen.ab, gen.macros, lazy.out_type) orelse return error.CannotInfer;
    if (expected) |e| {
        if (std.meta.activeTag(e) == .lazy) {
            out_ty = gen.loadDynType(io, wo, e.lazy.out) catch out_ty;
        }
    }
    const out_at = try anyTypeFor(io, wo, out_ty);
    const sp = nodeSpan(gen, node);
    const lazy_av = try compileScriptProgramAt(gen.ro, gen.zctx, io, wo, gen.alloc, diags, gen.ab, lazy.body, sp.beg, sp.end, gen.values, gen.builtins, gen.file_scope, gen.macros, gen.asts, out_at, gen.analyzer, false, gen.mvm);
    const ty = try typeFromAnyType(gen.alloc, io, gen.ro, lazy_av._type);
    return .{ .node = try gen.refConst(io, lazy_av), .bits = null, .ty = ty };
}

/// layoutsAgree reports whether two coarse-compatible static types have the
/// same concrete bit width, so a value of one can stand in for the other
/// without an invalid CAST. Types whose width cannot be computed are treated
/// as agreeing: the analyzer will decide. A Sum containing Refs has a
/// runtime-dependent internal layout, but its static width is still defined
/// (the widest case plus its tag), which is what the bit-identical CAST
/// requires.
pub fn layoutsAgree(io: std.Io, wo: stores.WO, gen: *Gen, a: myc.DynType, b: myc.DynType) bool {
    const as = gen.atSize(io, anyTypeFor(io, wo, a) catch return true) catch return true;
    const bs = gen.atSize(io, anyTypeFor(io, wo, b) catch return true) catch return true;
    return as == bs;
}

/// conform checks a compiled Code against an expected type, returning the
/// Code unchanged when no expected type is given, the Code when its static
/// type matches, a value cast into a unit Product[T] or Array[T, 1]
/// when the result's static type is T, or CannotInfer. A dynamically-typed
/// result (an AnyValue-valued callee's output) is acceptable in any
/// position: the caller vouches for the value's real type, and only bits
/// move at runtime.
pub fn conform(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, result: Code, expected: ?myc.DynType, node: ast_mod.Node) anyerror!Code {
    _ = .{ scope, diags, node };
    const exp0 = expected orelse return result;
    var exp = exp0;
    var tree_expected: ?myc.DynType = null;
    if (exp == .tree) {
        tree_expected = exp;
        if (result.ty) |got| {
            if (got == .tree and got.tree.node == exp.tree.node) return result;
        }
        exp = treeNodeType(io, wo, gen, exp) catch return error.CannotInfer;
    }
    // A bottom-typed result (the empty Sum a `#panic` produces) never yields
    // a value, so it conforms to any expected type, including AnyValue. Adopt
    // the expected type and width so the surrounding context (a `#match` arm,
    // a declared return) sees a consistent static shape; the node itself is
    // unreachable.
    if (result.ty) |got| {
        if (isBottom(got)) {
            return .{ .node = result.node, .bits = result.bits orelse dynTypeBits(exp), .ty = exp };
        }
    }
    // There is no implicit conversion to AnyValue, except under the Unit
    // convention (a lambda with no resolved return type): a concrete value
    // used where an explicitly-declared AnyValue is expected must be wrapped
    // with `#anyValue`. A result that is already erased (AnyValue, opaque,
    // AnyType) is acceptable.
    if (std.meta.activeTag(exp) == .any_value) {
        if (result.ty) |got| {
            if (classifyExpected(got) == .any) return result;
            if (!gen.implicit_anyvalue) return error.AnyValueRequired;
            const cell = try anyValueCell(io, wo, gen, result);
            return .{ .node = cell, .ty = .{ .any_value = .{} } };
        }
        return result;
    }
    // An `any` expected type (AnyType, opaque) accepts any statically-typed
    // result; a concrete expected type (e.g. Array[Bit, n]) must match the
    // result's static type exactly.
    if (classifyExpected(exp) == .any) return result;
    if (result.ty) |got| {
        if (classifyExpected(got) == .any) return result;
        if (treeMatchesExpected(io, wo, gen, got, exp)) return result;
        if (typesMatch(got, exp)) {
            if (layoutsAgree(io, wo, gen, got, exp)) {
                if (tree_expected) |te| return try wrapTreeCode(io, wo, gen, result, te);
                return result;
            }
            return error.CannotInfer;
        }
        if (try castUnitWrap(io, wo, gen, result, got, exp)) |wrapped| return wrapped;
        if (tree_expected) |te| {
            if (typesMatch(got, exp) and layoutsAgree(io, wo, gen, got, exp)) {
                return try wrapTreeCode(io, wo, gen, result, te);
            }
        }
    } else if (tree_expected) |te| {
        if (result.ty) |got| {
            if (typesMatch(got, exp) and layoutsAgree(io, wo, gen, got, exp)) {
                return try wrapTreeCode(io, wo, gen, result, te);
            }
        }
    }
    return error.CannotInfer;
}

/// castUnitWrap casts a value of static type T into a unit Product[T]
/// or Array[T, 1] expected type, returning null when the expected type is
/// not a unit wrapper or T does not match the wrapped element type. It
/// also recognizes the bit-level equivalence of Bit and Array[Bit, 1]:
/// both are a single bit, and slot assignment only checks bit counts.
pub fn castUnitWrap(io: std.Io, wo: stores.WO, gen: *Gen, result: Code, got: myc.DynType, exp: myc.DynType) anyerror!?Code {
    // Bit <-> Array[Bit, 1] equivalence: a width-1 bit string and a Bit
    // hold the same bit, so they check against each other unchanged.
    const got_is_one_bit = std.meta.activeTag(got) == .bit or
        (got == .array and got.array.elem.type2.code == .BIT and got.array.len == 1);
    const exp_is_one_bit = std.meta.activeTag(exp) == .bit or
        (exp == .array and exp.array.elem.type2.code == .BIT and exp.array.len == 1);
    if (got_is_one_bit and exp_is_one_bit) return result;
    const inner: myc.AnyType = switch (exp) {
        .product => |fs| if (fs.len != 1) return null else fs[0],
        .array => |a| if (a.len != 1) return null else a.elem,
        else => return null,
    };
    // Load the inner leaf's dynamic structure to compare with the
    // result's static type.
    _ = try wo.post(io, 0, &.{}); // Bit's empty descriptor blob
    var ht = myc.ManagedType.init(io, gen.alloc, gen.ro, inner) catch return null;
    defer ht.deinit();
    if (!typesMatch(got, ht.x)) return null;

    const unit_at = try anyTypeFor(io, wo, exp);
    const exemplar = try gen.typeNode(io, wo, unit_at);
    const cast = try gen.pb.cast(exemplar, result.node);
    return Code{ .node = cast, .bits = result.bits, .ty = exp };
}

/// compileArgSoft compiles an AST node with a *preferred* expected type:
/// literal nodes (Number, String, Product, ColonPair, Array, Body, LUT) are
/// compiled against that type so they get widened to match; non-literal
/// expressions (symbol references, SExpr calls) keep their natural behavior
/// by compiling with null expected. This lets call sites nudge literal widths
/// without breaking dynamic argument passing.
pub fn compileArgSoft(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, arg: ast_mod.Node, preferred: ?myc.DynType) anyerror!Code {
    if (preferred == null) return compileAST(io, wo, gen, scope, diags, arg, null);
    return switch (arg.tag) {
        .Number, .String, .Array, .Tuple, .ColonPair, .CID, .Spore, .LUT => compileAST(io, wo, gen, scope, diags, arg, preferred),
        else => compileAST(io, wo, gen, scope, diags, arg, null),
    };
}

/// compileStringLiteral compiles a string literal to a String value, recorded
/// as a compile-time constant in the program data. The literal's bytes are
/// its decoded value: escape sequences are processed for a double-quoted
/// string, while a backtick string is taken verbatim.
pub fn compileStringLiteral(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    const s = try gen.ab.tree().stringValue(gen.alloc, node);
    defer gen.alloc.free(s);
    const str_val = try myc.String.init(io, wo, s);
    const byte_ty = try anyTypeFor(io, wo, try byteType(io, wo));
    const string_ty = try anyTypeFor(io, wo, .{ .list = .{ .elem = byte_ty } });
    const result = Code{
        .node = try gen.addConst(tightBytes(myc.String, &str_val), string_ty),
        .ty = .{ .list = .{ .elem = byte_ty } },
    };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// compileEmbedFile lowers `(#embedFile "path")` to a String constant holding
/// the referenced file's bytes. The path must be a String literal and the
/// bytes come from the file scope's EmbedTable, which the Session populated
/// from the package's `#embedFile` scan. An absent path means the file was not
/// loaded, reported at the call node via a diagnostic detail.
pub fn compileEmbedFile(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    if (children.len != 2) return error.EmbedArity;
    if (children[1].tag != .String) return error.EmbedPath;
    const path = try gen.ab.tree().stringValue(gen.alloc, children[1]);
    defer gen.alloc.free(path);
    const bytes = gen.file_scope.embeds.get(path) orelse {
        diags.setDetail(error.EmbedFileNotFound, "no file named {s} to embed", .{path});
        return error.EmbedFileNotFound;
    };
    const str_val = try myc.String.init(io, wo, bytes);
    const byte_ty = try anyTypeFor(io, wo, try byteType(io, wo));
    const string_ty = try anyTypeFor(io, wo, .{ .list = .{ .elem = byte_ty } });
    const result = Code{
        .node = try gen.addConst(tightBytes(myc.String, &str_val), string_ty),
        .ty = .{ .list = .{ .elem = byte_ty } },
    };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// compileEmbedFiles lowers `(#embedFiles "dir")` to a constant
/// `(#List (#Product String String))` (core:spore's Files): one (relative
/// path, contents) pair per regular file under `dir`, sorted by path. The
/// files come from the file scope's EmbedTable, where the Session stored them
/// as one encoded blob under the EMBED_FILES_TAG-prefixed directory path. An
/// absent directory means it could not be read, reported at the call node.
pub fn compileEmbedFiles(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    if (children.len != 2) return error.EmbedArity;
    if (children[1].tag != .String) return error.EmbedPath;
    const dir = try gen.ab.tree().stringValue(gen.alloc, children[1]);
    defer gen.alloc.free(dir);
    const blob = gen.file_scope.embeds.getFilesBlob(dir) orelse {
        diags.setDetail(error.EmbedFileNotFound, "no directory named {s} to embed", .{dir});
        return error.EmbedFileNotFound;
    };
    const files = try sc.decodeEmbedFiles(gen.alloc, blob);
    defer gen.alloc.free(files);

    // Each pair is a mycelium Product[String, String] of two posted String
    // values; the whole run of pairs is posted as the list's data blob. Posting
    // the value here (rather than emitting CONCAT/POST_RUN nodes) keeps the
    // program a single constant no matter how many files the directory holds.
    const Pair = myc.Product(&.{ myc.String, myc.String });
    const pairs = try gen.alloc.alloc(Pair, files.len);
    defer gen.alloc.free(pairs);
    for (files, 0..) |f, i| {
        pairs[i] = .{ .data = .{
            .@"0" = try myc.String.init(io, wo, f.path),
            .@"1" = try myc.String.init(io, wo, f.contents),
        } };
    }
    const list = try myc.List(Pair).initPacked(io, gen.alloc, wo, pairs);

    const byte_ty = try anyTypeFor(io, wo, try byteType(io, wo));
    const string_at = try anyTypeFor(io, wo, .{ .list = .{ .elem = byte_ty } });
    const pair_at = try anyTypeFor(io, wo, .{ .product = &.{ string_at, string_at } });
    const list_ty: myc.DynType = .{ .list = .{ .elem = pair_at } };
    const list_at = try anyTypeFor(io, wo, list_ty);
    const result = Code{
        .node = try gen.addConst(tightBytes(myc.List(Pair), &list), list_at),
        .ty = list_ty,
    };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// compileCidLiteral compiles a CID literal (`@<64 hex>`) to a 256-bit
/// content-address constant. In a `(Ref T)` position it coerces to the
/// typed reference (the same 256 bits tagged with T); in a 256-bit
/// `Array[Bit]` position (a B256 hash field) it is typed directly as that
/// bit array — the bits are identical, only the static type tag differs.
/// Otherwise it has the opaque reference type `Ref(Opaque)`.
pub fn compileCidLiteral(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, cid: [32]u8, expected: ?myc.DynType) anyerror!Code {
    // A 256-bit Array[Bit] expected type (a B256 content-address field)
    // types the constant as that bit array rather than a Ref.
    if (expected) |e| {
        if (std.meta.activeTag(e) == .array) {
            const a = e.array;
            if (a.len == 256 and a.elem.type2.code == .BIT) {
                const arr_at = try anyTypeFor(io, wo, e);
                const result = Code{
                    .node = try gen.addConst(cid[0..], arr_at),
                    .bits = 256,
                    .ty = e,
                };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            }
        }
    }
    const ref_ty: myc.DynType = if (expected) |e| blk: {
        if (std.meta.activeTag(e) == .ref) break :blk e;
        break :blk try opaqueRefType(io, wo);
    } else try opaqueRefType(io, wo);
    const at = try anyTypeFor(io, wo, ref_ty);
    const result = Code{
        .node = try gen.addConst(cid[0..], at),
        .bits = myc.REF_BITS,
        .ty = ref_ty,
    };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// literalItems filters a literal's item nodes to the value-bearing ones:
/// Newline and Comment nodes are layout between elements (the parser keeps
/// them so an AST round-trips). `all` is the filter's owned buffer — free it
/// — and `kept` the surviving nodes.
const LiteralItems = struct {
    all: []ast_mod.Node,
    kept: []const ast_mod.Node,
};

fn literalItems(alloc: std.mem.Allocator, items: []const ast_mod.Node) !LiteralItems {
    const buf = try alloc.alloc(ast_mod.Node, items.len);
    errdefer alloc.free(buf);
    var n: usize = 0;
    for (items) |it| switch (it.tag) {
        .Newline, .Comment => {},
        else => {
            buf[n] = it;
            n += 1;
        },
    };
    return .{ .all = buf, .kept = buf[0..n] };
}

/// compileListLiteral compiles an array literal `[a, b, ...]` against an
/// expected Array[T, n] type: each element is compiled against T, the
/// element nodes are concatenated, and the bits are cast with the
/// array's type. Against an expected List[T] it instead posts the
/// concatenated element bits as one blob and casts a {ref, len} List — the
/// same lowering products use.
pub fn compileListLiteral(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, raw_items: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    // Newline and Comment nodes are layout between elements.
    const li = try literalItems(gen.alloc, raw_items);
    defer gen.alloc.free(li.all);
    const items = li.kept;
    if (items.len > MaxParams) return error.TooManyParameters;
    // With no expected type, an array literal takes its natural type: a List
    // whose element type is the elements' common natural type.
    const exp = expected orelse return compileNaturalList(io, wo, gen, scope, diags, node, items);
    switch (exp) {
        .array => |arr| {
            if (items.len != arr.len) return error.CannotInfer;
            // Elements are compiled against the array's element type so
            // their widths match the layout (e.g. Bits in Array[Bit, n]).
            _ = try wo.post(io, 0, &.{}); // Bit's empty descriptor blob
            var elem_ht = myc.ManagedType.init(io, gen.alloc, gen.ro, arr.elem) catch return error.CannotInfer;
            defer elem_ht.deinit();
            var bits: ?myc.Builder.Node = if (items.len == 0) try gen.imm(io, wo, 0, 0) else null;
            if (items.len > 0) {
                const e0 = try compileAST(io, wo, gen, scope, diags, items[0], elem_ht.x);
                bits = try wrapCellAsUnit(io, wo, gen, e0.node, elem_ht.x);
            }
            for (1..items.len) |i| {
                const e = try compileAST(io, wo, gen, scope, diags, items[i], elem_ht.x);
                const e_unit = try wrapCellAsUnit(io, wo, gen, e.node, elem_ht.x);
                bits = try gen.pb.concat(bits.?, e_unit);
            }
            const arr_at = try anyTypeFor(io, wo, exp);
            const type_node = try gen.typeNode(io, wo, arr_at);
            const cast = try gen.pb.cast(type_node, bits.?);
            return conform(io, wo, gen, scope, diags, .{ .node = cast, .ty = exp }, expected, node);
        },
        .list => |l| {
            _ = try wo.post(io, 0, &.{}); // Bit's empty descriptor blob
            var elem_ht = myc.ManagedType.init(io, gen.alloc, gen.ro, l.elem) catch return error.CannotInfer;
            defer elem_ht.deinit();
            var bits: ?myc.Builder.Node = null;
            for (0..items.len) |i| {
                // compileArgSoft leaves non-literal elements (symbols, calls)
                // at their natural type; enforce the declared element type
                // before packing so a same-width but different type (e.g. a
                // Proc where a String is expected) is rejected instead of
                // silently bit-retyped into a corrupt value.
                const elem_code = try compileArgSoft(io, wo, gen, scope, diags, items[i], elem_ht.x);
                const checked = try conform(io, wo, gen, scope, diags, elem_code, elem_ht.x, items[i]);
                var elem_node = checked.node;
                if (concatCellNeedsWrap(elem_ht.x)) {
                    elem_node = try wrapCellAsUnit(io, wo, gen, elem_node, elem_ht.x);
                }
                bits = if (bits) |b| try gen.pb.concat(b, elem_node) else elem_node;
            }
            if (items.len == 0) bits = try gen.imm(io, wo, 0, 0);
            const cast = try gen.buildListValue(io, wo, bits.?, items.len, l.elem);
            return conform(io, wo, gen, scope, diags, .{ .node = cast, .ty = exp }, expected, node);
        },
        else => return error.CannotInfer,
    }
}

/// compileNaturalList lowers an array literal that has no expected type: it
/// is a List whose element type is the elements' common natural type. Every
/// element must have a statically-known natural type and all elements must
/// agree; an empty array has no natural type (its element type can only come
/// from context).
fn compileNaturalList(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, items: []const ast_mod.Node) anyerror!Code {
    _ = node;
    if (items.len == 0) return error.CannotInfer;
    var codes: [MaxFields]Code = undefined;
    var fields: [MaxFields]myc.AnyType = undefined;
    for (items, 0..) |item, i| {
        const c = try compileAST(io, wo, gen, scope, diags, item, null);
        const ty = c.ty orelse return error.CannotInfer;
        fields[i] = try anyTypeFor(io, wo, ty);
        if (i > 0 and !anyTypesEqual(fields[i], fields[0])) return error.CannotInfer;
        codes[i] = c;
    }
    const elem_at = fields[0];
    _ = try wo.post(io, 0, &.{}); // Bit's empty descriptor blob
    var elem_ht = myc.ManagedType.init(io, gen.alloc, gen.ro, elem_at) catch return error.CannotInfer;
    defer elem_ht.deinit();
    var bits: ?myc.Builder.Node = null;
    for (codes[0..items.len]) |c| {
        const elem_node = try wrapCellAsUnit(io, wo, gen, c.node, elem_ht.x);
        bits = if (bits) |b| try gen.pb.concat(b, elem_node) else elem_node;
    }
    const cast = try gen.buildListValue(io, wo, bits.?, items.len, elem_at);
    return .{ .node = cast, .ty = .{ .list = .{ .elem = elem_at } } };
}

/// anyTypesEqual reports whether two type descriptors name the same type:
/// both the Type2 tag and the descriptor blob must match. Unlike typesMatch
/// (the compiler's coarse static model), this is the exact equality a value's
/// AnyValue descriptor is checked with.
fn anyTypesEqual(a: myc.AnyType, b: myc.AnyType) bool {
    return a.type2 == b.type2 and a.ref.cid == b.ref.cid;
}

/// concatCellNeedsWrap reports whether a cell whose declared type is `declared`
/// must be CASTed into a unit Product[T] before being CONCAT'd into a
/// composite. CONCAT is a strict bit-join of statically-known cells; an
/// erased cell (an AnyValue, an opaque) has no statically-known layout the
/// analyzer certifies, so it is wrapped (size unchanged — a one-field
/// product is exactly the cell's own size) and the enclosing product's
/// CAST re-types the packed bits.
fn concatCellNeedsWrap(declared: myc.DynType) bool {
    // CONCAT operates on products (flattening) and same-element arrays
    // (widening) only, so packing operands are always CASTed into unit
    // products first; a unit Product[T] flattens back into its field,
    // preserving the operand's bits and identity.
    _ = declared;
    return true;
}

/// wrapCellAsUnit CASTs a value into a unit Product[declared], making it a
/// strict CONCAT cell. The wrapper is flattened away by the enclosing
/// product's CAST.
pub fn wrapCellAsUnit(io: std.Io, wo: stores.WO, gen: *Gen, node: myc.Builder.Node, declared: myc.DynType) anyerror!myc.Builder.Node {
    const unit_at = try anyTypeFor(io, wo, .{ .product = &.{try anyTypeFor(io, wo, declared)} });
    const exemplar = try gen.typeNode(io, wo, unit_at);
    return gen.pb.cast(exemplar, node);
}

/// isAnyFamily reports whether `ty` is one of the erased cells that carry
/// their real type at runtime (AnyValue/AnyType/opaque).
fn isAnyFamily(ty: myc.DynType) bool {
    return switch (ty) {
        .any_value, .any_type, .opaque_ => true,
        else => false,
    };
}

/// wrapCellAsUnitTyped packs `code` into a unit Product[declared], like
/// wrapCellAsUnit, but first coerces a dynamically-typed operand into
/// `declared` with UNWRAP. That covers an erased AnyValue/AnyType cell used
/// where a concrete type is expected, and a binding whose declared type did
/// not resolve (the caller treats it as an AnyValue cell, see `Code.erased`).
/// CASTing the erased cell directly would pack its {ref, type, ...} layout at
/// the declared width and fail the analyzer's size check.
fn coerceCellTyped(io: std.Io, wo: stores.WO, gen: *Gen, code: Code, declared: myc.DynType) anyerror!myc.Builder.Node {
    var n = code.node;
    const erased_got = if (code.ty) |g| isAnyFamily(g) else code.erased;
    if (erased_got and !isAnyFamily(declared)) {
        const at = try anyTypeFor(io, wo, declared);
        const exemplar = try gen.typeNode(io, wo, at);
        n = try gen.pb.unwrap(exemplar, n);
    }
    return n;
}

fn wrapCellAsUnitTyped(io: std.Io, wo: stores.WO, gen: *Gen, code: Code, declared: myc.DynType) anyerror!myc.Builder.Node {
    return wrapCellAsUnit(io, wo, gen, try coerceCellTyped(io, wo, gen, code, declared), declared);
}

/// sequenceStatements makes `result` depend on every statement in `stmts`,
/// so the program evaluates the statements in source order before producing
/// the result. The VM lowers only the nodes reachable from the program's
/// last node, so a statement nothing reads would otherwise be dead code
/// (dropping the effects of a mid-body `#check` or of a discarded `_ =`
/// binding, for example). Each statement and the result are wrapped as unit
/// products, concatenated left to right, and the result is field-extracted
/// from the end: the whole chain evaluates in order and yields exactly the
/// result. Statements whose type is not statically known are skipped; the
/// result's type must be known.
fn sequenceStatements(io: std.Io, wo: stores.WO, gen: *Gen, stmts: []const Code, result: Code) anyerror!Code {
    const result_ty = result.ty orelse return result;
    var acc: ?myc.Builder.Node = null;
    var result_index: usize = 0;
    for (stmts) |s| {
        const ty = s.ty orelse continue;
        const unit = try wrapCellAsUnit(io, wo, gen, s.node, ty);
        acc = if (acc) |a| try gen.pb.concat(a, unit) else unit;
        result_index += 1;
    }
    const runit = try wrapCellAsUnit(io, wo, gen, result.node, result_ty);
    acc = if (acc) |a| try gen.pb.concat(a, runit) else runit;
    const root = try gen.pb.field(acc.?, try gen.pb.indexConst(@intCast(result_index)));
    return .{ .node = root, .bits = result.bits, .ty = result_ty };
}

/// anyValueCell lowers a concrete value into a real AnyValue cell: POST the
/// value bytes, then MAKE_ANYVALUE from the value's Ref, a Ref to the value's
/// type descriptor, and that descriptor's Type2 code. Returns the cell (typed
/// AnyValue). There is no implicit conversion to AnyValue: a value used where
/// AnyValue is expected must be erased into this cell.
pub fn anyValueCell(io: std.Io, wo: stores.WO, gen: *Gen, code: Code) anyerror!myc.Builder.Node {
    const at = try anyTypeFor(io, wo, code.ty.?);
    const ref_v = try gen.pb.postRef(code.node);
    const at_buf = tightBytes(myc.AnyType, &at);
    const box = try gen.addConst(at_buf, try anyTypeFor(io, wo, .{ .any_type = .{} }));
    return gen.pb.makeAnyValue(ref_v, box);
}

/// eraseToAnyValue is anyValueCell wrapped in a unit Product[AnyValue], so it
/// is a strict CONCAT operand. A value passed into an AnyValue-typed parameter
/// slot is erased this way so the caller's input packing keeps the declared
/// 544-bit width and the callee's AnyValue binding reads a true cell.
pub fn eraseToAnyValue(io: std.Io, wo: stores.WO, gen: *Gen, code: Code) anyerror!myc.Builder.Node {
    const cell = try anyValueCell(io, wo, gen, code);
    return wrapCellAsUnit(io, wo, gen, cell, .{ .any_value = .{} });
}

/// wrapAnyValue builds a Proc[AnyValue, AnyValue] adapter around the Proc
/// value `inner`: it unwraps the input cell as `in_at` (the cell's own
/// descriptor, which may differ from the symbol's declared input when the
/// program ignores its input), applies the inner program compiled under
/// (in_at, out), and erases the result back into an AnyValue cell. `out` is
/// the inner Proc's declared output. This is the valid
/// Proc[myc.AnyValue, myc.AnyValue] doApply can run; no VM-side dynamic
/// typing is involved, the runtime types are baked into the adapter.
///
/// Only the constant/exemplar helpers are used, so the AST-context fields of
/// the Gen are never touched.
pub fn wrapAnyValue(ro: stores.RO, io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, inner: myc.AnyValue, in_at: myc.AnyType) anyerror!myc.AnyProg {
    // The adapter's Gen state (constants and the type slices it resolves) is
    // transient: the returned program references only the posted store, so an
    // arena releases all of it when the call returns.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var mt = try myc.ManagedType.init(io, a, ro, inner._type);
    defer mt.deinit();
    const proc_ty = switch (mt.x) {
        .proc => |p| p,
        else => return error.NotAProc,
    };
    const out_at = proc_ty.out;

    const pb = try a.create(myc.Builder);
    defer a.destroy(pb);
    pb.* = myc.Builder.init(a);
    defer pb.deinit();
    var gen = Gen.init(a, pb, undefined, undefined, undefined, undefined, undefined, undefined, undefined, ro, undefined);
    defer gen.deinit();

    // in = UNWRAP(T_in, input). The cell's descriptor is T_in, so the check
    // cannot fail.
    const input_node = try pb.input();
    const in_exemplar = try gen.typeNode(io, wo, in_at);
    const val_in = try pb.unwrap(in_exemplar, input_node);

    // The inner Proc value as a data constant: its value bytes are the
    // AnyProg, typed by Proc[T_in, out] so the analyzer accepts the apply.
    var buf: [myc.ANY_PROG_BITS / 8]u8 = undefined;
    const got = try ro.get(io, inner.ref.cid, &buf);
    if (got != buf.len) return error.ShortRead;
    const proc_at = try anyTypeFor(io, wo, .{ .proc = .{ .in = in_at, .out = out_at } });
    const inner_node = try gen.addConst(&buf, proc_at);

    // result = anyValue(APPLY(inner, in)).
    const out_val = try pb.apply(inner_node, val_in);
    const out_ty = try gen.loadDynType(io, wo, out_at);
    _ = try anyValueCell(io, wo, &gen, .{ .node = out_val, .ty = out_ty });

    // finalData only needs the zctx when there are no constants; the adapter
    // always records at least the input exemplar.
    const data = try gen.finalData(undefined, io, wo);
    pb.setData(data);
    return pb.flush(io, wo);
}

/// compileProductLiteral compiles a positional `{a, b}` literal against an
/// expected product type.
pub fn compileProductLiteral(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, raw_items: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    // Newline and Comment nodes are layout between elements.
    const li = try literalItems(gen.alloc, raw_items);
    defer gen.alloc.free(li.all);
    const items = li.kept;
    // The empty product is the zero-width Unit value; it needs no expected
    // type to lower.
    if (items.len == 0) {
        const unit: Code = .{ .node = try gen.imm(io, wo, 0, 0), .bits = 0, .ty = .{ .product = &.{} } };
        return conform(io, wo, gen, scope, diags, unit, expected, node);
    }
    const exp = expected orelse return compileNaturalProduct(io, wo, gen, scope, diags, node, items);
    const fields = switch (exp) {
        .product => |fs| fs,
        else => return error.CannotInfer,
    };
    return compileProductVals(io, wo, gen, scope, diags, node, fields, items, expected);
}

/// compileNaturalProduct lowers a tuple literal that has no expected type: a
/// Product whose fields are the elements' natural types. Every element must
/// have a statically-known natural type.
fn compileNaturalProduct(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, items: []const ast_mod.Node) anyerror!Code {
    _ = node;
    var field_at: [MaxFields]myc.AnyType = undefined;
    var codes: [MaxFields]Code = undefined;
    for (items, 0..) |item, i| {
        const c = try compileAST(io, wo, gen, scope, diags, item, null);
        const ty = c.ty orelse return error.CannotInfer;
        field_at[i] = try anyTypeFor(io, wo, ty);
        codes[i] = c;
    }
    const fields = try dupAnyTypeSlice(gen.alloc, field_at[0..items.len]);
    var bits: ?myc.Builder.Node = null;
    for (codes[0..items.len], fields) |c, at| {
        const ft = try gen.loadDynType(io, wo, at);
        const field_node = try wrapCellAsUnit(io, wo, gen, c.node, ft);
        bits = if (bits) |b| try gen.pb.concat(b, field_node) else field_node;
    }
    const prod_at = try structAnyType(gen.alloc, io, wo, .product, fields);
    const type_node = try gen.typeNode(io, wo, prod_at);
    const cast = try gen.pb.cast(type_node, bits.?);
    return .{ .node = cast, .ty = .{ .product = fields } };
}

/// compileColonPair compiles a `left: right` pair. Its natural type is the
/// two-field Product of the sides. Against an expected Product of arity 2
/// the sides are compiled against its fields; against an expected Sum the
/// pair is a sum literal (`index: payload`) when the left side is a plain
/// numeral. Structs and TaggedUnions hold their fields in bodies, so a pair
/// against those types is a CannotInfer.
pub fn compileColonPair(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, pair: ast_mod.ColonPair, expected: ?myc.DynType) anyerror!Code {
    const pair_nodes = [2]ast_mod.Node{ pair[0], pair[1] };
    if (expected) |exp| switch (exp) {
        .sum => |fields| return compileSumLiteral(io, wo, gen, scope, diags, node, pair, fields, expected),
        .product => |fields| return compileProductVals(io, wo, gen, scope, diags, node, fields, &pair_nodes, expected),
        else => return error.CannotInfer,
    };
    return compileNaturalProduct(io, wo, gen, scope, diags, node, &pair_nodes);
}

/// structLayoutFromMark rebuilds a Struct/Union layout from a Distinct's
/// base (the field/case types in declaration order) and its myccanon
/// TypeInfo mark. Returns null when the mark is not a TypeInfo or its size
/// disagrees with the base. The layout's field slice is page-allocated and
/// owned by the caller.
fn structLayoutFromMark(io: std.Io, wo: stores.WO, gen: *Gen, dt: myc.DistinctType, base_fields: []align(1) const myc.AnyType, comptime Layout: type) !?Layout {
    const info = myccanon.getTypeInfo(io, gen.alloc, gen.ro, dt) catch |e| switch (e) {
        error.WrongTypeForTypeInfo => return null,
        else => return e,
    };
    defer myccanon.freeTypeInfo(gen.alloc, info);
    if (info.fields.len != base_fields.len) return null;
    const fields = try gen.alloc.alloc(StructLayoutField, info.fields.len);
    errdefer gen.alloc.free(fields);
    for (info.fields) |e| {
        if (e.index >= base_fields.len) return null;
        fields[e.index] = .{
            .name = try gen.alloc.dupe(u8, e.name),
            .ty = try gen.loadDynType(io, wo, base_fields[e.index]),
        };
    }
    return .{ .fields = fields };
}

/// compileProductVals builds a Product value from `fields` types and `exprs`
/// field values: concat the fields, then cast with the product type. Each
/// field expression is compiled with its declared field type as the
/// preferred type, widening literals to match.
pub fn compileProductVals(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, fields: []align(1) const myc.AnyType, exprs: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    if (exprs.len != fields.len) return error.CannotInfer;
    // The empty product is the zero-width Unit value.
    if (exprs.len == 0) {
        return conform(io, wo, gen, scope, diags, .{ .node = try gen.imm(io, wo, 0, 0), .bits = 0, .ty = .{ .product = fields } }, expected, node);
    }
    var field_bits: ?myc.Builder.Node = null;
    for (0..exprs.len) |i| {
        const field_ty = try gen.loadDynType(io, wo, fields[i]);
        // As in compileListLiteral, enforce each field's declared type so a
        // same-width but different type cannot be silently bit-retyped.
        const field_code = try compileArgSoft(io, wo, gen, scope, diags, exprs[i], field_ty);
        const checked = try conform(io, wo, gen, scope, diags, field_code, field_ty, exprs[i]);
        var field_node = checked.node;
        if (concatCellNeedsWrap(field_ty)) {
            field_node = try wrapCellAsUnit(io, wo, gen, field_node, field_ty);
        }
        field_bits = if (field_bits) |b| try gen.pb.concat(b, field_node) else field_node;
    }
    const prod_type = try structAnyType(gen.alloc, io, wo, .product, fields);
    const type_node = try gen.typeNode(io, wo, prod_type);
    const cast = try gen.pb.cast(type_node, field_bits.?);
    return conform(io, wo, gen, scope, diags, .{ .node = cast, .ty = .{ .product = fields } }, expected, node);
}

/// compileModify compiles `(#modify value {.field = override, ...})`: the
/// initial value must be a #Struct, and the namespace's exported fields are
/// replaced. The value is cast to its base Product, each override is compiled
/// against the field's declared type and applied with SET_FIELD, and the
/// result is cast back to the Struct's Distinct type. The namespace's locals
/// are ordinary temporaries the override expressions may use.
pub fn compileModify(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    if (children.len != 3) return error.ModifyArity;
    const initial = try compileAST(io, wo, gen, scope, diags, children[1], expected);
    const init_ty = initial.ty orelse return error.ModifyNonStruct;
    const view = try shapeView(io, wo, gen, init_ty);
    const dt = view.distinct orelse return error.ModifyNonStruct;
    if (!try myccanon.isStruct(dt)) return error.ModifyNonStruct;
    const base_fields = switch (view.ty) {
        .product => |fs| fs,
        else => return error.ModifyNonStruct,
    };

    const body = switch (gen.ab.tree().asUnion(children[2])) {
        .Spore => |b| b,
        else => return error.ModifyExpectedBody,
    };

    const Override = struct { index: u32, value: ast_mod.Node };
    var overrides: std.ArrayList(Override) = .empty;
    defer overrides.deinit(gen.alloc);
    var locals: std.ArrayList(ast_mod.Bind) = .empty;
    defer locals.deinit(gen.alloc);
    const filled = try gen.alloc.alloc(bool, base_fields.len);
    defer gen.alloc.free(filled);
    @memset(filled, false);

    var it = astx.ElementIterator{ .tree = gen.ab.tree(), .spore = body };
    while (it.next()) |elem| switch (elem) {
        .bind => |b| {
            switch (classifyLabel(gen.ab.tree(), b.label)) {
                .discard, .local => try locals.append(gen.alloc, b),
                .qualifier_error => return error.ExportQualifier,
                .@"export" => {
                    const nm = gen.ab.tree().labelName(b.label);
                    if (std.mem.eql(u8, nm, "_")) return error.ExportQualifier;
                    const si = try resolveMemberIndex(io, gen, dt, nm, error.ModifyUnknownField);
                    if (si >= base_fields.len) return error.ModifyUnknownField;
                    if (filled[si]) return error.ModifyDuplicateField;
                    filled[si] = true;
                    try overrides.append(gen.alloc, .{ .index = si, .value = b.value });
                },
            }
        },
        .loose => |n| if (!ast_mod.isLayout(n)) return error.StructBodyStatement,
    };

    var body_scope = Scope.init(gen.alloc, scope);
    defer body_scope.deinit();
    var stmts: std.ArrayList(Code) = .empty;
    defer stmts.deinit(gen.alloc);
    for (locals.items) |b| switch (classifyLabel(gen.ab.tree(), b.label)) {
        .discard => {
            const res = compileAST(io, wo, gen, &body_scope, diags, b.value, null) catch |e| {
                try recordNodeErr(diags, gen, e, b.value);
                return error.CompileFailed;
            };
            try stmts.append(gen.alloc, res);
        },
        else => {
            const res = compileAST(io, wo, gen, &body_scope, diags, b.value, null) catch |e| {
                try recordNodeErr(diags, gen, e, b.value);
                return error.CompileFailed;
            };
            const tree = gen.ab.tree();
            const sp = tree.diagBindSpan(b.label, b.value);
            try body_scope.put(tree.labelName(b.label), res, true, sp[0], sp[1]);
        },
    };

    const base_exemplar = try gen.typeNode(io, wo, dt.base);
    var prod = try gen.pb.cast(base_exemplar, initial.node);
    for (overrides.items) |ov| {
        const field_at = base_fields[ov.index];
        const field_ty = try gen.loadDynTypeCtx(io, wo, field_at, view.binder);
        const value = compileAST(io, wo, gen, &body_scope, diags, ov.value, field_ty) catch |e| {
            try recordNodeErr(diags, gen, e, ov.value);
            return error.CompileFailed;
        };
        prod = try gen.pb.setField(prod, try gen.pb.indexConst(ov.index), value.node);
    }
    try reportUnusedLocals(&body_scope, diags, gen.alloc);
    const init_at = try anyTypeFor(io, wo, init_ty);
    const type_node = try gen.typeNode(io, wo, init_at);
    const cast = try gen.pb.cast(type_node, prod);
    var result: Code = .{ .node = cast, .bits = initial.bits, .ty = init_ty };
    if (stmts.items.len > 0) result = try sequenceStatements(io, wo, gen, stmts.items, result);
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// compileStructLiteral compiles a Struct typed value: `((#Struct
/// {.a = T, ...}) {.a = value, ...})`. The value is a Body whose exported
/// symbols name the fields, matched order-independently against the struct's
/// layout; each export's value is compiled against its field's declared
/// type. The body's locals are ordinary temporaries the exports may use.
/// The fields are concat'd in declaration order and cast with the
/// Distinct descriptor whose mark records the name->index mapping.
pub fn compileStructLiteral(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, value: ast_mod.Node, layout: StructLayout, expected: ?myc.DynType, top: bool) anyerror!Code {
    const body = switch (gen.ab.tree().asUnion(value)) {
        .Spore => |b| b,
        else => return error.StructExpectedBody,
    };
    if (layout.fields.len > MaxFields) return error.StructTooManyFields;
    // A struct must have at least one field to lower a literal.
    if (layout.fields.len == 0) return error.StructArityMismatch;

    // Match each field name to its index in the layout, order-independently.
    // The body's locals are collected in source order; each field's value
    // AST is compiled below, in declaration order, against the body scope.
    var slots: [MaxFields]ast_mod.Node = undefined;
    var filled: [MaxFields]bool = undefined;
    @memset(&filled, false);
    var locals: std.ArrayList(ast_mod.Bind) = .empty;
    defer locals.deinit(gen.alloc);

    var it = astx.ElementIterator{ .tree = gen.ab.tree(), .spore = body };
    while (it.next()) |elem| switch (elem) {
        .bind => |b| {
            switch (classifyLabel(gen.ab.tree(), b.label)) {
                .discard => try locals.append(gen.alloc, b),
                .qualifier_error => return error.ExportQualifier,
                .local => try locals.append(gen.alloc, b),
                .@"export" => {
                    const nm = gen.ab.tree().labelName(b.label);
                    if (std.mem.eql(u8, nm, "_")) return error.ExportQualifier;
                    var idx: ?usize = null;
                    for (layout.fields, 0..) |f, k| {
                        if (std.mem.eql(u8, nm, f.name)) idx = k;
                    }
                    const k = idx orelse return error.StructUnknownField;
                    if (filled[k]) return error.StructDuplicateField;
                    slots[k] = b.value;
                    filled[k] = true;
                },
            }
        },
        .loose => |node| if (!ast_mod.isLayout(node)) return error.StructBodyStatement,
    };
    for (filled[0..layout.fields.len]) |f| {
        if (!f) return error.StructMissingField;
    }

    var body_scope = Scope.init(gen.alloc, scope);
    defer body_scope.deinit();

    // The body's locals are ordinary temporaries: exported field values may
    // read them. A failed local is recorded and skips the literal (its
    // export slots may depend on it). A discarded (`_`) local is unread, so
    // its Code is kept in `stmts` and sequenced with the literal result;
    // otherwise the VM would drop its effects as dead code.
    var stmts: std.ArrayList(Code) = .empty;
    defer stmts.deinit(gen.alloc);
    for (locals.items) |b| switch (classifyLabel(gen.ab.tree(), b.label)) {
        .discard => {
            const res = compileAST(io, wo, gen, &body_scope, diags, b.value, null) catch |e| {
                try recordNodeErr(diags, gen, e, b.value);
                return error.CompileFailed;
            };
            try stmts.append(gen.alloc, res);
        },
        else => {
            // At the top of a script program, a local already lowered into
            // the values index is not re-bound: its references resolve
            // through the index, so re-binding would leave the runtime
            // copy unread and fail the unused-local check.
            if (top and gen.values.get(gen.ab.tree().labelName(b.label)) != null) continue;
            const res = compileAST(io, wo, gen, &body_scope, diags, b.value, null) catch |e| {
                try recordNodeErr(diags, gen, e, b.value);
                return error.CompileFailed;
            };
            const tree = gen.ab.tree();
            const sp = tree.diagBindSpan(b.label, b.value);
            try body_scope.put(tree.labelName(b.label), res, true, sp[0], sp[1]);
        },
    };

    var bits: ?myc.Builder.Node = null;
    for (0..layout.fields.len) |k| {
        const field_ty = layout.fields[k].ty;
        var node = (compileAST(io, wo, gen, &body_scope, diags, slots[k], field_ty) catch |e| {
            try recordNodeErr(diags, gen, e, slots[k]);
            return error.CompileFailed;
        }).node;
        if (concatCellNeedsWrap(field_ty)) {
            node = try wrapCellAsUnit(io, wo, gen, node, field_ty);
        }
        bits = if (bits) |b| try gen.pb.concat(b, node) else node;
    }

    const built = try buildStructType(gen.alloc, io, wo, layout);
    const type_node = try gen.typeNode(io, wo, built.at);
    const cast = try gen.pb.cast(type_node, bits.?);
    try reportUnusedLocals(&body_scope, diags, gen.alloc);
    var result: Code = .{ .node = cast, .ty = .{ .distinct = built.d } };
    if (stmts.items.len > 0) result = try sequenceStatements(io, wo, gen, stmts.items, result);
    return conform(io, wo, gen, scope, diags, result, expected, value);
}

/// compileUnionLiteral compiles a TaggedUnion typed value: `((#TaggedUnion
/// {.a = T, ...}) {.case = value})`. The value is a Body with
/// exactly one export naming the active case; the payload is compiled
/// against that case's declared type (the body's locals may feed it). The
/// sum is assembled as [payload zero-padded to the widest case][tag] and
/// cast with the Distinct descriptor. Cases whose type has no
/// statically-known width (and thus no static alignment) are rejected,
/// since struct/union alignment is out of scope for now.
pub fn compileUnionLiteral(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, value: ast_mod.Node, layout: UnionLayout, expected: ?myc.DynType, top: bool) anyerror!Code {
    const body = switch (gen.ab.tree().asUnion(value)) {
        .Spore => |b| b,
        else => return error.UnionExpectedBody,
    };
    if (layout.fields.len > MaxFields) return error.UnionTooManyCases;

    // The single export names the active case; the body's locals are
    // collected in source order. A bare expression has no case to fill.
    var sel: ?usize = null;
    var n_exports: usize = 0;
    var case_value: ?ast_mod.Node = null;
    var locals: std.ArrayList(ast_mod.Bind) = .empty;
    defer locals.deinit(gen.alloc);

    var it = astx.ElementIterator{ .tree = gen.ab.tree(), .spore = body };
    while (it.next()) |elem| switch (elem) {
        .bind => |b| {
            switch (classifyLabel(gen.ab.tree(), b.label)) {
                .discard => try locals.append(gen.alloc, b),
                .qualifier_error => return error.ExportQualifier,
                .local => try locals.append(gen.alloc, b),
                .@"export" => {
                    const nm = gen.ab.tree().labelName(b.label);
                    if (std.mem.eql(u8, nm, "_")) return error.ExportQualifier;
                    n_exports += 1;
                    var matched = false;
                    for (layout.fields, 0..) |f, k| {
                        if (std.mem.eql(u8, nm, f.name)) {
                            sel = k;
                            matched = true;
                        }
                    }
                    if (!matched) return error.UnionUnknownCase;
                    case_value = b.value;
                },
            }
        },
        .loose => |node| if (!ast_mod.isLayout(node)) return error.StructBodyStatement,
    };
    if (n_exports != 1) return error.UnionNotSingleCase;
    const sel_u = sel orelse return error.UnionUnknownCase;

    // Lay out the sum from the cases' runtime widths. atSize resolves nested
    // Products, Distincts (Structs/TaggedUnions), Ports, Lists, &c, so a
    // TaggedUnion case may carry any value type.
    var max_bits: usize = 0;
    for (layout.fields) |f| {
        const w = try gen.atSize(io, try anyTypeFor(io, wo, f.ty));
        max_bits = @max(max_bits, w);
    }

    // Compile the payload against its declared case type. A zero-width case
    // (Unit) contributes no payload bits and its value is not compiled.
    var body_scope = Scope.init(gen.alloc, scope);
    defer body_scope.deinit();

    // The body's locals are ordinary temporaries the case export may read.
    // A failed local is recorded and fails the literal. A discarded (`_`)
    // local is unread: its Code is kept in `stmts` and sequenced with the
    // literal result so its effects survive.
    var stmts: std.ArrayList(Code) = .empty;
    defer stmts.deinit(gen.alloc);
    for (locals.items) |b| switch (classifyLabel(gen.ab.tree(), b.label)) {
        .discard => {
            const res = compileAST(io, wo, gen, &body_scope, diags, b.value, null) catch |e| {
                try recordNodeErr(diags, gen, e, b.value);
                return error.CompileFailed;
            };
            try stmts.append(gen.alloc, res);
        },
        else => {
            // At the top of a script program, a local already lowered into
            // the values index is not re-bound: its references resolve
            // through the index, so re-binding would leave the runtime
            // copy unread and fail the unused-local check.
            if (top and gen.values.get(gen.ab.tree().labelName(b.label)) != null) continue;
            const res = compileAST(io, wo, gen, &body_scope, diags, b.value, null) catch |e| {
                try recordNodeErr(diags, gen, e, b.value);
                return error.CompileFailed;
            };
            const tree = gen.ab.tree();
            const sp = tree.diagBindSpan(b.label, b.value);
            try body_scope.put(tree.labelName(b.label), res, true, sp[0], sp[1]);
        },
    };

    const case_at = try anyTypeFor(io, wo, layout.fields[sel_u].ty);
    const w = try gen.atSize(io, case_at);
    if (w > max_bits) return error.UnionWidthUnknown;
    const payload = if (w > 0)
        (compileAST(io, wo, gen, &body_scope, diags, case_value.?, layout.fields[sel_u].ty) catch |e| {
            try recordNodeErr(diags, gen, e, case_value.?);
            return error.CompileFailed;
        }).node
    else
        try gen.imm(io, wo, 0, 0);
    try reportUnusedLocals(&body_scope, diags, gen.alloc);

    // MAKE_SUM assembles the sum's payload+tag; the result is typed as the
    // union's base Sum, then cast into the Distinct so the value carries
    // the union's descriptor.
    const built = try buildUnionType(gen.alloc, io, wo, layout);
    const sum_exemplar = try gen.typeNode(io, wo, built.d.base);
    const sum_node = try gen.pb.makeSum(sum_exemplar, try gen.pb.indexConst(@intCast(sel_u)), payload);
    const type_node = try gen.typeNode(io, wo, built.at);
    const cast = try gen.pb.cast(type_node, sum_node);
    var result: Code = .{ .node = cast, .ty = .{ .distinct = built.d } };
    if (stmts.items.len > 0) result = try sequenceStatements(io, wo, gen, stmts.items, result);
    return conform(io, wo, gen, scope, diags, result, expected, value);
}

/// compileSumLiteral compiles a bare Sum typed value written as a ColonPair
/// whose left side is the numeral case index: `((#Sum T0 T1 ...) 0: value)`.
/// It lowers to a single MAKE_SUM: the sum's descriptor is the (statically
/// known) type operand, the index is the case's B32 value, and the payload
/// is compiled against the case's declared type. A zero-width case (Unit)
/// contributes no payload.
pub fn compileSumLiteral(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, pair: ast_mod.ColonPair, fields: []align(1) const myc.AnyType, expected: ?myc.DynType) anyerror!Code {
    // The key is a plain numeral: digits and `_` separators only, no signs,
    // hex, or decimals.
    const sel: usize = switch (gen.ab.tree().asUnion(pair[0])) {
        .Number => |s| blk: {
            if (!astx.isNumeral(s)) return error.SumKeyNumeral;
            break :blk astx.parseInt(usize, s, 10) catch return error.SumKeyNumeral;
        },
        else => return error.SumKeyNumeral,
    };
    if (sel >= fields.len) return error.SumCaseOutOfRange;

    // Load the selected case's dynamic type to type the payload. A
    // zero-width case (Unit) contributes no payload bits.
    const ct = try gen.loadDynType(io, wo, fields[sel]);
    const w = try gen.atSize(io, fields[sel]);
    const payload = if (w > 0)
        (try compileAST(io, wo, gen, scope, diags, pair[1], ct)).node
    else
        try gen.imm(io, wo, 0, 0);

    const sum_at = try structAnyType(gen.alloc, io, wo, .sum, fields);
    const type_node = try gen.typeNode(io, wo, sum_at);
    const built = try gen.pb.makeSum(type_node, try gen.pb.indexConst(@intCast(sel)), payload);
    return conform(io, wo, gen, scope, diags, .{ .node = built, .ty = .{ .sum = fields } }, expected, node);
}

/// compileTypeApp recognizes and lowers a type application `(T expr)`: a type
/// expression T in head position applied to a single argument. T resolves to
/// a mycelium type and `expr` is compiled against it; a Struct or TaggedUnion
/// T compiles its argument as a name-keyed body literal (its fields), and a
/// bare Sum T as an index-keyed ColonPair (`0: payload`). Returns null when
/// the head is not a type (so the caller falls back to call/container
/// handling).
fn compileTypeApp(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!?Code {
    if (children.len != 2) return null;
    // A bare `#Product`/`#Sum` head is a zero-argument type constructor, not a
    // type applied to an argument; `(Product B8)` is the one-field product
    // type, so `((#Product B8) v)` is the application form.
    if (children[0].tag == .Prim) {
        switch (sc.primFromName(gen.ab.tree().asUnion(children[0]).Prim) orelse return null) {
            .Product, .Sum => return null,
            else => {},
        }
    }
    // A head that names a local binding is a value call, never a type.
    if (children[0].tag == .Symbol) {
        const s = gen.ab.tree().symbolText(children[0]) orelse return null;
        if (scope.get(s) != null) return null;
    }
    // A macro-headed type expression (e.g. `(Maybe AnyValue)`, where Maybe is
    // the preamble `(TaggedUnion {nothing: Unit, just: elem})` macro) expands
    // before layout/type resolution.
    const expanded: ?ast_mod.Node = try expandMacroCall(io, wo, gen, diags, children[0]);
    const type_expr = expanded orelse children[0];
    // The expansion above may have reallocated the Builder's node array, so
    // take the tree only after it.
    const tree = gen.ab.tree();
    const ty_opt = resolveType(gen.alloc, io, wo, gen.ro, gen.file_scope, gen.asts, tree, type_expr) catch |e| switch (e) {
        error.InvalidTypeExpr => null,
        else => return e,
    };
    const tree_ty: ?myc.DynType = if (ty_opt) |t| (if (t == .tree) t else null) else null;
    // A Struct type compiles its value as a name-keyed body literal.
    if (try resolveStructLayout(gen.alloc, io, wo, gen.ro, gen.file_scope, gen.asts, tree, type_expr)) |layout| {
        defer gen.alloc.free(layout.fields);
        var res = try compileStructLiteral(io, wo, gen, scope, diags, children[1], layout, if (tree_ty == null) expected else null, false);
        if (tree_ty) |tt| res = try wrapTreeCode(io, wo, gen, res, tt);
        if (tree_ty != null and expected != null and expected.? != .tree) return res;
        return try conform(io, wo, gen, scope, diags, res, if (tree_ty != null) null else expected, node);
    }
    // A TaggedUnion compiles its value as a single-case, name-keyed body.
    if (try resolveUnionLayout(gen.alloc, io, wo, gen.ro, gen.file_scope, gen.asts, tree, type_expr)) |layout| {
        defer gen.alloc.free(layout.fields);
        var res = try compileUnionLiteral(io, wo, gen, scope, diags, children[1], layout, if (tree_ty == null) expected else null, false);
        if (tree_ty) |tt| res = try wrapTreeCode(io, wo, gen, res, tt);
        if (tree_ty != null and expected != null and expected.? != .tree) return res;
        return try conform(io, wo, gen, scope, diags, res, if (tree_ty != null) null else expected, node);
    }
    const ty = ty_opt orelse return null;
    // A SmallString product applied to a String literal packs the bytes inline
    // at compile time: `(SmallString "want.pick")`. The literal's escapes are
    // decoded first, so the packed bytes are the string's value.
    if (ty.eql(try myccanon.MycSmallString.mtype())) {
        if (children[1].tag != .String) return error.UnsupportedExpr;
        const s = try tree.stringValue(gen.alloc, children[1]);
        defer gen.alloc.free(s);
        const small = myccanon.SmallString.init(s) catch return error.SmallStringTooLong;
        const result: Code = .{ .node = try gen.addConst(std.mem.asBytes(&small), try anyTypeFor(io, wo, ty)), .bits = 256, .ty = ty };
        return try conform(io, wo, gen, scope, diags, result, expected, node);
    }
    const result = try compileAST(io, wo, gen, scope, diags, children[1], ty);
    if (tree_ty != null) {
        if (expected != null and expected.? != .tree) {
            if (expected) |ex| {
                const node_ty = treeNodeType(io, wo, gen, tree_ty.?) catch return error.CannotInfer;
                if (typesMatch(node_ty, ex)) return result;
            }
        }
        return try conform(io, wo, gen, scope, diags, result, if (expected != null and expected.? == .tree) expected else null, node);
    }
    return try conform(io, wo, gen, scope, diags, result, expected, node);
}

/// compileSExpr lowers an SExpr: a primitive form at the head (`match`,
/// `cond`, `condNot`, `concat`, `unite`, `xor`), or a function application. Primitives are only handled at the head of an
/// SExpr; a primitive is never a symbol, so one in any other position is
/// rejected by compileAST. `expected` threads the desired mycelium type to
/// forms that can be checked against it.
pub fn compileSExpr(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    // Macro expansion appends to the Builder's node array, which invalidates
    // `children` (a slice into it). Keep an owned copy for the duration.
    const kids = try dupeNodes(gen.alloc, children);
    defer gen.alloc.free(kids);

    // A type expression in head position applied to one argument, `(T expr)`,
    // sets `expr`'s expected type to T (replacing the removed `#typed`).
    if (try compileTypeApp(io, wo, gen, scope, diags, node, kids, expected)) |code| return code;
    const prim = resolveHeadPrim(gen.ab.tree(), kids);
    if (prim) |p| {
        switch (p) {
            // match: (match <input> { value => <expr>, ... })
            .match => {
                if (kids.len != 3) return error.UnsupportedBody;
                return compileMatch(io, wo, gen, scope, diags, node, kids, expected);
            },
            // Primitive op forms: (cond gate x), (condNot gate x),
            // (concat a b), (unite a b), (xor a b). These lower to
            // mycelium instructions rather than to a call of some Proc.
            .cond => {
                if (kids.len != 3) return error.UnsupportedBody;
                const gate = try compileArgSoft(io, wo, gen, scope, diags, kids[1], try bitWidthTy(io, wo, 1));
                const x = try compileAST(io, wo, gen, scope, diags, kids[2], expected);
                return conform(io, wo, gen, scope, diags, .{ .node = try gen.pb.cond(gate.node, x.node), .bits = x.bits, .ty = x.ty }, expected, node);
            },
            .condNot => {
                if (kids.len != 3) return error.UnsupportedBody;
                const gate = try compileArgSoft(io, wo, gen, scope, diags, kids[1], try bitWidthTy(io, wo, 1));
                const x = try compileAST(io, wo, gen, scope, diags, kids[2], expected);
                return conform(io, wo, gen, scope, diags, .{ .node = try gen.pb.condNot(gate.node, x.node), .bits = x.bits, .ty = x.ty }, expected, node);
            },
            .concat => {
                if (kids.len != 3) return error.UnsupportedBody;
                const a = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                const b = try compileAST(io, wo, gen, scope, diags, kids[2], null);
                // Concatenating two values of the same List element type
                // (e.g. two Strings) lowers to a real list concat — the two
                // list cells packed into an Array[List[T], 2] and merged by
                // LIST_CONCAT — rather than a bit-wise Product merge, which
                // would nest the cells instead of flattening the bytes.
                if (listCatType(a.ty, b.ty)) |list_ty| {
                    // Pack the two list cells as a Product[String, String]
                    // (CONCAT operates on products), then cast that payload
                    // into the Array[List, 2] LIST_CONCAT consumes.
                    const a_unit = try wrapCellAsUnit(io, wo, gen, a.node, list_ty);
                    const b_unit = try wrapCellAsUnit(io, wo, gen, b.node, list_ty);
                    const packed_cells = try gen.pb.concat(a_unit, b_unit);
                    const list_at = try anyTypeFor(io, wo, list_ty);
                    const arr_at = try myc.AnyType.init(myc.ArrayType, io, wo, .{ .elem = list_at, .len = 2 });
                    const type_node = try gen.typeNode(io, wo, arr_at);
                    const cells = try gen.pb.cast(type_node, packed_cells);
                    const result: Code = .{ .node = try gen.pb.listConcat(cells), .ty = list_ty };
                    return conform(io, wo, gen, scope, diags, result, expected, node);
                }
                const bits = if (a.bits != null and b.bits != null) a.bits.? + b.bits.? else null;
                const ty = if (bits) |bw| try bitWidthTy(io, wo, bw) else null;
                const result: Code = .{ .node = try gen.pb.concat(a.node, b.node), .bits = bits, .ty = ty };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            .unite => {
                if (kids.len != 3) return error.UnsupportedBody;
                const a = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                const b = try compileAST(io, wo, gen, scope, diags, kids[2], null);
                // unite result type is the selected operand, so it is known
                // when both operands share a statically-known width/type.
                const bits = if (a.bits) |ab| if (b.bits) |bb| blk: {
                    if (ab != bb) break :blk null;
                    break :blk ab;
                } else null else null;
                const ty = if (a.ty) |t| if (b.ty) |u| blk: {
                    if (!typesMatch(t, u)) break :blk null;
                    break :blk t;
                } else null else null;
                const result: Code = .{ .node = try gen.pb.unite(a.node, b.node), .bits = bits, .ty = ty };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // xor(a, b): bitwise exclusive-or. The two operands must be bit
            // values of the same shape: two leaf Bits, or two bit strings of
            // equal width. A bit-string result broadcasts the xor over the
            // elements; a leaf result is the single-bit xor.
            .xor => {
                if (kids.len != 3) return error.UnsupportedBody;
                return compileXor(io, wo, gen, scope, diags, node, kids, expected);
            },
            // eq(a, b) => Bit: content equality of two runtime values. The
            // operands must have the same statically-known type.
            .eq => {
                if (kids.len != 3) return error.UnsupportedBody;
                const code = try compileComparison(io, wo, gen, scope, diags, kids[1], kids[2]);
                return conform(io, wo, gen, scope, diags, code, expected, node);
            },
            // check(expr) faults unless expr is a Bit equal to 1;
            // check(a, b) is check(eq(a, b)). The fault payload is a
            // compile-time String naming the check's location.
            .check => return compileCheck(io, wo, gen, scope, diags, node, kids, expected),
            // =>(data, f1, f2, ...) threads data through the procs.
            .pipe => return compilePipe(io, wo, gen, scope, diags, node, kids, expected),
            // add(a, b) => Array[Bit, 32]: modular 32-bit addition. Both
            // operands must be statically Array[Bit, 32]; an unknown or
            // differing width is a type error, and any other equal width is
            // unsupported for now. It lowers to an apply of the add32
            // accelerator Proc (a full-adder program) to concat(a, b).
            .add => {
                if (kids.len != 3) return error.UnsupportedBody;
                return compileAdd(io, wo, gen, scope, diags, node, kids, expected);
            },
            // loop(init, shouldRun, transition) runs a finite state machine
            // from init and evaluates to the final state T.
            .loop => return compileLoop(io, wo, gen, scope, diags, node, kids, expected),
            // modify(value, namespace) overrides #Struct fields with
            // SET_FIELD instructions.
            .modify => return compileModify(io, wo, gen, scope, diags, node, kids, expected),
            // map(container, fn) applies fn to every element of a known-size
            // Array (an inline loop scope) or a List (a recursive loop).
            .map => return compileMap(io, wo, gen, scope, diags, node, kids, expected),
            // filter(list, pred) keeps the elements of a List for which the
            // predicate Proc returns 1.
            .filter => return compileFilter(io, wo, gen, scope, diags, node, kids, expected),
            // flatten(container) concatenates an Array[Array[T, m], n] into an
            // Array[T, n*m] or a List[List[T]] into a List[T].
            .flatten => return compileFlatten(io, wo, gen, scope, diags, node, kids, expected),
            // zip(a, b, fn) applies fn to the element pairs of two
            // equal-length Arrays and collects the results into an Array.
            .zip => return compileZip(io, wo, gen, scope, diags, node, kids, expected),
            // listslot(list, idx) evaluates to the idx-th element of a List.
            .listslot => {
                if (kids.len != 3) return error.UnsupportedBody;
                const list = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                const idx = try compileAST(io, wo, gen, scope, diags, kids[2], try bitWidthTy(io, wo, 32));
                var result: Code = .{ .node = try gen.pb.listSlot(list.node, idx.node) };
                // A statically-known List yields a statically-known element.
                if (list.ty) |lt| {
                    if (lt == .list) {
                        const elem = try gen.loadDynType(io, wo, lt.list.elem);
                        result = .{ .node = result.node, .bits = dynTypeBits(elem), .ty = elem };
                    }
                }
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // list([a, b, ...]) builds a mycelium List from an array
            // literal. The element type is taken from the first element
            // (the elements must agree on a uniform type/layout).
            .list => {
                if (kids.len != 2) return error.UnsupportedBody;
                const raw_items = switch (gen.ab.tree().asUnion(kids[1])) {
                    .Array => |a| a,
                    else => return error.ListExpectedArray,
                };
                // The array's children are a slice into the Builder's node
                // array; keep an owned copy across the element compiles.
                const items = try dupeNodes(gen.alloc, raw_items);
                defer gen.alloc.free(items);
                if (items.len > MaxParams) return error.TooManyParameters;
                if (items.len == 0) return error.CannotInfer;
                const first = try compileAST(io, wo, gen, scope, diags, items[0], null);
                const elem_ty = first.ty orelse return error.CannotInfer;
                const elem_at = anyTypeFor(io, wo, elem_ty) catch return error.CannotInfer;
                var bits = try wrapCellAsUnit(io, wo, gen, first.node, elem_ty);
                for (1..items.len) |i| {
                    const e = try compileArgSoft(io, wo, gen, scope, diags, items[i], elem_ty);
                    bits = try gen.pb.concat(bits, try wrapCellAsUnit(io, wo, gen, e.node, elem_ty));
                }
                const cast = try gen.buildListValue(io, wo, bits, items.len, elem_at);
                return conform(io, wo, gen, scope, diags, .{ .node = cast, .ty = .{ .list = .{ .elem = elem_at } } }, expected, node);
            },
            // embedFile("path") => String: the bytes of the referenced file,
            // loaded by the Session and carried in the file scope's EmbedTable.
            // The result is an ordinary compile-time String constant, exactly
            // like a string literal.
            .embedFile => return compileEmbedFile(io, wo, gen, scope, diags, node, kids, expected),
            // embedFiles("dir") => (#List (#Product String String)): one
            // (relative path, contents) pair per regular file under the
            // directory, sorted by path. The Session read the directory and
            // encoded it into the file scope's EmbedTable; the whole list is a
            // compile-time constant.
            .embedFiles => return compileEmbedFiles(io, wo, gen, scope, diags, node, kids, expected),
            // cast(T, x) => T: retype x as T without changing its bits. T is
            // a type expression resolved at compile time; the mycelium checker
            // enforces the same-width and ref-compatibility rules.
            .cast => {
                if (kids.len != 3) return error.UnsupportedBody;
                const expanded: ?ast_mod.Node = try expandMacroSyntax(gen.ab, gen.macros, kids[1]);
                const ty_node = expanded orelse kids[1];
                const ty = try resolveType(gen.alloc, io, wo, gen.ro, gen.file_scope, gen.asts, gen.ab.tree(), ty_node);
                const type_node = try gen.typeNode(io, wo, try anyTypeFor(io, wo, ty));
                // A composite literal operand (e.g. `#cast D {.field = v}`)
                // needs the target type to resolve its shape: a Struct body
                // only knows its fields against the Distinct it casts to.
                // Non-literals (a symbol or call) keep their natural type, so
                // `#cast` still retypes an existing value.
                const x = try compileArgSoft(io, wo, gen, scope, diags, kids[2], ty);
                // A same-tag but differently-sized operand cannot be retyped
                // bit-for-bit; report it as a diagnostic instead of emitting
                // a CAST the analyzer will reject as an internal error.
                if (x.ty) |xt| {
                    if (!layoutsAgree(io, wo, gen, xt, ty)) return error.CannotInfer;
                }
                const result: Code = .{ .node = try gen.pb.cast(type_node, x.node), .bits = dynTypeBits(ty), .ty = ty };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // listlen(x) => B32: the number of elements in a List[T]. It
            // lowers to a cast to the canonical List cell
            // Product[Ref[Run[T]], B32] and a read of its length field.
            .listlen => {
                if (kids.len != 2) return error.UnsupportedBody;
                const x = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                const t = x.ty orelse return error.CannotInfer;
                if (t != .list) return error.ListLenNonList;
                const result: Code = .{
                    .node = try gen.listLenNode(io, wo, x.node, t),
                    .bits = 32,
                    .ty = try bitWidthTy(io, wo, 32),
                };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // base(x) => B: the base value of a Distinct x. The result
            // carries the base's static type, so a #Struct value becomes its
            // base Product and a #TaggedUnion value its base Sum. A value
            // whose type is not statically known to be a Distinct has no base.
            .base => {
                if (kids.len != 2) return error.UnsupportedBody;
                const x = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                const t = x.ty orelse return error.ExpectedDistinct;
                if (t != .distinct) return error.ExpectedDistinct;
                const base = try gen.loadDynType(io, wo, t.distinct.base);
                const exemplar = try gen.typeNode(io, wo, t.distinct.base);
                const result: Code = .{ .node = try gen.pb.cast(exemplar, x.node), .bits = dynTypeBits(base), .ty = base };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // Base(D) => AnyType: the base type of the Distinct type D, boxed
            // as an AnyType value (the same shape #anyType and a Struct
            // member access produce). The operand is a type expression, not a
            // runtime value.
            .Base => {
                if (kids.len != 2) return error.UnsupportedBody;
                const expanded: ?ast_mod.Node = try expandMacroSyntax(gen.ab, gen.macros, kids[1]);
                const ty_node = expanded orelse kids[1];
                const ty = try resolveType(gen.alloc, io, wo, gen.ro, gen.file_scope, gen.asts, gen.ab.tree(), ty_node);
                if (ty != .distinct) return error.InvalidTypeExpr;
                const box_ty: myc.DynType = .{ .any_type = .{} };
                var base_at = ty.distinct.base;
                const box = try gen.addConst(tightBytes(myc.AnyType, &base_at), try anyTypeFor(io, wo, box_ty));
                const result: Code = .{ .node = box, .bits = null, .ty = box_ty };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // which(x) evaluates to the active Sum case index as a B32.
            .which => {
                if (kids.len != 2) return error.UnsupportedBody;
                const x = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                // A Distinct operand (a TaggedUnion) is cast to its base Sum
                // first, so WHICH sees a statically-known Sum.
                const x_node = if (x.ty) |t| switch (t) {
                    .distinct => blk: {
                        const exemplar = try gen.typeNode(io, wo, t.distinct.base);
                        break :blk try gen.pb.cast(exemplar, x.node);
                    },
                    else => x.node,
                } else x.node;
                const result: Code = .{ .node = try gen.pb.which(x_node), .bits = @as(?u16, 32), .ty = try bitWidthTy(io, wo, 32) };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // ask(port, value) sends `value` to the host on `port`
            // and evaluates to the response.
            .interact => {
                if (kids.len != 3) return error.UnsupportedBody;
                const port = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                const value = try compileAST(io, wo, gen, scope, diags, kids[2], null);
                var result: Code = .{ .node = try gen.pb.ask(port.node, value.node) };
                // ASK's result is the port's sensor type, when the port is
                // statically a Port.
                if (port.ty) |pt| {
                    if (pt == .port) {
                        const sensor = try gen.loadDynType(io, wo, pt.port.sensor);
                        result = .{ .node = result.node, .bits = dynTypeBits(sensor), .ty = sensor };
                    }
                }
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // panic(x) faults the machine, carrying x as the fault value the
            // job reports. Its static type is the empty Sum (bottom): it never
            // produces a value. A body that is only a panic therefore cannot
            // satisfy a concrete declared out; under AnyValue it is erased
            // into a real cell like any other concrete result. An AnyValue
            // payload passes through (a job's error already is one); every
            // other payload is erased into an AnyValue cell, since that is
            // what crosses the job boundary.
            .panic => {
                if (kids.len != 2) return error.UnsupportedBody;
                const x = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                const payload = switch (x.ty orelse return error.CannotInfer) {
                    .any_value => x.node,
                    else => try anyValueCell(io, wo, gen, x),
                };
                const result: Code = .{ .node = try gen.pb.panicOp(payload), .ty = .{ .sum = &.{} } };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // brace(f, args...) applies `f` under a panic boundary: the result
            // is Sum[Out, AnyValue], case 0 the normal result and case 1 the
            // AnyValue a #panic faulted with. The callee and arguments pack
            // exactly like a plain call of `f`.
            .brace => {
                if (kids.len < 2) return error.UnsupportedBody;
                return compileApply(io, wo, gen, scope, diags, node, kids[1..], expected, .brace);
            },
            // post(x) => Ref[T]
            .post => {
                if (kids.len != 2) return error.UnsupportedBody;
                const x = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                var result: Code = .{ .node = try gen.pb.postRef(x.node) };
                // A statically-known operand gives the reference its pointee
                // type, so a later #load recovers T.
                if (x.ty) |t| {
                    result.ty = .{ .ref = .{ .elem = try anyTypeFor(io, wo, t) } };
                    result.bits = myc.REF_BITS;
                }
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // load(ref) => T
            .load => {
                if (kids.len != 2) return error.UnsupportedBody;
                const ref = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                var result: Code = .{ .node = try gen.pb.loadRef(ref.node) };
                // A Ref[T]-typed operand loads to T.
                if (ref.ty) |rt| {
                    if (rt == .ref) {
                        const t = try gen.loadDynType(io, wo, rt.ref.elem);
                        result.ty = t;
                        result.bits = dynTypeBits(t);
                    }
                }
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // unwrap(T, x) => R: checks an Any-family cell's runtime type
            // against the compile-time type T and evaluates to the content it
            // holds. The context marshals its ports as AnyValue-wrapped Port
            // tokens; unwrap recovers the token (typed by T) so it can be used
            // as ask's port argument or an Input/Output sum payload. An
            // AnyValue yields the value typed by T; an AnyType yields the type
            // descriptor of T. A mismatch panics at runtime.
            .unwrap => {
                if (kids.len != 3) return error.UnsupportedBody;
                const ty = try resolveType(gen.alloc, io, wo, gen.ro, gen.file_scope, gen.asts, gen.ab.tree(), kids[1]);
                const x = try compileAST(io, wo, gen, scope, diags, kids[2], null);
                const x_ty = x.ty orelse return error.CannotInfer;
                // The type operand denotes what arg0 names: T for an AnyValue
                // (the value type) and desc(T) for an AnyType (T's descriptor
                // type). The result is a value of type T for AnyValue, but the
                // boxed AnyType itself for AnyType: `#unwrap T (#anyType T)`
                // recovers the descriptor, round-tripping `#anyType`.
                const operand_ty: myc.DynType = switch (x_ty) {
                    .any_value => ty,
                    .any_type => .{ .type2 = ty.mtype() },
                    else => return error.CannotInfer,
                };
                const result_ty: myc.DynType = switch (x_ty) {
                    .any_value => ty,
                    .any_type => .{ .any_type = .{} },
                    else => unreachable,
                };
                const type_node = try gen.typeNode(io, wo, try anyTypeFor(io, wo, operand_ty));
                const result: Code = .{ .node = try gen.pb.unwrap(type_node, x.node), .bits = dynTypeBits(result_ty), .ty = result_ty };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // anyValue(x) => AnyValue: explicitly erase `x` into an AnyValue
            // cell (value ref + type descriptor). There is no implicit
            // conversion to AnyValue; a value used where AnyValue is expected
            // must be wrapped with this primitive. Wrapping is unconditional:
            // an AnyValue input produces a nested AnyValue-of-AnyValue cell.
            .anyValue => {
                if (kids.len != 2) return error.UnsupportedBody;
                const x = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                if (x.ty == null) return error.CannotInfer;
                const cell = try anyValueCell(io, wo, gen, x);
                const result: Code = .{ .node = cell, .bits = null, .ty = .{ .any_value = .{} } };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // anyType(T) => AnyType: box the type descriptor of T. A value of
            // mycelium type AnyType is a Ref to the descriptor payload plus a
            // Type2 code; the descriptor is a compile-time constant, so the box
            // is recorded directly as an AnyType-typed constant (which syncs
            // its descriptor payload under the right salt). `#unwrap`
            // recovers the descriptor at runtime.
            .anyType => {
                if (kids.len != 2) return error.UnsupportedBody;
                const ty = try resolveType(gen.alloc, io, wo, gen.ro, gen.file_scope, gen.asts, gen.ab.tree(), kids[1]);
                const at = try anyTypeFor(io, wo, ty);
                const box_ty: myc.DynType = .{ .any_type = .{} };
                const box_node = try gen.addConst(tightBytes(myc.AnyType, &at), try anyTypeFor(io, wo, box_ty));
                const result: Code = .{ .node = box_node, .bits = null, .ty = box_ty };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // apply(proc, input) => output. When the callee is the self
            // op (a recursion), the result has the enclosing lambda's
            // return type; the input is compiled at its natural width
            // (typed B<n> forces the declared parameter width).
            .apply => {
                if (kids.len != 3) return error.UnsupportedBody;
                const is_self = isSelfRef(gen.ab.tree(), kids[1]);
                const proc = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                const input = try compileAST(io, wo, gen, scope, diags, kids[2], null);
                var input_node = input.node;
                if (!is_self and input.bits == 0) {
                    // A zero-width input (the empty tuple) is an Array[Bit,0]
                    // cell at the analysis level; cast it into the callee's
                    // declared empty Product so APPLY's shape check passes.
                    if (proc.ty) |pt| {
                        if (pt == .proc) {
                            const exemplar = try gen.typeNode(io, wo, pt.proc.in);
                            input_node = try gen.pb.cast(exemplar, input_node);
                        }
                    }
                }
                if (is_self) {
                    if (gen.input_flat) |flat| {
                        // A 3+ parameter recursion's concat-built input is
                        // nested; cast it into the lambda's flat parameter
                        // product so its FIELD bindings resolve.
                        const exemplar = try gen.typeNode(io, wo, flat);
                        input_node = try gen.pb.cast(exemplar, input_node);
                    }
                }
                var result: Code = .{ .node = try gen.pb.apply(proc.node, input_node) };
                if (!is_self) {
                    // A callee whose static type is a Proc gives the apply a
                    // statically-known result type: the descriptor's out.
                    // Any other callee keeps a dynamic result.
                    if (proc.ty) |pt| {
                        if (pt == .proc) {
                            const out = try gen.loadDynType(io, wo, pt.proc.out);
                            result.ty = out;
                            result.bits = dynTypeBits(out);
                        }
                    }
                }
                if (is_self) {
                    // The recursion returns the lambda's own type: the
                    // resolved return type (e.g. (Maybe AnyValue)), or the
                    // simpler expected type (e.g. B8) when unresolved.
                    const out_ty = gen.ret_ty orelse expected;
                    if (out_ty) |rt| {
                        if (classifyExpected(rt) != .any) {
                            result.ty = rt;
                            if (std.meta.activeTag(rt) == .array) {
                                result.bits = @intCast(rt.array.len);
                            }
                            // Normalize the SELF apply's analyzed shape to the
                            // declared return shape. A List return needs no
                            // re-cast (the apply already analyzes as the
                            // list type).
                            if (std.meta.activeTag(rt) != .list) {
                                const out_at = try anyTypeFor(io, wo, rt);
                                const exemplar = try gen.typeNode(io, wo, out_at);
                                result.node = try gen.pb.cast(exemplar, result.node);
                            }
                        }
                    }
                }
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // eval(lazy) => T
            .eval => {
                if (kids.len != 2) return error.UnsupportedBody;
                const lazy = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                const result: Code = .{ .node = try gen.pb.eval(lazy.node) };
                return conform(io, wo, gen, scope, diags, result, expected, node);
            },
            // const(x) evaluates to its argument, marking it a
            // compile-time constant.
            ._const => {
                if (kids.len != 2) return error.UnsupportedBody;
                return compileAST(io, wo, gen, scope, diags, kids[1], expected);
            },
            // compileAST(ast) => T: the operand must be a compile-time AST
            // (a quote or an AST constant); the node it denotes is compiled
            // here, so it resolves names in the call site's scope and takes
            // the call's expected type, like a macro expansion.
            .compileAST => {
                if (kids.len != 2) return error.UnsupportedBody;
                const ast_node = try resolveCompileTimeAst(io, wo, gen, scope, diags, kids[1]);
                return compileAST(io, wo, gen, scope, diags, ast_node, expected);
            },
            // TypeOf(x) => AnyType: the static type of `x`, boxed. The
            // operand is type-checked but never evaluated: its compiled node
            // is dead (the VM lowers only the program's final node).
            .TypeOf => {
                if (kids.len != 2) return error.UnsupportedBody;
                const x = try compileAST(io, wo, gen, scope, diags, kids[1], null);
                const ty = x.ty orelse return error.TypeUnknown;
                return conform(io, wo, gen, scope, diags, try anyTypeBox(io, wo, gen, ty), expected, node);
            },
            // TypeOfEval(ast) => AnyType: the type a compile-time AST would
            // evaluate to. The AST is compiled for its type only; its node is
            // dead. It is the static companion of #compileAST.
            .TypeOfEval => {
                if (kids.len != 2) return error.UnsupportedBody;
                const ast_node = try resolveCompileTimeAst(io, wo, gen, scope, diags, kids[1]);
                const x = try compileAST(io, wo, gen, scope, diags, ast_node, null);
                const ty = x.ty orelse return error.TypeUnknown;
                return conform(io, wo, gen, scope, diags, try anyTypeBox(io, wo, gen, ty), expected, node);
            },
            else => {
                // A bare type-constructor expression in value position
                // denotes its boxed descriptor, like a bare `#AST`: e.g.
                // `(#Proc Bit Bit)` is `(#anyType (#Proc Bit Bit))`. A head
                // that does not resolve as a type is an unsupported form.
                if (resolveType(gen.alloc, io, wo, gen.ro, gen.file_scope, gen.asts, gen.ab.tree(), node)) |ty| {
                    const at = try anyTypeFor(io, wo, ty);
                    const box_ty: myc.DynType = .{ .any_type = .{} };
                    const box_node = try gen.addConst(tightBytes(myc.AnyType, &at), try anyTypeFor(io, wo, box_ty));
                    return conform(io, wo, gen, scope, diags, .{ .node = box_node, .bits = null, .ty = box_ty }, expected, node);
                } else |_| {}
                return error.UnsupportedBody;
            },
        }
    } else if (kids.len > 0 and kids[0].tag == .Prim) {
        // A `#name` head that resolves to no primitive names an unknown
        // primitive. This is a semantic error: the parse accepts any
        // `#name` token, and satisfying the name at compile time is the
        // compiler's job.
        return error.UnknownPrim;
    }
    return compileApply(io, wo, gen, scope, diags, node, kids, expected, .apply);
}

/// compileComparison lowers the shared operand handling of `#eq` and the
/// two-expression `#check`: the left operand takes its natural type, the
/// right is compiled against it (so literals widen), and both must agree on
/// a statically-known type. Returns the Bit-valued comparison.
pub fn compileComparison(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, left: ast_mod.Node, right: ast_mod.Node) anyerror!Code {
    const a = try compileAST(io, wo, gen, scope, diags, left, null);
    const b = try compileArgSoft(io, wo, gen, scope, diags, right, a.ty);
    if (a.ty) |at| {
        if (b.ty) |bt| {
            if (!sameStaticType(at, bt)) return error.CompareTypeMismatch;
        }
    }
    return Code{ .node = try gen.pb.eq(a.node, b.node), .bits = @as(?u16, 1), .ty = try bitWidthTy(io, wo, 1) };
}

/// compileCheck lowers `#check`: `(check expr)` faults unless the Bit `expr`
/// is 1, and `(check a b)` is `(check (eq a b))`. A passing check evaluates
/// to Unit. The fault carries a compile-time String holding the check's
/// source location (`file:line:col`) as its AnyValue payload, so a failing
/// check reports where it failed. The lowering is a conditional panic:
/// unite(cond(gate, unit), condNot(gate, panic)); the VM only runs the arm
/// the gate selects.
pub fn compileCheck(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    if (children.len != 2 and children.len != 3) return error.CheckArity;
    const gate = if (children.len == 3)
        try compileComparison(io, wo, gen, scope, diags, children[1], children[2])
    else blk: {
        const expr = try compileAST(io, wo, gen, scope, diags, children[1], null);
        const ty = expr.ty orelse return error.CheckNotBit;
        if (!isOneBit(ty)) return error.CheckNotBit;
        break :blk expr;
    };

    // The panic payload: a String constant holding the check's location,
    // erased into the AnyValue cell PANIC carries.
    const tree = gen.ab.tree();
    const at = if (tree.span(children[0])) |s| s.beg else 0;
    const loc = try gen.ab.location(gen.alloc, @intCast(at));
    defer gen.alloc.free(loc);
    const str_val = try myc.String.init(io, wo, loc);
    const byte_ty = try anyTypeFor(io, wo, try byteType(io, wo));
    const string_ty: myc.DynType = .{ .list = .{ .elem = byte_ty } };
    const loc_code: Code = .{
        .node = try gen.addConst(tightBytes(myc.String, &str_val), try anyTypeFor(io, wo, string_ty)),
        .ty = string_ty,
    };
    const payload = try anyValueCell(io, wo, gen, loc_code);
    const panic_node = try gen.pb.panicOp(payload);

    // The passing value is Unit. The panic arm is cast to the same Unit
    // shape so the UNITE operands agree.
    const unit_at = try anyTypeFor(io, wo, .{ .product = &.{} });
    const unit_ex = try gen.typeNode(io, wo, unit_at);
    const unit_node = try gen.pb.cast(unit_ex, try gen.imm(io, wo, 0, 0));
    const panic_unit = try gen.pb.cast(unit_ex, panic_node);
    const on_true = try gen.pb.cond(gate.node, unit_node);
    const on_false = try gen.pb.condNot(gate.node, panic_unit);
    const result: Code = .{ .node = try gen.pb.unite(on_true, on_false), .bits = 0, .ty = .{ .product = &.{} } };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// compilePipe lowers `#=>`: `(=> data f1 f2 ...)` applies each proc (or
/// closure) to the previous result in turn. `data` is compiled against the
/// first step's declared input type (so literals widen), and every step's
/// input type must be compatible with the value it receives; the result is
/// the last step's output.
pub fn compilePipe(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    if (children.len < 3) return error.PipeArity;
    var step = try compileProcOperand(io, wo, gen, scope, diags, children[2]);
    var parts = try procParts(io, wo, gen, step);
    const current = try compileArgSoft(io, wo, gen, scope, diags, children[1], parts.in_ty);
    if (current.ty) |t| {
        if (!pipeCompatible(t, parts.in_ty)) return error.ApplyArgTypeMismatch;
    }
    var result_node = try applyOperand(gen, io, wo, step.node, step.at, current.node);
    var out_ty = parts.out_ty;
    for (children[3..]) |fn_node| {
        step = try compileProcOperand(io, wo, gen, scope, diags, fn_node);
        parts = try procParts(io, wo, gen, step);
        if (!pipeCompatible(out_ty, parts.in_ty)) return error.ApplyArgTypeMismatch;
        result_node = try applyOperand(gen, io, wo, step.node, step.at, result_node);
        out_ty = parts.out_ty;
    }
    const result: Code = .{ .node = result_node, .bits = dynTypeBits(out_ty), .ty = out_ty };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// isCatchAll reports whether a lookup table case key is the `_` catch-all.
fn isCatchAll(tree: astx.Tree, node: ast_mod.Node) bool {
    return switch (tree.asUnion(node)) {
        .Symbol => |s| std.mem.eql(u8, s, "_"),
        else => false,
    };
}

/// lowerMatchArms lowers a compiled case list to the select chain shared by
/// `#match` and lookup-table procs. `gates[i]` is the condition under which
/// `arms[i]` is the result; `default` (if any) is the result when no gate
/// holds. Without a default, the last arm is the base of the fold so the
/// lowering is unchanged from the inline `#match` form.
fn lowerMatchArms(gen: *Gen, gates: []const myc.Builder.Node, arms: []const myc.Builder.Node, default: ?myc.Builder.Node) anyerror!myc.Builder.Node {
    const n = arms.len;
    if (n == 0) return default orelse error.EmptyMatch;
    const d = default orelse {
        // For two arms unite(a0, rest) selects a0 when gate 0 holds, else
        // rest (defined iff gate 1 holds).
        if (n == 2) {
            const a0 = try gen.pb.cond(gates[0], arms[0]);
            const a1 = try gen.pb.cond(gates[1], arms[1]);
            const rest = try gen.pb.condNot(gates[0], a1);
            return gen.pb.unite(a0, rest);
        }
        // More than two arms: fold them into a condNot chain. Each arm
        // cell_i is defined iff its gate g_i holds, so at each unite exactly
        // one operand is defined and earlier arms win in order.
        var cells: [MaxParams]myc.Builder.Node = undefined;
        for (0..n) |i| {
            cells[i] = try gen.pb.cond(gates[i], arms[i]);
        }
        var acc = cells[n - 1];
        var k: usize = n - 1;
        while (k > 0) {
            k -= 1;
            acc = try gen.pb.unite(cells[k], try gen.pb.condNot(gates[k], acc));
        }
        return acc;
    };
    // A catch-all base: fold each gated arm over the default, so the first
    // matching arm wins and the default holds otherwise.
    var acc = d;
    var k: usize = n;
    while (k > 0) {
        k -= 1;
        const cell = try gen.pb.cond(gates[k], arms[k]);
        acc = try gen.pb.unite(cell, try gen.pb.condNot(gates[k], acc));
    }
    return acc;
}

/// PatternBinding is one name a #match pattern binds, together with the Code
/// that extracts its value from the match input.
const PatternBinding = struct {
    name: []const u8,
    code: Code,
    beg: u32,
    end: u32,
};

/// matchAnd combines a pattern's accumulated gate with another Bit condition
/// (null when there is none yet) as a short-circuit AND whose result carries
/// no conditional context. A gate built from COND directly would leak its
/// inner gate into the enclosing UNITE's residual conditions (the analyzer
/// reports ResultConditional); the UNITE here cancels its own two conds.
fn matchAnd(gen: *Gen, gate: ?myc.Builder.Node, cond: myc.Builder.Node) !myc.Builder.Node {
    const lhs = gate orelse return cond;
    // A short-circuit AND: `cond(lhs, cond)` evaluates `cond` only when
    // `lhs` holds, and the complementary `condNot(lhs, 0)` makes UNITE accept
    // it. Its two operands' conditions cancel (uniteConds), so the result is
    // an unconditional Bit and does not leak `lhs` into the enclosing match's
    // residual conditions (which would be ResultConditional). This keeps an
    // unsafe operand (e.g. a FIELD of an inactive Sum case) unevaluated when
    // `lhs` is false.
    const zero = try gen.pb.zero();
    const on_true = try gen.pb.cond(lhs, cond);
    const on_false = try gen.pb.condNot(lhs, zero);
    return gen.pb.unite(on_true, on_false);
}

/// matchBaseValue casts a Distinct value down to its base Product/Sum so a
/// FIELD can extract a member; a non-Distinct value is returned unchanged.
fn matchBaseValue(io: std.Io, wo: stores.WO, gen: *Gen, value: Code) !Code {
    const t = value.ty orelse return value;
    if (t == .tree) return value;
    if (t != .distinct) return value;
    const base_ty = try gen.loadDynType(io, wo, t.distinct.base);
    const exemplar = try gen.typeNode(io, wo, t.distinct.base);
    return .{ .node = try gen.pb.cast(exemplar, value.node), .bits = dynTypeBits(base_ty), .ty = base_ty };
}

/// matchMember extracts field/case `index` from a product/sum value (casting
/// a Distinct to its base first).
fn matchMember(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, value: Code, field_at: myc.AnyType, index: u32, binder: ?myc.AnyType) !Code {
    const base = try matchBaseValue(io, wo, gen, value);
    return (try fieldAccessCodeCtx(io, wo, gen, scope, diags, node, base, field_at, index, null, binder)).?;
}

/// matchWhich evaluates the active Sum case index of a Sum/TaggedUnion value.
fn matchWhich(io: std.Io, wo: stores.WO, gen: *Gen, value: Code) !myc.Builder.Node {
    const base = try matchBaseValue(io, wo, gen, value);
    return gen.pb.which(base.node);
}

/// bindPattern matches `pattern` against `value`, appending every name it
/// binds to `bindings` and ANDing the conditions under which the pattern
/// matches into `gate` (null means it always matches).
///
/// Patterns are: `_` (match anything); `'name` (bind the value); a bare
/// symbol (pin: match when the value equals that symbol's current value); a
/// number or string (literal equality); `[...]` (array/list elements); a
/// positional `{a, b}` product; and a named `{.field = p}`
/// Struct/TaggedUnion pattern. Subpatterns recurse so fields and elements can
/// be destructured, pinned, or bound.
fn bindPattern(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, value: Code, pattern: ast_mod.Node, bindings: *std.ArrayList(PatternBinding), gate: *?myc.Builder.Node) anyerror!void {
    const tree = gen.ab.tree();
    switch (tree.asUnion(pattern)) {
        // `'name` binds the value to `name` in the arm's scope.
        .Quote => |q| {
            const nm = switch (tree.asUnion(q.body)) {
                .Symbol => |s| s,
                else => return error.MatchPatternUnsupported,
            };
            if (std.mem.eql(u8, nm, "_")) return;
            const sp = tree.diagSpan(q.body);
            try bindings.append(gen.alloc, .{ .name = nm, .code = value, .beg = sp[0], .end = sp[1] });
        },
        // A bare symbol is a pin: the arm matches when the value equals the
        // symbol's current value (a local, def, or imported constant).
        .Symbol => |s| {
            if (std.mem.eql(u8, s, "_")) return;
            const pinned = try compileAST(io, wo, gen, scope, diags, pattern, null);
            gate.* = try matchAnd(gen, gate.*, try gen.pb.eq(value.node, pinned.node));
        },
        .Number => |n| {
            const v = try astx.parseInt(u16, n, 0);
            const cwidth: u8 = if (value.bits) |ib|
                if (ib <= 24) @intCast(ib) else 32
            else
                numWidth(v);
            const c = try gen.imm(io, wo, cwidth, v);
            gate.* = try matchAnd(gen, gate.*, try gen.pb.eq(value.node, c));
        },
        // A string literal matches when the value equals its bytes.
        .String => {
            const pinned = try compileStringLiteral(io, wo, gen, scope, diags, pattern, value.ty);
            gate.* = try matchAnd(gen, gate.*, try gen.pb.eq(value.node, pinned.node));
        },
        .Tuple => |items| try bindProductPattern(io, wo, gen, scope, diags, node, value, items, bindings, gate),
        .Array => |items| try bindElementPattern(io, wo, gen, scope, diags, node, value, items, bindings, gate),
        .Spore => |body| try bindNamedPattern(io, wo, gen, scope, diags, node, value, body, bindings, gate),
        else => return error.MatchPatternUnsupported,
    }
}

/// bindProductPattern handles a positional `{a, b, ...}` pattern against a
/// Product or Struct (fields in declaration order). An empty `{}` matches
/// anything without binding, the shape a Unit or a don't-care Struct uses.
fn bindProductPattern(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, value: Code, items: []const ast_mod.Node, bindings: *std.ArrayList(PatternBinding), gate: *?myc.Builder.Node) anyerror!void {
    if (items.len == 0) return;
    const t = value.ty orelse return error.MatchPatternNeedsType;
    const view = try shapeView(io, wo, gen, t);
    const fields: []align(1) const myc.AnyType = switch (view.ty) {
        .product => |fs| fs,
        else => return error.MatchPatternNonContainer,
    };
    if (items.len != fields.len) return error.MatchPatternArity;
    for (items, 0..) |sub, i| {
        const code = try matchMember(io, wo, gen, scope, diags, node, value, fields[i], @intCast(i), view.binder);
        try bindPattern(io, wo, gen, scope, diags, node, code, sub, bindings, gate);
    }
}

/// bindElementPattern handles a `[a, b, ...]` pattern against an Array or
/// List. The pattern length must equal an Array's static length; a List's
/// runtime length is compared for equality, so list patterns are exact-length
/// (use `_` subpatterns for ignored elements).
fn bindElementPattern(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, value: Code, items: []const ast_mod.Node, bindings: *std.ArrayList(PatternBinding), gate: *?myc.Builder.Node) anyerror!void {
    const t = value.ty orelse return error.MatchPatternNeedsType;
    const view = try shapeView(io, wo, gen, t);
    switch (view.ty) {
        .array => |a| {
            if (items.len != a.len) return error.MatchPatternArity;
            const elem = try gen.loadDynTypeCtx(io, wo, a.elem, view.binder);
            for (items, 0..) |sub, i| {
                const idx = try gen.imm(io, wo, 32, @intCast(i));
                const code = Code{ .node = try gen.pb.slot(value.node, idx), .bits = dynTypeBits(elem), .ty = elem };
                try bindPattern(io, wo, gen, scope, diags, node, code, sub, bindings, gate);
            }
        },
        .list => |l| {
            const len = try gen.listLenNode(io, wo, value.node, view.ty);
            const want = try gen.imm(io, wo, 32, @intCast(items.len));
            gate.* = try matchAnd(gen, gate.*, try gen.pb.eq(len, want));
            const elem = try gen.loadDynTypeCtx(io, wo, l.elem, view.binder);
            for (items, 0..) |sub, i| {
                const idx = try gen.imm(io, wo, 32, @intCast(i));
                const code = Code{ .node = try gen.pb.listSlot(value.node, idx), .bits = dynTypeBits(elem), .ty = elem };
                try bindPattern(io, wo, gen, scope, diags, node, code, sub, bindings, gate);
            }
        },
        else => return error.MatchPatternNonContainer,
    }
}

/// bindNamedPattern handles a `{.field = p, ...}` pattern. Against a Struct
/// each name selects a field; against a TaggedUnion exactly one name selects
/// the active case, gating on `which` and binding the payload.
fn bindNamedPattern(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, value: Code, body: ast_mod.Spore, bindings: *std.ArrayList(PatternBinding), gate: *?myc.Builder.Node) anyerror!void {
    const tree = gen.ab.tree();
    const t = value.ty orelse return error.MatchPatternNeedsType;
    const view = try shapeView(io, wo, gen, t);
    const dt = view.distinct orelse return error.MatchPatternShape;
    switch (view.ty) {
        .product => |fields| {
            var it = astx.ElementIterator{ .tree = tree, .spore = body };
            while (it.next()) |elem| switch (elem) {
                .bind => |b| switch (classifyLabel(tree, b.label)) {
                    .@"export" => {
                        const nm = tree.labelName(b.label);
                        const si = try resolveMemberIndex(io, gen, dt, nm, error.StructUnknownField);
                        if (si >= fields.len) return error.StructUnknownField;
                        const code = try matchMember(io, wo, gen, scope, diags, node, value, fields[si], si, view.binder);
                        try bindPattern(io, wo, gen, scope, diags, node, code, b.value, bindings, gate);
                    },
                    .qualifier_error => return error.ExportQualifier,
                    .discard, .local => return error.MatchPatternUnsupported,
                },
                .loose => |n| if (!ast_mod.isLayout(n)) return error.MatchPatternUnsupported,
            };
        },
        .sum => |cases| {
            var it = astx.ElementIterator{ .tree = tree, .spore = body };
            var matched_case = false;
            while (it.next()) |elem| switch (elem) {
                .bind => |b| switch (classifyLabel(tree, b.label)) {
                    .@"export" => {
                        if (matched_case) return error.UnionNotSingleCase;
                        matched_case = true;
                        const nm = tree.labelName(b.label);
                        const si = try resolveMemberIndex(io, gen, dt, nm, error.UnionUnknownCase);
                        if (si >= cases.len) return error.UnionUnknownCase;
                        const which = try matchWhich(io, wo, gen, value);
                        const want = try gen.imm(io, wo, 32, si);
                        gate.* = try matchAnd(gen, gate.*, try gen.pb.eq(which, want));
                        const payload = try matchMember(io, wo, gen, scope, diags, node, value, cases[si], si, view.binder);
                        try bindPattern(io, wo, gen, scope, diags, node, payload, b.value, bindings, gate);
                    },
                    .qualifier_error => return error.ExportQualifier,
                    .discard, .local => return error.MatchPatternUnsupported,
                },
                .loose => |n| if (!ast_mod.isLayout(n)) return error.MatchPatternUnsupported,
            };
            if (!matched_case) return error.MatchPatternUnsupported;
        },
        else => return error.MatchPatternShape,
    }
}

/// compileMatch lowers `(match <input> { pattern => <expr>, ... })` to
/// cond/condNot/concat/unite. Arms are tried in order and the first whose
/// pattern binds is selected; a `_` case is a catch-all matching anything.
/// A numeric pattern compares the input for equality; a binding, `[...]`, or
/// `{.field = p}` pattern destructures (see bindPattern) and scopes the names
/// it binds over the arm body. All arm expressions must be the same type.
/// The case list must be a LUT; the removed `value: expr` table form is
/// rejected.
pub fn compileMatch(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    const input = try compileAST(io, wo, gen, scope, diags, children[1], null);
    const raw_cases = switch (gen.ab.tree().asUnion(children[2])) {
        .LUT => |t| t,
        else => return error.ExpectedMatchCases,
    };
    if (raw_cases.len == 0) return error.EmptyMatch;

    // Compile each arm, recording its node and gate and its static bit width
    // so we can enforce that all arms have the same type. A `_` key is the
    // catch-all default arm; the pre-lowering check has already validated
    // that it is last.
    var arms: [MaxParams]Code = undefined;
    var gates: [MaxParams]myc.Builder.Node = undefined;
    var ref_bits: ?u16 = null;
    var default_arm: ?Code = null;
    // Comment cases are layout; only key/value cases are match arms. Arms
    // must fit the fixed buffer, so the count is checked as they are copied.
    var cases_buf: [MaxParams][2]ast_mod.Node = undefined;
    var n_cases: usize = 0;
    for (raw_cases) |case| {
        if (ast_mod.isLayout(case[0]) or ast_mod.isLayout(case[1])) continue;
        if (n_cases == MaxParams) return error.TooManyParameters;
        cases_buf[n_cases] = case;
        n_cases += 1;
    }
    const cases = cases_buf[0..n_cases];
    if (cases.len == 0) return error.EmptyMatch;
    // Numeric arms keep the original lowering (a constant gate built after
    // the arms); a pattern arm carries its own gate and binds names in a
    // child scope over its body.
    var values: [MaxParams]u16 = undefined;
    var is_pattern: [MaxParams]bool = undefined;
    var n_arms: usize = 0;
    for (cases) |case| {
        if (isCatchAll(gen.ab.tree(), case[0])) {
            const arm = try compileAST(io, wo, gen, scope, diags, case[1], expected);
            if (arm.bits) |b| {
                if (ref_bits) |r| {
                    if (r != b) return error.MatchTypeMismatch;
                } else {
                    ref_bits = b;
                }
            }
            default_arm = arm;
            continue;
        }
        switch (gen.ab.tree().asUnion(case[0])) {
            .Number => |s| {
                const arm = try compileAST(io, wo, gen, scope, diags, case[1], expected);
                if (arm.bits) |b| {
                    if (ref_bits) |r| {
                        if (r != b) return error.MatchTypeMismatch;
                    } else {
                        ref_bits = b;
                    }
                }
                values[n_arms] = try astx.parseInt(u16, s, 0);
                is_pattern[n_arms] = false;
                arms[n_arms] = arm;
                n_arms += 1;
            },
            else => {
                // The pattern's bound names are scoped over the arm body.
                var arm_scope = Scope.init(gen.alloc, scope);
                defer arm_scope.deinit();
                var bindings: std.ArrayList(PatternBinding) = .empty;
                defer bindings.deinit(gen.alloc);
                var gate: ?myc.Builder.Node = null;
                try bindPattern(io, wo, gen, &arm_scope, diags, node, input, case[0], &bindings, &gate);
                for (bindings.items) |b| try arm_scope.put(b.name, b.code, false, b.beg, b.end);
                const arm = try compileAST(io, wo, gen, &arm_scope, diags, case[1], expected);
                // If the arm's width is statically known, it must agree with
                // the first statically-known arm.
                if (arm.bits) |b| {
                    if (ref_bits) |r| {
                        if (r != b) return error.MatchTypeMismatch;
                    } else {
                        ref_bits = b;
                    }
                }
                // An always-match pattern (no guard) makes every later arm
                // unreachable, so it becomes the fold's base: the enclosing
                // UNITE is then unconditional rather than gated on constant
                // truth (which the analyzer reports as ResultConditional).
                if (gate) |g| {
                    gates[n_arms] = g;
                    is_pattern[n_arms] = true;
                    arms[n_arms] = arm;
                    n_arms += 1;
                } else {
                    default_arm = arm;
                    break;
                }
            },
        }
    }

    // Numeric gates: g_i = eq(input, const_i), sized to the input when known.
    for (0..n_arms) |i| {
        if (is_pattern[i]) continue;
        const v = values[i];
        const cwidth: u8 = if (input.bits) |ib|
            if (ib <= 24) @intCast(ib) else 32
        else
            numWidth(v);
        const c = try gen.imm(io, wo, cwidth, v);
        gates[i] = try gen.pb.eq(input.node, c);
    }

    // The match's static type: the expected type the arms were conformed
    // to, else the arms' common static type when they agree.
    const result_ty: ?myc.DynType = expected orelse blk: {
        var common: ?myc.DynType = null;
        var any_dynamic = false;
        var mismatch = false;
        for (arms[0..n_arms]) |a| {
            const at = a.ty orelse {
                mismatch = true;
                break;
            };
            if (std.meta.activeTag(at) == .any_value) {
                any_dynamic = true;
                continue;
            }
            if (common) |c| {
                if (!typesMatch(c, at)) {
                    mismatch = true;
                    break;
                }
            } else {
                common = at;
            }
        }
        if (!mismatch) {
            if (default_arm) |d| {
                if (d.ty) |dt| {
                    if (std.meta.activeTag(dt) == .any_value) {
                        any_dynamic = true;
                    } else if (common) |c| {
                        if (!typesMatch(c, dt)) mismatch = true;
                    } else {
                        common = dt;
                    }
                } else {
                    mismatch = true;
                }
            }
        }
        if (mismatch) break :blk null;
        // A dynamically-typed (AnyValue) arm cannot share a concrete UNITE
        // operand. The Unit convention erases a Unit-returning call to an
        // AnyValue, so an arm such as `{}` (a Unit literal) against one is a
        // genuine Unit-vs-Unit match: unify on AnyValue and erase the
        // concrete arms into cells so both UNITE operands agree.
        if (any_dynamic) break :blk myc.DynType{ .any_value = .{} };
        break :blk common;
    };
    var arm_nodes: [MaxParams]myc.Builder.Node = undefined;
    // UNITE requires its operands to share one analyzed type. When the
    // result is dynamic, every concrete arm is erased into an AnyValue cell;
    // a one-bit result can otherwise be represented as the leaf Bit or
    // Array[Bit, 1] depending on how each arm compiled (a literal is an
    // array, an EQ or self-apply is the leaf), so cast every arm to the
    // result's one-bit descriptor.
    if (result_ty) |rty| {
        if (std.meta.activeTag(rty) == .any_value) {
            // A bottom (`#panic`) arm is left alone: it never produces a
            // value, and UNITE already accepts a bottom operand alongside a
            // concrete one. Boxing it would needlessly reference the panic.
            for (arms[0..n_arms]) |*a| {
                if (a.ty) |at| {
                    if (std.meta.activeTag(at) != .any_value and !isBottom(at)) {
                        a.node = try anyValueCell(io, wo, gen, a.*);
                        a.ty = rty;
                        a.bits = null;
                    }
                }
            }
            if (default_arm) |*d| {
                if (d.ty) |dt| {
                    if (std.meta.activeTag(dt) != .any_value and !isBottom(dt)) {
                        d.node = try anyValueCell(io, wo, gen, d.*);
                        d.ty = rty;
                        d.bits = null;
                    }
                }
            }
        } else if (isOneBit(rty)) {
            const ex = try gen.typeNode(io, wo, try anyTypeFor(io, wo, rty));
            for (arms[0..n_arms]) |*a| a.node = try gen.pb.cast(ex, a.node);
            if (default_arm) |*d| d.node = try gen.pb.cast(ex, d.node);
        }
    }
    for (0..n_arms) |i| arm_nodes[i] = arms[i].node;
    const result = try lowerMatchArms(gen, gates[0..n_arms], arm_nodes[0..n_arms], if (default_arm) |d| d.node else null);
    const out_bits: ?u16 = if (result_ty) |rt|
        (if (std.meta.activeTag(rt) == .any_value) null else ref_bits)
    else
        ref_bits;
    return .{ .node = result, .bits = out_bits, .ty = result_ty };
}

/// compileLut compiles a lookup table to a Proc value: keys are matched
/// against the proc's input in order, a `_` key is the catch-all, and the
/// matching case's value is the result. `in_at`/`out_at` are the declared
/// types (a lambda's parameter product and return annotation, or an expected
/// Proc type); a null side is inferred from the cases' common natural type.
/// The table compiles in its own scope: it can reference compile-time values
/// but not an enclosing runtime scope.
pub fn compileLut(
    ro: stores.RO,
    zctx: *zmyc.Ctx,
    io: std.Io,
    wo: stores.WO,
    alloc: std.mem.Allocator,
    diags: *Diagnostics,
    ab: *astx.Builder,
    lut_node: ast_mod.Node,
    values: *const ValueIndex,
    builtins: *const ValueIndex,
    file_scope: *const FileScope,
    macros: *const MacroIndex,
    asts: *const AstIndex,
    analyzer: *myc.Analyzer,
    in_at: ?myc.AnyType,
    out_at: ?myc.AnyType,
    mvm: ?MVM,
) anyerror!myc.AnyValue {
    const pb = try alloc.create(myc.Builder);
    defer alloc.destroy(pb);
    pb.* = myc.Builder.init(alloc);
    defer pb.deinit();
    var gen = Gen.init(alloc, pb, ab, values, builtins, file_scope, macros, zctx, asts, ro, analyzer);
    gen.mvm = mvm;
    defer gen.deinit();

    var scope = Scope.init(alloc, null);
    defer scope.deinit();

    const tree = ab.tree();
    const raw_cases = switch (tree.asUnion(lut_node)) {
        .LUT => |t| t,
        else => return error.ExpectedMatchCases,
    };

    // Split the cases into gated arms and the `_` catch-all; layout cases
    // (comments) are dropped. The pre-lowering check has already validated
    // that keys are unique and the catch-all is last.
    var keys_buf: [MaxParams]ast_mod.Node = undefined;
    var arms_buf: [MaxParams]ast_mod.Node = undefined;
    var default_raw: ?ast_mod.Node = null;
    var n_cases: usize = 0;
    for (raw_cases) |case| {
        if (ast_mod.isLayout(case[0]) or ast_mod.isLayout(case[1])) continue;
        if (isCatchAll(tree, case[0])) {
            default_raw = case[1];
            continue;
        }
        if (n_cases == MaxParams) return error.TooManyParameters;
        keys_buf[n_cases] = case[0];
        arms_buf[n_cases] = case[1];
        n_cases += 1;
    }
    if (n_cases == 0 and default_raw == null) return error.EmptyLut;

    var in_ty: ?myc.DynType = if (in_at) |at| try typeFromAnyType(alloc, io, ro, at) else null;
    var out_ty: ?myc.DynType = if (out_at) |at| try typeFromAnyType(alloc, io, ro, at) else null;

    // Keys compile against the input type once it is known; the first key
    // (when inferring) fixes the common input type, and a later key that
    // does not match it is a compile error.
    var key_codes: [MaxParams]Code = undefined;
    for (0..n_cases) |i| {
        const code = try compileAST(io, wo, &gen, &scope, diags, keys_buf[i], in_ty);
        if (in_ty == null) in_ty = code.ty orelse return error.CannotInfer;
        key_codes[i] = code;
    }
    // A catch-all-only table has no key to type its input.
    if (in_ty == null) return error.CannotInfer;

    // Values (and the catch-all arm) compile against the output type once it
    // is known; the first value (when inferring) fixes the common output
    // type.
    var arm_codes: [MaxParams]Code = undefined;
    for (0..n_cases) |i| {
        const code = try compileAST(io, wo, &gen, &scope, diags, arms_buf[i], out_ty);
        if (out_ty == null) out_ty = code.ty orelse return error.CannotInfer;
        arm_codes[i] = code;
    }
    var default_code: ?Code = null;
    if (default_raw) |d| {
        const code = try compileAST(io, wo, &gen, &scope, diags, d, out_ty);
        if (out_ty == null) out_ty = code.ty orelse return error.CannotInfer;
        default_code = code;
    }
    if (out_ty == null) return error.CannotInfer;

    const in_final = in_at orelse try anyTypeFor(io, wo, in_ty.?);
    const out_final = out_at orelse try anyTypeFor(io, wo, out_ty.?);

    const input = try pb.input();
    var gates: [MaxParams]myc.Builder.Node = undefined;
    // UNITE requires its operands to share one analyzed type; a one-bit
    // result can be the leaf Bit or Array[Bit, 1] per arm, so cast every
    // arm to the output's one-bit descriptor before lowering.
    if (isOneBit(out_ty.?)) {
        const out_ex = try gen.typeNode(io, wo, out_final);
        for (arm_codes[0..n_cases]) |*c| c.node = try pb.cast(out_ex, c.node);
        if (default_code) |*d| d.node = try pb.cast(out_ex, d.node);
    }
    var arm_nodes: [MaxParams]myc.Builder.Node = undefined;
    for (0..n_cases) |i| {
        gates[i] = try pb.eq(input, key_codes[i].node);
        arm_nodes[i] = arm_codes[i].node;
    }
    var result = try lowerMatchArms(&gen, gates[0..n_cases], arm_nodes[0..n_cases], if (default_code) |d| d.node else null);
    // Normalize the result to the declared output descriptor. A one-bit
    // literal's analyzer type is Array[Bit, 1], which must be retyped to the
    // leaf Bit when the output is Bit; for an array output the cast pins the
    // exact element descriptor.
    switch (out_ty.?) {
        .bit, .array => {
            const out_ex = try gen.typeNode(io, wo, out_final);
            result = try pb.cast(out_ex, result);
        },
        else => {},
    }
    if (result != pb.len() - 1) {
        _ = try pb.identity(result);
    }

    const data = try gen.finalData(zctx, io, wo);
    pb.setData(data);
    const anyprog = try pb.flush(io, wo);

    // Static analysis: the table program is validated like any other proc
    // program, against the input/output descriptors it was compiled with.
    const ctx: myc.ProgCtx = .{ .proc = .{ .in = in_final, .out = out_final } };
    var analysis_store = AnalysisStore{ .ro = ro, .wo = zctx.wo };
    const rw = analysis_store.rw();
    var fail: myc.CheckFail = undefined;
    _ = analyzer.checkReport(io, rw, ctx, anyprog, &fail) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return e;
    };

    return try makeProcValue(io, wo, in_final, out_final, anyprog, proc_input_flag);
}

/// compileLutExpr compiles a LUT in a value position. An expected Proc type
/// supplies the table's input and output types; with no expected type both
/// sides are inferred from the cases.
fn compileLutExpr(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    _ = scope;
    var in_at: ?myc.AnyType = null;
    var out_at: ?myc.AnyType = null;
    if (expected) |exp| {
        switch (classifyExpected(exp)) {
            .any => {},
            .bitwidth => return error.CannotInfer,
            .other => {
                if (std.meta.activeTag(exp) != .proc) return error.CannotInfer;
                in_at = exp.proc.in;
                out_at = exp.proc.out;
            },
        }
    }
    const proc_value = try compileLut(gen.ro, gen.zctx, io, wo, gen.alloc, diags, gen.ab, node, gen.values, gen.builtins, gen.file_scope, gen.macros, gen.asts, gen.analyzer, in_at, out_at, gen.mvm);
    const ty = try typeFromAnyType(gen.alloc, io, gen.ro, proc_value._type);
    return .{ .node = try gen.refConst(io, proc_value), .bits = null, .ty = ty };
}

/// compileAdd lowers `(add a b)` to an apply of the add32 accelerator
/// Proc to Product[a, b] (their concat). Both operands must be statically
/// known Array[Bit, n] values with the same n, and for now n must be 32:
/// a wider add has no lowering yet, and a narrower one is rejected too
/// (the operands are not Array[Bit, 32] as declared). The result is
/// statically Array[Bit, 32].
pub fn compileAdd(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    _ = .{ io, wo, gen, scope, diags, node };
    // Literal operands are widened to B32 so `(add 1 2)` compiles;
    // non-literals keep their natural width and are checked below.
    const b32 = try bitWidthTy(io, wo, 32);
    const a = try compileArgSoft(io, wo, gen, scope, diags, children[1], b32);
    const b = try compileArgSoft(io, wo, gen, scope, diags, children[2], b32);
    if (a.bits == null or b.bits == null or a.bits.? != b.bits.?) return error.AddTypeMismatch;
    const width = a.bits.?;
    if (width != 32) return error.AddWidthUnsupported;

    // The add32 accelerator program, built (and written) to the output
    // store at compile time: Proc[Product[Array[Bit, 32], Array[Bit, 32]],
    // Array[Bit, 32]]. The VM accelerates applies whose program is
    // bit-equal to Accels.add32.prog, so this apply runs the native
    // wrapping add; the same blob is now in the store, so a VM without the
    // accelerator can still load and interpret the full-adder program.
    // TODO(accelerators): buildFullAdder is a temporary spore-local copy of
    // mvm.accelerators.buildFullAdder, which is not ported to the new VM yet.
    const adder_prog = try full_adder.buildFullAdder(io, wo);
    const PT = myc.Proc(myc.Product(&.{ u32, u32 }), u32);
    const proc_ty = try zmyc.deriveAnyType(PT, io, wo);
    const proc_node = try gen.addConst(tightBytes(PT, &PT{ .prog = adder_prog }), proc_ty);

    const a_unit = try wrapCellAsUnit(io, wo, gen, a.node, try bitWidthTy(io, wo, 32));
    const b_unit = try wrapCellAsUnit(io, wo, gen, b.node, try bitWidthTy(io, wo, 32));
    const both = try gen.pb.concat(a_unit, b_unit);
    const result: Code = .{
        .node = try gen.pb.apply(proc_node, both),
        .bits = @as(?u16, 32),
        .ty = try bitWidthTy(io, wo, 32),
    };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// BitShape is the static shape of a bit-valued expression: the leaf Bit, or
/// a bit string of `bits` bits (an Array[Bit, n]).
const BitShape = union(enum) {
    bit,
    bits: u32,
};

/// bitShape classifies a static type as a bit value: the leaf Bit or an
/// Array[Bit, n]. Null for anything else (unknown or non-bit types).
fn bitShape(ty: ?myc.DynType) ?BitShape {
    const t = ty orelse return null;
    return switch (t) {
        .bit => .bit,
        .array => |a| if (a.elem.type2.code == .BIT) .{ .bits = a.len } else null,
        else => null,
    };
}

/// xorShapesAgree reports whether two operand shapes can be xored: both leaf
/// Bits, or bit strings of equal width. A leaf Bit and a width-1 bit string
/// hold the same bit, so they agree.
fn xorShapesAgree(a: BitShape, b: BitShape) bool {
    return switch (a) {
        .bit => switch (b) {
            .bit => true,
            .bits => |n| n == 1,
        },
        .bits => |n| switch (b) {
            .bit => n == 1,
            .bits => |m| n == m,
        },
    };
}

/// compileXor lowers `(xor a b)`. The operands must match: two leaf Bits, or
/// two bit strings of the same width (error.XorTypeMismatch otherwise). An
/// expected bit type (Bit or Array[Bit, n]) types literal operands and picks
/// the result shape, so a width-1 result is a Bit or a B1 according to its
/// context; without one, a leaf operand makes the result a Bit and two bit
/// strings broadcast to their width.
pub fn compileXor(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    const bit_ty: myc.DynType = .{ .bit = .{} };
    const exp_bit: ?myc.DynType = if (expected) |e| switch (classifyExpected(e)) {
        .bitwidth => e,
        else => null,
    } else null;

    // Literal operands follow the expected bit type when there is one, then
    // the first operand's type; non-literals keep their own types.
    const a = try compileArgSoft(io, wo, gen, scope, diags, children[1], exp_bit orelse try bitWidthTy(io, wo, 1));
    const b = try compileArgSoft(io, wo, gen, scope, diags, children[2], a.ty orelse exp_bit);

    const a_shape = bitShape(a.ty) orelse return error.XorTypeMismatch;
    const b_shape = bitShape(b.ty) orelse return error.XorTypeMismatch;
    if (!xorShapesAgree(a_shape, b_shape)) return error.XorTypeMismatch;

    // The result is as wide as the operands; it is a leaf Bit when the
    // expected type is Bit or a leaf operand is involved, and a bit string
    // otherwise.
    const width: u32 = switch (a_shape) {
        .bit => 1,
        .bits => |n| n,
    };
    const result_shape: BitShape = if (exp_bit) |e| (bitShape(e) orelse return error.XorTypeMismatch) else switch (a_shape) {
        .bit => .bit,
        .bits => |n| switch (b_shape) {
            .bit => .bit,
            .bits => .{ .bits = n },
        },
    };
    const result_width: u32 = switch (result_shape) {
        .bit => 1,
        .bits => |n| n,
    };
    if (result_width != width) return error.XorTypeMismatch;

    switch (result_shape) {
        .bit => {
            const code = Code{ .node = try bitXorNode(io, wo, gen, a.node, b.node), .bits = @as(?u16, 1), .ty = bit_ty };
            return conform(io, wo, gen, scope, diags, code, expected, node);
        },
        .bits => |n| {
            const out_ty = try bitWidthTy(io, wo, n);
            const out_at = try anyTypeFor(io, wo, out_ty);
            const out_ex = try gen.typeNode(io, wo, out_at);
            var bits: myc.Builder.Node = undefined;
            if (n == 0) {
                bits = try gen.imm(io, wo, 0, 0);
            } else {
                // Reinterpret each operand as the result array so SLOT can
                // index it: an operand's node may be a bit string whose static
                // type is an array but whose shape is a product.
                const in_ex = try gen.typeNode(io, wo, out_at);
                const a_arr = try gen.pb.cast(in_ex, a.node);
                const b_arr = try gen.pb.cast(in_ex, b.node);
                const nodes = try gen.alloc.alloc(myc.Builder.Node, n);
                defer gen.alloc.free(nodes);
                var k: u32 = 0;
                while (k < n) : (k += 1) {
                    const ai = try gen.pb.slot(a_arr, try gen.pb.indexConst(k));
                    const bi = try gen.pb.slot(b_arr, try gen.pb.indexConst(k));
                    // Wrap each element's xor in a unit Product so CONCAT
                    // joins Products, and the final CAST flattens the tree
                    // back into Array[Bit, n].
                    nodes[k] = try wrapCellAsUnit(io, wo, gen, try bitXorNode(io, wo, gen, ai, bi), bit_ty);
                }
                bits = try concatTree(gen, nodes);
            }
            const code = Code{ .node = try gen.pb.cast(out_ex, bits), .bits = @intCast(n), .ty = out_ty };
            return conform(io, wo, gen, scope, diags, code, expected, node);
        },
    }
}

/// bitXorNode lowers the xor of two 1-bit values to a MUX over the xor truth
/// table: the two units concatenate into a 2-bit Array[Bit, 2] selector whose
/// MUX table 0b0110 maps (a, b) to a xor b.
fn bitXorNode(io: std.Io, wo: stores.WO, gen: *Gen, a: myc.Builder.Node, b: myc.Builder.Node) anyerror!myc.Builder.Node {
    const bit_ty: myc.DynType = .{ .bit = .{} };
    const a_unit = try wrapCellAsUnit(io, wo, gen, a, bit_ty);
    const b_unit = try wrapCellAsUnit(io, wo, gen, b, bit_ty);
    const sel_bits = try gen.pb.concat(a_unit, b_unit);
    const sel_ex = try gen.typeNode(io, wo, try anyTypeFor(io, wo, try bitWidthTy(io, wo, 2)));
    const sel = try gen.pb.cast(sel_ex, sel_bits);
    const table = try gen.imm(io, wo, 4, 0b0110);
    return gen.pb.mux(table, sel);
}

// ----------------------------------------------------------------------
// #loop and #map
//
// Both lower to a finite-state-machine recursion built by buildRecurProc.
// The engine is an ordinary Proc whose input is a product carrying the
// runtime Proc values it needs, so recursion never requires a closure
// context. Nothing here adds an MVM instruction; when the VM gains LOOP,
// buildRecurProc is the single seam to replace.
// ----------------------------------------------------------------------

/// ProcOperand is a compiled Proc value: the program node that evaluates to
/// it at runtime and its Proc[...] AnyType descriptor. out_ty is an optional
/// more precise output type recovered from the operand's declared return
/// annotation: spore's Proc descriptors fall back to AnyValue for a bare
/// `B<n>` return (B32 and wider), but a `#loop`/`#map` needs the real type.
const ProcOperand = struct {
    node: myc.Builder.Node,
    at: myc.AnyType,
    out_at: ?myc.AnyType = null,
    out_ty: ?myc.DynType = null,
};

/// resolveProcOut recovers a proc's declared output type from its return-type
/// annotation. Unlike resolveRetType it also resolves `B<n>` symbols (B32 and
/// wider), which is exactly the case `#loop`/`#map` need. Macros expand first,
/// matching resolveRetType.
fn resolveProcOut(io: std.Io, wo: stores.WO, gen: *Gen, ret: ast_mod.Node) anyerror!?myc.DynType {
    var ast = ret;
    if (ret.tag == .SExpr) {
        if (try expandMacroSyntax(gen.ab, gen.macros, ret)) |e| {
            ast = e;
        }
    }
    switch (ast.tag) {
        .SExpr, .Symbol, .DotPair, .Prim => {},
        else => return null,
    }
    return resolveType(gen.alloc, io, wo, gen.ro, gen.file_scope, gen.asts, gen.ab.tree(), ast) catch null;
}

/// procWithOut returns `base` with its Proc descriptor's out replaced by
/// `out_at` (same runtime ref). spore's Proc descriptors fall back to AnyValue
/// for a bare `B<n>` return, but the static analyzer sizes an APPLY result
/// from the descriptor, so `#loop`/`#map` must record the real out. Returns
/// `base` unchanged when there is no override or it is not a Proc.
fn procWithOut(io: std.Io, wo: stores.WO, gen: *Gen, base: myc.AnyValue, out_at: ?myc.AnyType) anyerror!myc.AnyValue {
    const o = out_at orelse return base;
    const dyn = try gen.loadDynType(io, wo, base._type);
    if (std.meta.activeTag(dyn) != .proc) return base;
    var at = try anyTypeFor(io, wo, .{ .proc = .{ .in = dyn.proc.in, .out = o } });
    at.type2.data = base._type.type2.data;
    return .{ .ref = base.ref, ._type = at };
}

/// compileProcOperand compiles an expression that must evaluate to a Proc.
/// A bare Lambda is compiled as a non-capturing proc (kind .proc) so its
/// descriptor is statically known; any other expression is compiled normally
/// and must carry a statically-known Proc type. When the operand is a lambda
/// (literal or def'd), its declared return type is resolved separately so the
/// recorded constant's descriptor carries a precise out type even when
/// spore's own descriptor says AnyValue.
fn compileProcOperand(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node) anyerror!ProcOperand {
    var name_buf: [astx.symbol_name_buf_len]u8 = undefined;
    var tree = gen.ab.tree();
    const sym_name: ?[]const u8 = switch (tree.asUnion(node)) {
        .Symbol => |s| s,
        .DotPair => tree.symbolName(node, &name_buf),
        else => null,
    };
    const ret_ast: ?ast_mod.Node = switch (tree.asUnion(node)) {
        .Lambda => tree.lambda(node).out_type,
        .Symbol, .DotPair => if (sym_name) |s| (if (calleeLambda(gen.asts, s)) |lam| tree.lambda(lam).out_type else null) else null,
        else => null,
    };
    const out_ty: ?myc.DynType = if (ret_ast) |r| try resolveProcOut(io, wo, gen, r) else null;
    const out_at: ?myc.AnyType = if (out_ty) |t| try anyTypeFor(io, wo, t) else null;

    // Resolve the operand to a Proc or closure value when it is a lambda
    // literal or a named proc (a def, builtin, or imported symbol). A scope
    // binding (a runtime proc/closure-typed parameter) is left to compileAST:
    // its annotation already carries a real descriptor.
    tree = gen.ab.tree();
    switch (tree.asUnion(node)) {
        .Lambda => {
            const code = try compileLambdaExpr(io, wo, gen, scope, diags, node, null, .auto);
            const at = try anyTypeFor(io, wo, code.ty orelse return error.ExpectedProcType);
            return .{ .node = code.node, .at = at, .out_at = out_at, .out_ty = out_ty };
        },
        .Symbol, .DotPair => {
            var base: ?myc.AnyValue = null;
            if (sym_name) |s| {
                if (scope.get(s) == null) {
                    base = gen.builtins.get(s) orelse gen.values.get(s);
                    if (base == null) {
                        if (gen.file_scope.get(s)) |v| {
                            if (v._type.type2.code == .PROC or v._type.type2.code == .DISTINCT) base = v;
                        }
                    }
                }
            }
            if (base) |b| {
                const corrected = try procWithOut(io, wo, gen, b, out_at);
                return .{ .node = try gen.refConst(io, corrected), .at = corrected._type, .out_at = out_at, .out_ty = out_ty };
            }
        },
        else => {},
    }

    const code = try compileAST(io, wo, gen, scope, diags, node, null);
    const ty = code.ty orelse return error.ExpectedProcType;
    const tag = std.meta.activeTag(ty);
    if (tag != .proc and !(tag == .distinct and try myccanon.isClosure(ty.distinct))) return error.ExpectedProcType;
    return .{ .node = code.node, .at = try anyTypeFor(io, wo, ty), .out_at = out_at, .out_ty = out_ty };
}

/// ProcParts is a Proc or closure operand decomposed for `#loop`/`#map`: the
/// user-visible input `In` and output, plus whether the operand is a closure
/// (whose bound context must be supplied at each application). For a closure
/// `in_at`/`in_ty` describe the user In, not the inner proc's
/// `Product[Ctx, In]`.
const ProcParts = struct {
    in_at: myc.AnyType,
    out_at: myc.AnyType,
    in_ty: myc.DynType,
    out_ty: myc.DynType,
    closure: bool = false,
    ctx_at: ?myc.AnyType = null,
    ctx_ty: ?myc.DynType = null,
};

fn procParts(io: std.Io, wo: stores.WO, gen: *Gen, op: ProcOperand) anyerror!ProcParts {
    const dyn = try gen.loadDynType(io, wo, op.at);
    switch (dyn) {
        .proc => |p| {
            const out_at = op.out_at orelse p.out;
            const out_ty = op.out_ty orelse try typeFromAnyType(gen.alloc, io, gen.ro, out_at);
            return .{
                .in_at = p.in,
                .out_at = out_at,
                .in_ty = try typeFromAnyType(gen.alloc, io, gen.ro, p.in),
                .out_ty = out_ty,
            };
        },
        .distinct => |d| {
            if (!try myccanon.isClosure(d)) return error.ExpectedProcType;
            const parts = (try closurePartsAt(io, wo, gen, d)) orelse return error.ExpectedProcType;
            return .{
                .in_at = parts.in_at,
                .out_at = parts.out_at,
                .in_ty = parts.in_ty,
                .out_ty = parts.out_ty,
                .closure = true,
                .ctx_at = parts.ctx_at,
                .ctx_ty = parts.ctx_ty,
            };
        },
        else => return error.ExpectedProcType,
    }
}

/// applyOperand applies a compiled `#loop`/`#map` operand to `arg` in a fresh
/// Gen (the recursion engines): a bare proc takes `arg` as its In; a closure
/// takes `Product[Ctx, arg]`, using the engine input's field 0 when it is a
/// closure value.
pub fn applyOperand(ng: *Gen, io: std.Io, wo: stores.WO, fn_node: myc.Builder.Node, fn_at: myc.AnyType, arg: myc.Builder.Node) anyerror!myc.Builder.Node {
    const dyn = try ng.loadDynType(io, wo, fn_at);
    if (std.meta.activeTag(dyn) == .proc) return ng.pb.apply(fn_node, arg);
    if (std.meta.activeTag(dyn) != .distinct or !try myccanon.isClosure(dyn.distinct)) return error.ExpectedProcType;
    const parts = (try closurePartsAt(io, wo, ng, dyn.distinct)) orelse return error.ExpectedProcType;
    // Unpack the closure value: cast it to its Distinct base Product, then
    // field 0 is the bound context and field 1 the proc.
    const base_exemplar = try ng.typeNode(io, wo, dyn.distinct.base);
    const base = try ng.pb.cast(base_exemplar, fn_node);
    const ctx_cell = try ng.pb.field(base, try ng.pb.indexConst(0));
    const proc_cell = try ng.pb.field(base, try ng.pb.indexConst(1));
    const ctx_unit = try wrapCellAsUnit(io, wo, ng, ctx_cell, parts.ctx_ty);
    const arg_unit = try wrapCellAsUnit(io, wo, ng, arg, parts.in_ty);
    const joined = try ng.pb.concat(ctx_unit, arg_unit);
    const exemplar = try ng.typeNode(io, wo, parts.proc_in_at);
    const input = try ng.pb.cast(exemplar, joined);
    return ng.pb.apply(proc_cell, input);
}

/// concatTree bit-joins nodes left-to-right as a balanced binary tree, so the
/// CONCAT nesting depth is logarithmic in the number of leaves.
fn concatTree(gen: *Gen, nodes: []const myc.Builder.Node) anyerror!myc.Builder.Node {
    const buf = try gen.alloc.alloc(myc.Builder.Node, nodes.len);
    defer gen.alloc.free(buf);
    @memcpy(buf, nodes);
    var len = buf.len;
    while (len > 1) {
        var w: usize = 0;
        var k: usize = 0;
        while (k + 1 < len) : (k += 2) {
            buf[w] = try gen.pb.concat(buf[k], buf[k + 1]);
            w += 1;
        }
        if (k < len) {
            buf[w] = buf[k];
            w += 1;
        }
        len = w;
    }
    return buf[0];
}

/// wrapUnitAt wraps a node in a unit Product[declared], loading the declared
/// type from `at`. mycelium's CONCAT only joins Products (or same-element
/// Arrays), so every non-Product cell packed into an engine's input product is
/// wrapped here; a later CAST to the enclosing product flattens it away.
fn wrapUnitAt(io: std.Io, wo: stores.WO, gen: *Gen, node: myc.Builder.Node, at: myc.AnyType) anyerror!myc.Builder.Node {
    const ty = try typeFromAnyType(gen.alloc, io, gen.ro, at);
    return wrapCellAsUnit(io, wo, gen, node, ty);
}

/// add32Node applies the add32 accelerator Proc to two B32 operands, matching
/// compileAdd's lowering. Each operand is wrapped and CONCAT'd into the
/// proc's Product[B32, B32] input.
fn add32Node(gen: *Gen, io: std.Io, wo: stores.WO, a: myc.Builder.Node, b: myc.Builder.Node) anyerror!myc.Builder.Node {
    // TODO(accelerators): spore-local copy; see compileAdd.
    const adder_prog = try full_adder.buildFullAdder(io, wo);
    const PT = myc.Proc(myc.Product(&.{ u32, u32 }), u32);
    const proc_ty = try zmyc.deriveAnyType(PT, io, wo);
    const proc_node = try gen.addConst(tightBytes(PT, &PT{ .prog = adder_prog }), proc_ty);
    const b32 = try bitWidthTy(io, wo, 32);
    const a_unit = try wrapCellAsUnit(io, wo, gen, a, b32);
    const b_unit = try wrapCellAsUnit(io, wo, gen, b, b32);
    const both = try gen.pb.concat(a_unit, b_unit);
    return gen.pb.apply(proc_node, both);
}

/// RecurBodyFn emits a recursion engine's body from its INPUT node, returning
/// the result node. `in_at` is the engine input's type descriptor, needed to
/// CAST the next iteration's input; `out_at` is the engine output's type
/// descriptor, needed to CAST the recursion's result back to the output
/// shape. The cast matters for the VM typechecker: in a dead COND arm a SELF
/// apply is shaped by its *input* type, which the engine's packed input
/// product would otherwise leak into the result.
const RecurBodyFn = fn (*Gen, std.Io, stores.WO, myc.Builder.Node, myc.AnyType, myc.AnyType) anyerror!myc.Builder.Node;

/// buildRecurProc compiles a self-recursive Proc[in -> out]. It is the shared
/// engine for `#loop` and `#map` over a List. The body is emitted by
/// `body_fn` in a fresh Gen/Builder, then static-checked and flushed.
fn buildRecurProc(io: std.Io, wo: stores.WO, outer: *Gen, in_at: myc.AnyType, out_at: myc.AnyType, out_ty: myc.DynType, comptime body_fn: RecurBodyFn) anyerror!myc.AnyValue {
    // Heap-allocate the builder: a max-size Builder is 4 MiB, and a stack
    // frame that big can overflow the compiler's worker-thread stack.
    const pb = try outer.alloc.create(myc.Builder);
    defer outer.alloc.destroy(pb);
    pb.* = myc.Builder.init(outer.alloc);
    defer pb.deinit();
    var ng = Gen.init(outer.alloc, pb, outer.ab, outer.values, outer.builtins, outer.file_scope, outer.macros, outer.zctx, outer.asts, outer.ro, outer.analyzer);
    ng.mvm = outer.mvm;
    ng.ret_ty = out_ty;
    defer ng.deinit();

    const input_node = try pb.input();
    const body = try body_fn(&ng, io, wo, input_node, in_at, out_at);
    if (body != pb.len() - 1) {
        _ = try pb.identity(body);
    }

    const data = try ng.finalData(ng.zctx, io, wo);
    pb.setData(data);
    const anyprog = try pb.flush(io, wo);

    const ctx: myc.ProgCtx = .{ .proc = .{ .in = in_at, .out = out_at } };
    var analysis_store = AnalysisStore{ .ro = ng.ro, .wo = ng.zctx.wo };
    const rw = analysis_store.rw();
    var fail: myc.CheckFail = undefined;
    _ = ng.analyzer.checkReport(io, rw, ctx, anyprog, &fail) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return e;
    };

    return try makeProcValue(io, wo, in_at, out_at, anyprog, proc_input_flag);
}

/// loopRecurBody emits `state := cond(shouldRun(state), self(transition(state)), state)`
/// for a loop engine whose input is { shouldRun, transition, state }.
fn loopRecurBody(ng: *Gen, io: std.Io, wo: stores.WO, input: myc.Builder.Node, in_at: myc.AnyType, out_at: myc.AnyType) anyerror!myc.Builder.Node {
    const in_dyn = try ng.loadDynType(io, wo, in_at);
    const should_run = try ng.pb.field(input, try ng.pb.indexConst(0));
    const transition = try ng.pb.field(input, try ng.pb.indexConst(1));
    const state = try ng.pb.field(input, try ng.pb.indexConst(2));
    const gate = try applyOperand(ng, io, wo, should_run, in_dyn.product[0], state);
    // Guard the transition apply on the gate: a transition must not run (nor a
    // partial transition fault) once shouldRun is false.
    const next = try ng.pb.cond(gate, try applyOperand(ng, io, wo, transition, in_dyn.product[1], state));
    // A proc descriptor's out may be AnyValue (e.g. a bare B32 return), so
    // re-cast the transition result to T before it is CONCAT'd.
    const t_ex = try ng.typeNode(io, wo, out_at);
    const next_t = try ng.pb.cast(t_ex, next);
    const sr_unit = try wrapUnitAt(io, wo, ng, should_run, in_dyn.product[0]);
    const tr_unit = try wrapUnitAt(io, wo, ng, transition, in_dyn.product[1]);
    const pair = try ng.pb.concat(sr_unit, tr_unit);
    const next_unit = try wrapUnitAt(io, wo, ng, next_t, out_at);
    const joined = try ng.pb.concat(pair, next_unit);
    const exemplar = try ng.typeNode(io, wo, in_at);
    const rec_in = try ng.pb.cast(exemplar, joined);
    const rec = try ng.pb.apply(try ng.pb.selfNode(), rec_in);
    const on_true = try ng.pb.cond(gate, rec);
    const on_false = try ng.pb.condNot(gate, state);
    return ng.pb.unite(on_true, on_false);
}

/// listMapRecurBody emits the list-map loop over an engine input
/// { mapFn, src, out, i }: it appends mapFn(src[i]) to `out` and advances i
/// while i != len(src).
fn listMapRecurBody(ng: *Gen, io: std.Io, wo: stores.WO, input: myc.Builder.Node, in_at: myc.AnyType, out_at: myc.AnyType) anyerror!myc.Builder.Node {
    const in_dyn = try ng.loadDynType(io, wo, in_at);
    const map_fn = try ng.pb.field(input, try ng.pb.indexConst(0));
    const src = try ng.pb.field(input, try ng.pb.indexConst(1));
    const out = try ng.pb.field(input, try ng.pb.indexConst(2));
    const i = try ng.pb.field(input, try ng.pb.indexConst(3));
    const src_ty = try ng.loadDynType(io, wo, in_dyn.product[1]);
    if (src_ty != .list) return error.MapUnsupportedContainer;
    const len = try ng.listLenNode(io, wo, src, src_ty);
    const done = try ng.pb.eq(i, len);
    const elem = try ng.pb.listSlot(src, i);
    // Guard the mapping apply on !done: on the final iteration `elem` is the
    // out-of-range zero cell, and applying the proc to it could fault (e.g. a
    // string concat dereferencing a null ref).
    const mapped = try ng.pb.condNot(done, try applyOperand(ng, io, wo, map_fn, in_dyn.product[0], elem));
    // The map proc's declared out is corrected to the element type F (see
    // procWithOut), so `mapped` is already typed F; no re-cast is needed.
    const list_dyn = try ng.loadDynType(io, wo, out_at);
    if (std.meta.activeTag(list_dyn) != .list) return error.ExpectedProcType;
    const out2 = try ng.pb.listAppend(out, mapped);
    const i_next = try add32Node(ng, io, wo, i, try ng.imm(io, wo, 32, 1));
    const fn_unit = try wrapUnitAt(io, wo, ng, map_fn, in_dyn.product[0]);
    const src_unit = try wrapUnitAt(io, wo, ng, src, in_dyn.product[1]);
    const out_unit = try wrapUnitAt(io, wo, ng, out2, out_at);
    const i_unit = try wrapUnitAt(io, wo, ng, i_next, in_dyn.product[3]);
    const c0 = try ng.pb.concat(fn_unit, src_unit);
    const c1 = try ng.pb.concat(c0, out_unit);
    const c2 = try ng.pb.concat(c1, i_unit);
    const exemplar = try ng.typeNode(io, wo, in_at);
    const rec_in = try ng.pb.cast(exemplar, c2);
    const rec = try ng.pb.apply(try ng.pb.selfNode(), rec_in);
    const on_recurse = try ng.pb.condNot(done, rec);
    const on_base = try ng.pb.cond(done, out);
    return ng.pb.unite(on_recurse, on_base);
}

/// listFilterRecurBody emits the list-filter loop over an engine input
/// { predFn, src, out, i }: while i != len(src) it appends src[i] to `out`
/// only when pred(src[i]) is 1, then advances i.
fn listFilterRecurBody(ng: *Gen, io: std.Io, wo: stores.WO, input: myc.Builder.Node, in_at: myc.AnyType, out_at: myc.AnyType) anyerror!myc.Builder.Node {
    const in_dyn = try ng.loadDynType(io, wo, in_at);
    const pred_fn = try ng.pb.field(input, try ng.pb.indexConst(0));
    const src = try ng.pb.field(input, try ng.pb.indexConst(1));
    const out = try ng.pb.field(input, try ng.pb.indexConst(2));
    const i = try ng.pb.field(input, try ng.pb.indexConst(3));
    const src_ty = try ng.loadDynType(io, wo, in_dyn.product[1]);
    if (src_ty != .list) return error.FilterUnsupportedContainer;
    const len = try ng.listLenNode(io, wo, src, src_ty);
    const done = try ng.pb.eq(i, len);
    const elem = try ng.pb.listSlot(src, i);
    // Guard the predicate apply on !done: on the final iteration `elem` is the
    // out-of-range zero cell, and applying the predicate to it could fault.
    const keep = try ng.pb.condNot(done, try applyOperand(ng, io, wo, pred_fn, in_dyn.product[0], elem));
    // The list's element descriptor is the source list's (filter preserves the
    // element type), so `elem` is already typed E; no re-cast is needed.
    const list_dyn = try ng.loadDynType(io, wo, out_at);
    if (std.meta.activeTag(list_dyn) != .list) return error.FilterUnsupportedContainer;
    const appended = try ng.pb.condNot(done, try ng.pb.listAppend(out, elem));
    // out2 = keep ? appended : out, selected bitwise since both are List[E].
    const out2 = try ng.pb.unite(try ng.pb.cond(keep, appended), try ng.pb.condNot(keep, out));
    const i_next = try add32Node(ng, io, wo, i, try ng.imm(io, wo, 32, 1));
    const fn_unit = try wrapUnitAt(io, wo, ng, pred_fn, in_dyn.product[0]);
    const src_unit = try wrapUnitAt(io, wo, ng, src, in_dyn.product[1]);
    const out_unit = try wrapUnitAt(io, wo, ng, out2, out_at);
    const i_unit = try wrapUnitAt(io, wo, ng, i_next, in_dyn.product[3]);
    const c0 = try ng.pb.concat(fn_unit, src_unit);
    const c1 = try ng.pb.concat(c0, out_unit);
    const c2 = try ng.pb.concat(c1, i_unit);
    const exemplar = try ng.typeNode(io, wo, in_at);
    const rec_in = try ng.pb.cast(exemplar, c2);
    const rec = try ng.pb.apply(try ng.pb.selfNode(), rec_in);
    const on_recurse = try ng.pb.condNot(done, rec);
    const on_base = try ng.pb.cond(done, out);
    return ng.pb.unite(on_recurse, on_base);
}

/// concatListNodes concatenates two List[T] values a and b by packing them as
/// an Array[List[T], 2] and lowering to LIST_CONCAT. It mirrors the list
/// lowering `#concat` uses, for `#flatten` over a List of Lists.
fn concatListNodes(io: std.Io, wo: stores.WO, gen: *Gen, list_ty: myc.DynType, list_at: myc.AnyType, a: myc.Builder.Node, b: myc.Builder.Node) anyerror!myc.Builder.Node {
    const a_unit = try wrapCellAsUnit(io, wo, gen, a, list_ty);
    const b_unit = try wrapCellAsUnit(io, wo, gen, b, list_ty);
    const joined = try gen.pb.concat(a_unit, b_unit);
    const arr_at = try myc.AnyType.init(myc.ArrayType, io, wo, .{ .elem = list_at, .len = 2 });
    const type_node = try gen.typeNode(io, wo, arr_at);
    const cells = try gen.pb.cast(type_node, joined);
    return gen.pb.listConcat(cells);
}

/// listFlattenRecurBody emits the list-flatten loop over an engine input
/// { src, out, i }: while i != len(src) it concatenates src[i] onto `out`,
/// then advances i.
fn listFlattenRecurBody(ng: *Gen, io: std.Io, wo: stores.WO, input: myc.Builder.Node, in_at: myc.AnyType, out_at: myc.AnyType) anyerror!myc.Builder.Node {
    const in_dyn = try ng.loadDynType(io, wo, in_at);
    const src = try ng.pb.field(input, try ng.pb.indexConst(0));
    const out = try ng.pb.field(input, try ng.pb.indexConst(1));
    const i = try ng.pb.field(input, try ng.pb.indexConst(2));
    const src_ty = try ng.loadDynType(io, wo, in_dyn.product[0]);
    if (src_ty != .list) return error.FlattenUnsupported;
    const len = try ng.listLenNode(io, wo, src, src_ty);
    const done = try ng.pb.eq(i, len);
    const list_dyn = try ng.loadDynType(io, wo, out_at);
    if (std.meta.activeTag(list_dyn) != .list) return error.FlattenUnsupported;
    // LIST_CONCAT is not effectful, so the bytecode compiler does not skip it
    // in a false COND arm: it always runs and reads each list's ref. On the
    // final iteration `listSlot` is out of range and yields the zero cell,
    // whose ref must not be dereferenced, so substitute a valid empty List[T].
    const raw_inner = try ng.pb.listSlot(src, i);
    const empty = try ng.buildListValue(io, wo, try ng.imm(io, wo, 0, 0), 0, list_dyn.list.elem);
    const inner = try ng.pb.unite(try ng.pb.cond(done, empty), try ng.pb.condNot(done, raw_inner));
    const merged = try concatListNodes(io, wo, ng, list_dyn, out_at, out, inner);
    const i_next = try add32Node(ng, io, wo, i, try ng.imm(io, wo, 32, 1));
    const src_unit = try wrapUnitAt(io, wo, ng, src, in_dyn.product[0]);
    const out_unit = try wrapUnitAt(io, wo, ng, merged, out_at);
    const i_unit = try wrapUnitAt(io, wo, ng, i_next, in_dyn.product[2]);
    const c0 = try ng.pb.concat(src_unit, out_unit);
    const c1 = try ng.pb.concat(c0, i_unit);
    const exemplar = try ng.typeNode(io, wo, in_at);
    const rec_in = try ng.pb.cast(exemplar, c1);
    const rec = try ng.pb.apply(try ng.pb.selfNode(), rec_in);
    const on_recurse = try ng.pb.condNot(done, rec);
    const on_base = try ng.pb.cond(done, out);
    return ng.pb.unite(on_recurse, on_base);
}

/// compileLoop lowers `(#loop init shouldRun transition)`: an FSM that starts
/// at `init: T`, consults `shouldRun: Proc[T, Bit]` before each step, and
/// applies `transition: Proc[T, T]` while it holds. It evaluates to the final
/// T. Codegen builds a recursive Proc[T, T] and applies it to `init`; the
/// runtime Procs are packed into the engine input, so their values may be
/// dynamic as long as their types are known at compile time.
pub fn compileLoop(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    if (children.len != 4) return error.LoopArity;
    const should_run = try compileProcOperand(io, wo, gen, scope, diags, children[2]);
    const transition = try compileProcOperand(io, wo, gen, scope, diags, children[3]);
    const sr = try procParts(io, wo, gen, should_run);
    const tr = try procParts(io, wo, gen, transition);

    // T is transition's domain and codomain; shouldRun must be Proc[T, Bit].
    const T_at = tr.in_at;
    const T_ty = tr.in_ty;
    if (!typesMatch(sr.in_ty, T_ty)) return error.LoopProcMismatch;
    if (std.meta.activeTag(sr.out_ty) != .bit) return error.LoopProcMismatch;
    if (!typesMatch(tr.out_ty, T_ty)) return error.LoopProcMismatch;

    // init is the loop's seed; compiling it against T widens literals.
    const init = try compileArgSoft(io, wo, gen, scope, diags, children[1], T_ty);

    // The engine's input is { shouldRun, transition, state }.
    const fields = try gen.alloc.allocWithOptions(myc.AnyType, 3, std.mem.Alignment.@"1", null);
    defer gen.alloc.free(fields);
    fields[0] = should_run.at;
    fields[1] = transition.at;
    fields[2] = T_at;
    const in_ty: myc.DynType = .{ .product = fields };
    const in_at = try anyTypeFor(io, wo, in_ty);

    const engine = try buildRecurProc(io, wo, gen, in_at, T_at, T_ty, loopRecurBody);

    const sr_unit = try wrapUnitAt(io, wo, gen, should_run.node, should_run.at);
    const tr_unit = try wrapUnitAt(io, wo, gen, transition.node, transition.at);
    const pair = try gen.pb.concat(sr_unit, tr_unit);
    const init_unit = try wrapUnitAt(io, wo, gen, init.node, T_at);
    const joined = try gen.pb.concat(pair, init_unit);
    const exemplar = try gen.typeNode(io, wo, in_at);
    const engine_in = try gen.pb.cast(exemplar, joined);
    const result: Code = .{
        .node = try gen.pb.apply(try gen.refConst(io, engine), engine_in),
        .bits = dynTypeBits(T_ty),
        .ty = T_ty,
    };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// compileMap lowers `(#map container fn)`. The container's type must be a
/// known-size Array or a List. An Array lowers to an inline
/// MAP_ENTER/MAP_EXIT loop scope that applies `fn` to the element; a List
/// lowers to a loop that walks the list and appends each mapped element,
/// using the same recursive engine as `#loop`.
pub fn compileMap(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    if (children.len != 3) return error.MapArity;
    const raw = try compileAST(io, wo, gen, scope, diags, children[1], null);
    const cont_ty = raw.ty orelse return error.MapUnsupportedContainer;
    // Materialize the container through an identity proc so its node carries
    // its Array/List type at the MVM level: a literal container is a CAST,
    // which the bytecode compiler aliases to its raw (product-typed) bit value.
    const container = try materialize(io, wo, gen, raw);
    switch (cont_ty) {
        .array => |arr| return compileMapArray(io, wo, gen, scope, diags, node, container, arr.elem, arr.len, children, expected),
        .list => |list| return compileMapList(io, wo, gen, scope, diags, node, container, try anyTypeFor(io, wo, cont_ty), list.elem, children, expected),
        else => return error.MapUnsupportedContainer,
    }
}

/// compileFilter lowers `(#filter list pred)`. The container's type must be a
/// List; the predicate is a Proc[Elem, Bit] and the result is a List[Elem]
/// containing only the elements it accepted. Like `#map` over a List it uses
/// the recursive engine, but appends conditionally.
pub fn compileFilter(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    if (children.len != 3) return error.FilterArity;
    const raw = try compileAST(io, wo, gen, scope, diags, children[1], null);
    const cont_ty = raw.ty orelse return error.FilterUnsupportedContainer;
    if (cont_ty != .list) return error.FilterUnsupportedContainer;
    // Materialize the container through an identity proc so its node carries
    // its List type at the MVM level (a literal container is a CAST, which the
    // bytecode compiler aliases to its raw bit value).
    const container = try materialize(io, wo, gen, raw);
    return compileFilterList(io, wo, gen, scope, diags, node, container, try anyTypeFor(io, wo, cont_ty), cont_ty.list.elem, children, expected);
}

/// compileFlatten lowers `(#flatten container)`. An Array[Array[T, m], n]
/// flattens to an Array[T, n*m] (built as a concat tree); a List[List[T]]
/// flattens to a List[T] (built by a loop that concats each inner list).
pub fn compileFlatten(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    if (children.len != 2) return error.FlattenArity;
    const raw = try compileAST(io, wo, gen, scope, diags, children[1], null);
    const cont_ty = raw.ty orelse return error.FlattenUnsupported;
    switch (cont_ty) {
        .array => |arr| {
            const inner = try gen.loadDynType(io, wo, arr.elem);
            if (inner != .array) return error.FlattenUnsupported;
            // Materialize the container through an identity proc so its node
            // carries its Array type at the MVM level.
            const container = try materialize(io, wo, gen, raw);
            return compileFlattenArray(io, wo, gen, scope, diags, node, container, arr.len, inner.array.elem, inner.array.len, expected);
        },
        .list => |list| {
            const inner = try gen.loadDynType(io, wo, list.elem);
            if (inner != .list) return error.FlattenUnsupported;
            const container = try materialize(io, wo, gen, raw);
            return compileFlattenList(io, wo, gen, scope, diags, node, container, try anyTypeFor(io, wo, cont_ty), inner.list.elem, expected);
        },
        else => return error.FlattenUnsupported,
    }
}

/// compileFlattenArray lowers `#flatten` over an Array[Array[T, m], n] to an
/// Array[T, n*m]. Every inner array has the same static element type and
/// length, so the result is a balanced concat tree of the inner slots,
/// re-cast to the wider array.
fn compileFlattenArray(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, container: Code, n: u32, elem_at: myc.AnyType, m: u32, expected: ?myc.DynType) anyerror!Code {
    const total = std.math.mul(u32, n, m) catch return error.FlattenUnsupported;
    const out_ty: myc.DynType = .{ .array = .{ .elem = elem_at, .len = total } };
    const out_at = try anyTypeFor(io, wo, out_ty);
    const inner_at = try anyTypeFor(io, wo, .{ .array = .{ .elem = elem_at, .len = m } });

    var bits: myc.Builder.Node = undefined;
    if (n == 0) {
        bits = try gen.imm(io, wo, 0, 0);
    } else {
        const nodes = try gen.alloc.alloc(myc.Builder.Node, n);
        defer gen.alloc.free(nodes);
        var k: u32 = 0;
        while (k < n) : (k += 1) {
            const slot = try gen.pb.slot(container.node, try gen.pb.indexConst(k));
            nodes[k] = try wrapUnitAt(io, wo, gen, slot, inner_at);
        }
        bits = try concatTree(gen, nodes);
    }
    const exemplar = try gen.typeNode(io, wo, out_at);
    const result: Code = .{ .node = try gen.pb.cast(exemplar, bits), .ty = out_ty };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// compileFlattenList lowers `#flatten` over a List[List[T]] to a List[T] by
/// folding each inner list into an accumulator with LIST_CONCAT, using the
/// same recursive engine as `#map`/`#filter`.
fn compileFlattenList(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, container: Code, list_at: myc.AnyType, elem_at: myc.AnyType, expected: ?myc.DynType) anyerror!Code {
    const out_ty: myc.DynType = .{ .list = .{ .elem = elem_at } };
    const out_at = try anyTypeFor(io, wo, out_ty);

    // The engine's input is { src, out, i }.
    const fields = try gen.alloc.allocWithOptions(myc.AnyType, 3, std.mem.Alignment.@"1", null);
    defer gen.alloc.free(fields);
    fields[0] = list_at;
    fields[1] = out_at;
    fields[2] = try anyTypeFor(io, wo, try bitWidthTy(io, wo, 32));
    const in_ty: myc.DynType = .{ .product = fields };
    const in_at = try anyTypeFor(io, wo, in_ty);

    // Seed the accumulator with an empty List[T] and the index 0.
    const empty = try gen.buildListValue(io, wo, try gen.imm(io, wo, 0, 0), 0, elem_at);
    const zero = try gen.imm(io, wo, 32, 0);

    const engine = try buildRecurProc(io, wo, gen, in_at, out_at, out_ty, listFlattenRecurBody);

    const src_unit = try wrapUnitAt(io, wo, gen, container.node, list_at);
    const out_unit = try wrapUnitAt(io, wo, gen, empty, out_at);
    const zero_unit = try wrapUnitAt(io, wo, gen, zero, fields[2]);
    const c0 = try gen.pb.concat(src_unit, out_unit);
    const c1 = try gen.pb.concat(c0, zero_unit);
    const exemplar = try gen.typeNode(io, wo, in_at);
    const engine_in = try gen.pb.cast(exemplar, c1);
    const result: Code = .{
        .node = try gen.pb.apply(try gen.refConst(io, engine), engine_in),
        .ty = out_ty,
    };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// compileZip lowers `(#zip a b fn)`: two Arrays of equal, statically-known
/// length are walked in lockstep, `fn` is applied to each element pair
/// (packed as the Product of the element types), and the results are
/// collected into an Array of the proc's declared output type. The walk is
/// unrolled because the VM's array loop visits one container at a time.
pub fn compileZip(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    if (children.len != 4) return error.ZipArity;
    const a_raw = try compileAST(io, wo, gen, scope, diags, children[1], null);
    const b_raw = try compileAST(io, wo, gen, scope, diags, children[2], null);
    const a_ty = a_raw.ty orelse return error.ZipUnsupportedContainer;
    const b_ty = b_raw.ty orelse return error.ZipUnsupportedContainer;
    if (std.meta.activeTag(a_ty) != .array or std.meta.activeTag(b_ty) != .array) return error.ZipUnsupportedContainer;
    if (a_ty.array.len != b_ty.array.len) return error.ZipLengthMismatch;
    const n = a_ty.array.len;

    // Materialize both containers through identity procs so their nodes
    // carry the Array type the slots read from.
    const a = try materialize(io, wo, gen, a_raw);
    const b = try materialize(io, wo, gen, b_raw);

    const zip_fn = try compileProcOperand(io, wo, gen, scope, diags, children[3]);
    const fp = try procParts(io, wo, gen, zip_fn);
    // The proc's declared input must be the product of the two element
    // types. typesMatch is the compiler's coarse model, so a same-shape but
    // different-typed product is caught later by the analyzer's APPLY check.
    const pair_fields = try gen.alloc.allocWithOptions(myc.AnyType, 2, std.mem.Alignment.@"1", null);
    defer gen.alloc.free(pair_fields);
    pair_fields[0] = a_ty.array.elem;
    pair_fields[1] = b_ty.array.elem;
    if (!typesMatch(fp.in_ty, myc.DynType{ .product = pair_fields })) return error.ZipElemMismatch;

    const pair_ex = try gen.typeNode(io, wo, fp.in_at);
    var bits: myc.Builder.Node = undefined;
    if (n == 0) {
        bits = try gen.imm(io, wo, 0, 0);
    } else {
        const nodes = try gen.alloc.alloc(myc.Builder.Node, @intCast(n));
        defer gen.alloc.free(nodes);
        for (0..n) |i| {
            const sa = try gen.pb.slot(a.node, try gen.pb.indexConst(@intCast(i)));
            const sb = try gen.pb.slot(b.node, try gen.pb.indexConst(@intCast(i)));
            const pair = try gen.pb.concat(
                try wrapUnitAt(io, wo, gen, sa, a_ty.array.elem),
                try wrapUnitAt(io, wo, gen, sb, b_ty.array.elem),
            );
            const pair_node = try gen.pb.cast(pair_ex, pair);
            const mapped = try applyOperand(gen, io, wo, zip_fn.node, zip_fn.at, pair_node);
            // CONCAT joins Products or same-element Arrays, so each result is
            // packed as a unit Product[R] (flattened away by the array cast).
            nodes[i] = try wrapUnitAt(io, wo, gen, mapped, fp.out_at);
        }
        bits = try concatTree(gen, nodes);
    }

    const out_ty: myc.DynType = .{ .array = .{ .elem = fp.out_at, .len = n } };
    const out_arr_ex = try gen.typeNode(io, wo, try anyTypeFor(io, wo, out_ty));
    const result: Code = .{ .node = try gen.pb.cast(out_arr_ex, bits), .ty = out_ty };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// materialize wraps `code` in an application of an identity Proc of the same
/// type. It returns `code` unchanged when its type is not statically known.
/// The wrapper is needed because a CAST node is an alias for its raw bit
/// value in the MVM bytecode, so a cast Array/List loses its type; the
/// APPLY result carries the identity proc's declared type instead.
fn materialize(io: std.Io, wo: stores.WO, gen: *Gen, code: Code) anyerror!Code {
    const ty = code.ty orelse return code;
    const at = try anyTypeFor(io, wo, ty);
    const idp = try identityProcValue(io, wo, gen, at);
    return .{ .node = try gen.pb.apply(try gen.refConst(io, idp), code.node), .bits = code.bits, .ty = ty };
}

/// identityProcValue builds a Proc[T, T] whose program returns its input.
fn identityProcValue(io: std.Io, wo: stores.WO, gen: *Gen, at: myc.AnyType) anyerror!myc.AnyValue {
    // The identity program is a single INPUT instruction; a small
    // stack-backed FixedBufferAllocator keeps the builder off the compiler's
    // heap without a giant stack frame.
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var pb = myc.Builder.init(fba.allocator());
    defer pb.deinit();
    _ = try pb.input();
    const P = myc.Product(&.{});
    const data = try zmyc.makeAnyValueCtx(gen.zctx, P, io, P{ .data = .{} });
    pb.setData(data);
    const anyprog = try pb.flush(io, wo);
    return try makeProcValue(io, wo, at, at, anyprog, proc_input_flag);
}

/// compileMapArray lowers `#map` over an Array to a MAP_ENTER/MAP_EXIT loop
/// scope: MAP_ENTER yields each element, the scope body applies `fn` to it,
/// and MAP_EXIT gathers the results into an Array. The scope is compiled
/// once, so the array length is not unrolled into the instruction stream.
fn compileMapArray(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, container: Code, elem_at: myc.AnyType, n: u32, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    const map_fn = try compileProcOperand(io, wo, gen, scope, diags, children[2]);
    const fp = try procParts(io, wo, gen, map_fn);
    const elem_ty = try typeFromAnyType(gen.alloc, io, gen.ro, elem_at);
    if (!typesMatch(fp.in_ty, elem_ty)) return error.MapElemMismatch;

    const elem = try gen.pb.mapEnter(container.node);
    const res = try applyOperand(gen, io, wo, map_fn.node, map_fn.at, elem);
    // Re-cast the result to F: the proc descriptor's out may be AnyValue,
    // while MAP_EXIT's element type is the scope body's static type.
    const f_ex = try gen.typeNode(io, wo, fp.out_at);
    const mapped = try gen.pb.mapExit(try gen.pb.cast(f_ex, res));

    const out_ty: myc.DynType = .{ .array = .{ .elem = fp.out_at, .len = n } };
    const result: Code = .{ .node = mapped, .ty = out_ty };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

fn compileMapList(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, container: Code, list_at: myc.AnyType, elem_at: myc.AnyType, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    const map_fn = try compileProcOperand(io, wo, gen, scope, diags, children[2]);
    const fp = try procParts(io, wo, gen, map_fn);
    const elem_ty = try typeFromAnyType(gen.alloc, io, gen.ro, elem_at);
    if (!typesMatch(fp.in_ty, elem_ty)) return error.MapElemMismatch;

    const out_ty: myc.DynType = .{ .list = .{ .elem = fp.out_at } };
    const out_at = try anyTypeFor(io, wo, out_ty);

    // The engine's input is { mapFn, src, out, i }.
    const fields = try gen.alloc.allocWithOptions(myc.AnyType, 4, std.mem.Alignment.@"1", null);
    defer gen.alloc.free(fields);
    fields[0] = map_fn.at;
    fields[1] = list_at;
    fields[2] = out_at;
    fields[3] = try anyTypeFor(io, wo, try bitWidthTy(io, wo, 32));
    const in_ty: myc.DynType = .{ .product = fields };
    const in_at = try anyTypeFor(io, wo, in_ty);

    // Seed the accumulator with an empty List[F] and the index 0.
    const empty = try gen.buildListValue(io, wo, try gen.imm(io, wo, 0, 0), 0, fp.out_at);
    const zero = try gen.imm(io, wo, 32, 0);

    const engine = try buildRecurProc(io, wo, gen, in_at, out_at, out_ty, listMapRecurBody);

    const fn_unit = try wrapUnitAt(io, wo, gen, map_fn.node, map_fn.at);
    const src_unit = try wrapUnitAt(io, wo, gen, container.node, list_at);
    const out_unit = try wrapUnitAt(io, wo, gen, empty, out_at);
    const zero_unit = try wrapUnitAt(io, wo, gen, zero, fields[3]);
    const c0 = try gen.pb.concat(fn_unit, src_unit);
    const c1 = try gen.pb.concat(c0, out_unit);
    const c2 = try gen.pb.concat(c1, zero_unit);
    const exemplar = try gen.typeNode(io, wo, in_at);
    const engine_in = try gen.pb.cast(exemplar, c2);
    const result: Code = .{
        .node = try gen.pb.apply(try gen.refConst(io, engine), engine_in),
        .ty = out_ty,
    };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

fn compileFilterList(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, container: Code, list_at: myc.AnyType, elem_at: myc.AnyType, children: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    const pred_fn = try compileProcOperand(io, wo, gen, scope, diags, children[2]);
    const fp = try procParts(io, wo, gen, pred_fn);
    const elem_ty = try typeFromAnyType(gen.alloc, io, gen.ro, elem_at);
    if (!typesMatch(fp.in_ty, elem_ty)) return error.FilterElemMismatch;
    if (std.meta.activeTag(fp.out_ty) != .bit) return error.FilterPredicateMismatch;

    // Filtering preserves the element type; only the length changes.
    const out_ty: myc.DynType = .{ .list = .{ .elem = elem_at } };
    const out_at = try anyTypeFor(io, wo, out_ty);

    // The engine's input is { predFn, src, out, i }.
    const fields = try gen.alloc.allocWithOptions(myc.AnyType, 4, std.mem.Alignment.@"1", null);
    defer gen.alloc.free(fields);
    fields[0] = pred_fn.at;
    fields[1] = list_at;
    fields[2] = out_at;
    fields[3] = try anyTypeFor(io, wo, try bitWidthTy(io, wo, 32));
    const in_ty: myc.DynType = .{ .product = fields };
    const in_at = try anyTypeFor(io, wo, in_ty);

    // Seed the accumulator with an empty List[E] and the index 0.
    const empty = try gen.buildListValue(io, wo, try gen.imm(io, wo, 0, 0), 0, elem_at);
    const zero = try gen.imm(io, wo, 32, 0);

    const engine = try buildRecurProc(io, wo, gen, in_at, out_at, out_ty, listFilterRecurBody);

    const fn_unit = try wrapUnitAt(io, wo, gen, pred_fn.node, pred_fn.at);
    const src_unit = try wrapUnitAt(io, wo, gen, container.node, list_at);
    const out_unit = try wrapUnitAt(io, wo, gen, empty, out_at);
    const zero_unit = try wrapUnitAt(io, wo, gen, zero, fields[3]);
    const c0 = try gen.pb.concat(fn_unit, src_unit);
    const c1 = try gen.pb.concat(c0, out_unit);
    const c2 = try gen.pb.concat(c1, zero_unit);
    const exemplar = try gen.typeNode(io, wo, in_at);
    const engine_in = try gen.pb.cast(exemplar, c2);
    const result: Code = .{
        .node = try gen.pb.apply(try gen.refConst(io, engine), engine_in),
        .ty = out_ty,
    };
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// erasureParam reports whether a declared parameter type erases a passing
/// value into a real AnyValue cell: an AnyValue slot (or an unresolvable/
/// opaque one, whose descriptor falls back to opaque_) has a fixed
/// 544-bit cell layout instead of a native width, so a concrete argument must
/// be erased (post + type tag) to match it.
fn erasureParam(ty: myc.DynType) bool {
    return switch (ty) {
        .any_value, .opaque_ => true,
        else => false,
    };
}

/// compileApply lowers `(f a b)` into an APPLY of the referenced Proc to
/// an input cast as Product[Ctx, In] with Ctx implicitly empty. When
/// the head resolves to an Array or List binding, the call is a container
/// access/assignment instead (see compileContainerCall). The result of a
/// Proc apply is dynamic, so only an `any` expected type is provable.
/// compileClosureApply lowers a call of a closure value: it extracts the
/// stored context and inner proc from the closure's `Product[Ctx, Proc]` base,
/// packs the user arguments as `In`, and applies the proc to
/// `Product[Ctx, In]`. The context bound at closure creation is used, so a
/// closure may be called anywhere it is passed or returned.
pub fn compileClosureApply(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, closure_node: myc.Builder.Node, parts: ClosurePartsAt, expected: ?myc.DynType, kind: ApplyKind) anyerror!Code {
    const nargs = children.len - 1;
    if (nargs > MaxParams) return error.TooManyParameters;

    // The closure's user-visible input is `In`. A single parameter's In is the
    // parameter cell itself; a multi-parameter In is the product of params.
    var arg_types: []align(1) const myc.AnyType = undefined;
    var arg_single: [1]myc.AnyType align(1) = undefined;
    const fields: []align(1) const myc.AnyType = switch (parts.in_ty) {
        .product => |fs| fs,
        else => blk: {
            arg_single[0] = parts.in_at;
            break :blk arg_single[0..];
        },
    };
    if (fields.len != nargs) return error.TooManyParameters;
    arg_types = fields;

    var nodes: [MaxParams]myc.Builder.Node = undefined;
    for (children[1..], 0..) |arg, i| {
        const field_ty = try gen.loadDynType(io, wo, arg_types[i]);
        // An AnyValue/opaque slot is not a hint: compiling the argument against
        // it would implicitly erase a literal. Compile at the natural type and
        // require an explicit `#anyValue` below.
        const arg_exp: ?myc.DynType = if (erasureParam(field_ty)) null else field_ty;
        var a = try compileArgSoft(io, wo, gen, scope, diags, arg, arg_exp);
        if (erasureParam(field_ty)) {
            if (a.ty) |at| {
                // No implicit erasure: a concrete value must be wrapped with
                // `#anyValue` before it reaches an AnyValue slot.
                if (!erasureParam(at)) return error.AnyValueRequired;
            } else {
                a.node = try wrapCellAsUnit(io, wo, gen, a.node, .{ .any_value = .{} });
            }
        } else if (a.ty) |at| {
            if (!typesMatch(at, field_ty)) return error.ApplyArgTypeMismatch;
        }
        nodes[i] = a.node;
    }

    // Build the flat In value.
    const in_node = if (nargs == 1) nodes[0] else if (nargs == 0) blk: {
        const ex = try gen.typeNode(io, wo, parts.in_at);
        break :blk try gen.pb.cast(ex, try gen.imm(io, wo, 0, 0));
    } else blk: {
        var acc = try gen.pb.concat(try wrapCellAsUnit(io, wo, gen, nodes[0], try gen.loadDynType(io, wo, arg_types[0])), try wrapCellAsUnit(io, wo, gen, nodes[1], try gen.loadDynType(io, wo, arg_types[1])));
        for (2..nargs) |i| acc = try gen.pb.concat(acc, try wrapCellAsUnit(io, wo, gen, nodes[i], try gen.loadDynType(io, wo, arg_types[i])));
        break :blk acc;
    };

    // Extract the bound context and the inner proc from the closure value by
    // casting it to its Distinct base Product.
    const base_exemplar = try gen.typeNode(io, wo, parts.base_at);
    const base = try gen.pb.cast(base_exemplar, closure_node);
    const ctx_cell = try gen.pb.field(base, try gen.pb.indexConst(0));
    const proc_cell = try gen.pb.field(base, try gen.pb.indexConst(1));

    // Input = Product[Ctx, In].
    const ctx_unit = try wrapCellAsUnit(io, wo, gen, ctx_cell, parts.ctx_ty);
    const in_unit = try wrapCellAsUnit(io, wo, gen, in_node, parts.in_ty);
    const joined = try gen.pb.concat(ctx_unit, in_unit);
    const exemplar = try gen.typeNode(io, wo, parts.proc_in_at);
    const input = try gen.pb.cast(exemplar, joined);

    const result = try emitApply(io, wo, gen, kind, proc_cell, input, dynTypeBits(parts.out_ty), parts.out_ty);
    return conform(io, wo, gen, scope, diags, result, expected, node);
}

/// compileApply lowers `(f a b)` into an APPLY of the referenced Proc or
/// closure; `kind == .brace` (the `#brace` form) lowers to BRACE_APPLY
/// instead, producing Sum[Out, AnyValue]. When the head resolves to an Array
/// or List binding, the call is a container access/assignment instead (see
/// compileContainerCall). The result of a Proc apply is dynamic, so only an
/// `any` expected type is provable.
pub fn compileApply(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, expected: ?myc.DynType, kind: ApplyKind) anyerror!Code {
    // A macro call in expression position expands to its body, which is
    // then compiled normally (so nested macro calls and prim forms expand).
    // A `#brace` callee is not expanded: BRACE_APPLY needs the proc value,
    // not its body.
    if (kind == .apply) {
        if (try expandMacroCall(io, wo, gen, diags, node)) |expanded| {
            return compileAST(io, wo, gen, scope, diags, expanded, expected);
        }
    }
    if (children.len < 1) return error.UnsupportedBody;
    // A head that is not a plain/qualified symbol is an arbitrary expression
    // whose value is called: a Product/Sum/Array/List in head position reads a
    // field/case/slot (e.g. `((#base st) 0)`), replacing the old `#field`.
    switch (children[0].tag) {
        .Symbol, .DotPair => {},
        else => {
            if (children.len >= 2) {
                const head_code = try compileAST(io, wo, gen, scope, diags, children[0], null);
                if (isClosureType(io, gen, head_code.ty)) {
                    const parts = (try closurePartsAt(io, wo, gen, head_code.ty.?.distinct)) orelse return error.NotAProc;
                    return compileClosureApply(io, wo, gen, scope, diags, node, children, head_code.node, parts, expected, kind);
                }
                if (try compileContainerCall(io, wo, gen, scope, diags, node, children, head_code, expected)) |code| return code;
            }
            return error.NotAProc;
        },
    }
    // The call head may be a bare or qualified symbol (`ns.get`).
    var head_buf: [astx.symbol_name_buf_len]u8 = undefined;
    const head = switch (gen.ab.tree().asUnion(children[0])) {
        .Symbol => |s| s,
        .DotPair => gen.ab.tree().symbolName(children[0], &head_buf) orelse return error.UnsupportedBody,
        else => unreachable,
    };
    if (scope.get(head)) |callee_code| {
        if (isClosureType(io, gen, callee_code.ty)) {
            const parts = (try closurePartsAt(io, wo, gen, callee_code.ty.?.distinct)) orelse return error.NotAProc;
            return compileClosureApply(io, wo, gen, scope, diags, node, children, callee_code.node, parts, expected, kind);
        }
        if (try compileContainerCall(io, wo, gen, scope, diags, node, children, callee_code, expected)) |code| return code;
    }
    // A def'd or imported container (a List, Array, Product, or Sum) called
    // with an index/slot: `(xs i)` accesses element i. These values live in
    // the values/builtins indexes or the file scope, not as Codes in the
    // lexical scope, so synthesize a Code from the constant and let
    // compileContainerCall lower the access. A Proc triggers a normal apply
    // (compileContainerCall returns null for a non-container type).
    if (children.len >= 2) {
        if (gen.values.get(head) orelse gen.file_scope.get(head)) |v| {
            if (typeFromAnyType(gen.alloc, io, gen.ro, v._type)) |t| {
                switch (t) {
                    .array, .list, .product, .sum => {
                        const code = Code{ .node = try gen.refConst(io, v), .bits = dynTypeBits(t), .ty = t };
                        if (try compileContainerCall(io, wo, gen, scope, diags, node, children, code, expected)) |c| return c;
                    },
                    else => {},
                }
            } else |_| {}
        }
    }
    // Resolve the callee as a plain function: a primitive/def'd Proc in
    // the builtin or values indexes, or an imported symbol (`ns.get`)
    // dumped into the file's scope by dumpPackage. Container values (an
    // imported array/list/product/sum) are not plain functions; those use
    // compileContainerCall, so only a Proc-typed scope value qualifies.
    var callee: ?myc.AnyValue = gen.builtins.get(head) orelse gen.values.get(head);
    if (callee == null) {
        if (gen.file_scope.get(head)) |v| {
            if (v._type.type2.code == .PROC or v._type.type2.code == .DISTINCT) callee = v;
        }
    }
    if (callee == null) {
        diags.setDetail(error.UndefinedSymbol, "undefined symbol '{s}'", .{head});
        return error.UndefinedSymbol;
    }
    const callee_v = callee.?;

    // Resolve the callee's Proc descriptor: the descriptor's in/out are
    // the source of truth for argument types. A def'd lambda in another
    // package (whose AST is unavailable here) carries the same descriptor,
    // so cross-package call sites pack arguments against it too.
    const callee_dyn = try gen.loadDynType(io, wo, callee_v._type);
    if (std.meta.activeTag(callee_dyn) == .distinct and try myccanon.isClosure(callee_dyn.distinct)) {
        const parts = (try closurePartsAt(io, wo, gen, callee_dyn.distinct)) orelse return error.NotAProc;
        return compileClosureApply(io, wo, gen, scope, diags, node, children, try gen.refConst(io, callee_v), parts, expected, kind);
    }
    if (callee_dyn != .proc) return error.NotAProc;
    const pd = callee_dyn.proc;
    const out_ty: ?myc.DynType = try typeFromAnyType(gen.alloc, io, gen.ro, pd.out);
    const out_bits = if (out_ty) |t| dynTypeBits(t) else null;

    // Newline and Comment nodes are layout between arguments.
    const la = try literalItems(gen.alloc, children[1..]);
    defer gen.alloc.free(la.all);
    const args_ast = la.kept;
    const nargs = args_ast.len;
    if (nargs > MaxParams) return error.TooManyParameters;

    if (isProcInput(callee_v)) {
        return conform(io, wo, gen, scope, diags, try compileProcApply(io, wo, gen, scope, diags, head, callee_v, pd.in, nargs, args_ast, out_bits, out_ty, kind), expected, node);
    }

    // A closure-shaped callee: the input is Product[Ctx, In] with Ctx the
    // closure context (empty at a call site). The user-visible arguments
    // are passed as In, exactly as before; a def'd lambda supplies declared
    // parameter types to nudge literal widths.
    const param_types = calleeParamTypes(gen.alloc, io, wo, gen.ro, gen.asts, gen.ab.tree(), head);
    var args: [MaxParams]myc.Builder.Node = undefined;
    var arg_codes: [MaxParams]Code = undefined;
    for (children[1..], 0..) |arg, i| {
        const preferred: ?myc.DynType = if (param_types) |pts| (if (i < pts.len and !erasureParam(pts[i] orelse .{ .opaque_ = .{} })) pts[i] else null) else null;
        const a = try compileArgSoft(io, wo, gen, scope, diags, arg, preferred);
        if (param_types) |pts| {
            if (i < pts.len and (pts[i] orelse null) != null and erasureParam(pts[i].?)) {
                // No implicit erasure into an AnyValue parameter.
                if (a.ty) |at| {
                    if (!erasureParam(at)) return error.AnyValueRequired;
                }
            }
        }
        args[i] = a.node;
        arg_codes[i] = a;
    }
    // The closure-shaped callee's declared input is Product[Ctx, In], so the
    // call-site input must be a two-field product [ctx, in]. Derive both field
    // descriptors from the callee so the context's shape matches exactly (an
    // empty context is the empty product `Product[]`, not a zero-bit array).
    const in_dyn = try typeFromAnyType(gen.alloc, io, gen.ro, pd.in);
    const DeclaredIn = struct { ctx: myc.AnyType, in: myc.AnyType };
    const decl: DeclaredIn = switch (in_dyn) {
        .product => |fs| if (fs.len >= 2)
            .{ .ctx = fs[0], .in = fs[1] }
        else
            .{ .ctx = try structAnyType(gen.alloc, io, wo, .product, &.{}), .in = pd.in },
        else => .{ .ctx = try structAnyType(gen.alloc, io, wo, .product, &.{}), .in = pd.in },
    };
    const ctx_wrap_at = try structAnyType(gen.alloc, io, wo, .product, &.{decl.ctx});
    const ctx_ex = try gen.typeNode(io, wo, ctx_wrap_at);
    const ctx_unit = try gen.pb.cast(ctx_ex, try gen.imm(io, wo, 0, 0));
    const in_node = if (nargs == 1)
        (try wrapCellAsUnit(io, wo, gen, args[0], arg_codes[0].ty orelse return error.CannotInfer))
    else if (nargs == 0) blk: {
        // Zero arguments: the callee's In is the empty product; cast an
        // empty cell typed as that declared In so it forms a single field.
        const in_wrap_at = try structAnyType(gen.alloc, io, wo, .product, &.{decl.in});
        const in_ex = try gen.typeNode(io, wo, in_wrap_at);
        break :blk try gen.pb.cast(in_ex, try gen.imm(io, wo, 0, 0));
    } else blk: {
        var acc = try gen.pb.concat(try wrapCellAsUnit(io, wo, gen, args[0], arg_codes[0].ty orelse return error.CannotInfer), try wrapCellAsUnit(io, wo, gen, args[1], arg_codes[1].ty orelse return error.CannotInfer));
        for (2..nargs) |i| acc = try gen.pb.concat(acc, try wrapCellAsUnit(io, wo, gen, args[i], arg_codes[i].ty orelse return error.CannotInfer));
        // Re-nest the flat parameter product: the closure's declared input
        // is Product[Ctx, In] with In the parameters product.
        if (argsFlatType(gen.alloc, io, wo, arg_codes[0..nargs])) |flat_at| {
            break :blk try wrapCellAsUnit(io, wo, gen, acc, try gen.loadDynType(io, wo, flat_at));
        }
        break :blk acc;
    };
    const input_node = try gen.pb.concat(ctx_unit, in_node);
    // 3+ arguments: the concat chain nests, but the callee FIELD-binds its
    // parameters flat. Cast the bits into a flat product of the callee's
    // declared parameter types so the binding resolves.
    if (nargs >= 3) {
        if (calleeFlatInput(io, wo, gen, head)) |flat| {
            const exemplar = try gen.typeNode(io, wo, flat);
            return conform(io, wo, gen, scope, diags, try emitApply(io, wo, gen, kind, try gen.refConst(io, callee_v), try gen.pb.cast(exemplar, input_node), out_bits, out_ty), expected, node);
        }
        // The callee's declaration (an imported closure: no parameter table
        // in this file) is unavailable, so shape the flat product from the
        // compiled arguments' static types.
        if (argsFlatType(gen.alloc, io, wo, arg_codes[0..nargs])) |flat| {
            const exemplar = try gen.typeNode(io, wo, flat);
            return conform(io, wo, gen, scope, diags, try emitApply(io, wo, gen, kind, try gen.refConst(io, callee_v), try gen.pb.cast(exemplar, input_node), out_bits, out_ty), expected, node);
        }
    }

    const callee_node = try gen.refConst(io, callee_v);
    return conform(io, wo, gen, scope, diags, try emitApply(io, wo, gen, kind, callee_node, input_node, out_bits, out_ty), expected, node);
}

/// emitApply emits the call of `callee_node` to `input_node` for `kind` and
/// types the result. APPLY yields the callee's declared out; BRACE_APPLY
/// yields Sum[Out, AnyValue], whose case 0 is the out and case 1 the panic
/// payload (so its static bit width is not tracked).
fn emitApply(io: std.Io, wo: stores.WO, gen: *Gen, kind: ApplyKind, callee_node: myc.Builder.Node, input_node: myc.Builder.Node, out_bits: ?u16, out_ty: ?myc.DynType) !Code {
    if (kind == .brace) {
        return .{
            .node = try gen.pb.braceApply(callee_node, input_node),
            .bits = null,
            .ty = try braceResultType(gen.alloc, io, wo, out_ty),
        };
    }
    return .{
        .node = try gen.pb.apply(callee_node, input_node),
        .bits = out_bits,
        .ty = out_ty,
    };
}

/// braceResultType builds the static result of a #brace call over a callee
/// with output `out_ty`: Sum[Out, AnyValue], case 0 the callee's result and
/// case 1 the panic payload. Null when the output is not statically known.
fn braceResultType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, out_ty: ?myc.DynType) !?myc.DynType {
    const out = out_ty orelse return null;
    const fields = try alloc.allocWithOptions(myc.AnyType, 2, std.mem.Alignment.@"1", null);
    fields[0] = try anyTypeFor(io, wo, out);
    fields[1] = try anyTypeFor(io, wo, .{ .any_value = .{} });
    return .{ .sum = fields };
}

/// compileProcApply compiles the descriptor-driven apply of a proc-shaped
/// callee: each argument is compiled against the callee's declared
/// parameter type (the `in` product's field, or the single parameter cell
/// of a one-argument proc). A statically-known argument type that
/// disagrees with the declared field type is an error (ApplyArgTypeMismatch);
/// a concrete value passed into an AnyValue (or opaque) slot is erased into
/// a real 544-bit AnyValue cell so the callee's input packing keeps the
/// declared width. The nested concat-built input of a 3+ argument call is
/// cast into the callee's flat `in` product, matching how the callee
/// FIELD-binds its parameters. The callee's declared lambda (when it is a
/// def in this file) is authoritative for its parameter count and
/// disambiguates a one-parameter proc whose single parameter is itself a
/// Product from a multi-parameter proc: for one declared parameter the
/// whole `in` descriptor is that parameter's type. Without the declaration
/// (an imported callee) the descriptor's product fields stand in.
pub fn compileProcApply(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, head: []const u8, callee_v: myc.AnyValue, in_descriptor: myc.AnyType, nargs: usize, args: []const ast_mod.Node, out_bits: ?u16, out_ty: ?myc.DynType, kind: ApplyKind) anyerror!Code {
    const in_ty = try typeFromAnyType(gen.alloc, io, gen.ro, in_descriptor);
    // The per-argument types: the callee's declared lambda (a def in this
    // file) is authoritative for its parameter count; a one-parameter
    // callee's input is the parameter cell itself, so a Product-typed input
    // descriptor is NOT a parameter list. Without the declaration (an
    // imported callee) the descriptor's product fields stand in.
    var arg_types: []align(1) const myc.AnyType = undefined;
    var arg_single: [1]myc.AnyType align(1) = undefined;
    if (calleeLambda(gen.asts, head)) |lam| {
        const tree = gen.ab.tree();
        const p = tree.inputs(tree.lambda(lam).input).len;
        if (p != nargs) return error.TooManyParameters;
        if (p <= 1) {
            arg_single[0] = in_descriptor;
            arg_types = arg_single[0..];
        } else {
            const fs: []align(1) const myc.AnyType = switch (in_ty) {
                .product => |fs| fs,
                else => return error.TooManyParameters,
            };
            if (fs.len != p) return error.TooManyParameters;
            arg_types = fs;
        }
    } else {
        const fields: []align(1) const myc.AnyType = switch (in_ty) {
            .product => |fs| fs,
            // A one-parameter proc's input is the parameter cell itself; a
            // zero-parameter proc's input is the empty product.
            else => blk: {
                arg_single[0] = in_descriptor;
                break :blk arg_single[0..];
            },
        };
        if (fields.len != nargs) return error.TooManyParameters;
        arg_types = fields;
    }

    var nodes: [MaxParams]myc.Builder.Node = undefined;
    var arg_codes: [MaxParams]Code = undefined;
    for (args, 0..) |arg, i| {
        const field_ty = try gen.loadDynType(io, wo, arg_types[i]);
        // An AnyValue/opaque slot is not a hint: compiling the argument against
        // it would implicitly erase a literal. Compile at the natural type and
        // require an explicit `#anyValue` below.
        const arg_exp: ?myc.DynType = if (erasureParam(field_ty)) null else field_ty;
        var a = try compileArgSoft(io, wo, gen, scope, diags, arg, arg_exp);
        if (erasureParam(field_ty)) {
            // AnyValue/opaque slot: there is no implicit erasure, so a
            // statically-known concrete value is an error and must be wrapped
            // with `#anyValue` at the call site. An argument with no
            // statically-known type (an untyped binding, itself an AnyValue
            // cell by the caller's declaration) is wrapped into a unit
            // Product[AnyValue] so it is a strict CONCAT operand.
            if (a.ty) |at| {
                if (!erasureParam(at)) return error.AnyValueRequired;
            } else {
                a.node = try wrapCellAsUnit(io, wo, gen, a.node, .{ .any_value = .{} });
            }
        } else if (a.ty) |at| {
            if (!isAnyFamily(at) and !typesMatch(at, field_ty)) return error.ApplyArgTypeMismatch;
        }
        nodes[i] = a.node;
        arg_codes[i] = a;
    }

    const in_node = if (nargs == 1)
        try coerceCellTyped(io, wo, gen, arg_codes[0], try gen.loadDynType(io, wo, arg_types[0]))
    else if (nargs == 0) blk: {
        // An empty input is the declared (empty) product value.
        const exemplar = try gen.typeNode(io, wo, in_descriptor);
        break :blk try gen.pb.cast(exemplar, try gen.imm(io, wo, 0, 0));
    } else blk: {
        var acc = try gen.pb.concat(try wrapCellAsUnitTyped(io, wo, gen, arg_codes[0], try gen.loadDynType(io, wo, arg_types[0])), try wrapCellAsUnitTyped(io, wo, gen, arg_codes[1], try gen.loadDynType(io, wo, arg_types[1])));
        for (2..nargs) |i| acc = try gen.pb.concat(acc, try wrapCellAsUnitTyped(io, wo, gen, arg_codes[i], try gen.loadDynType(io, wo, arg_types[i])));
        break :blk acc;
    };
    if (nargs >= 3) {
        const exemplar = try gen.typeNode(io, wo, in_descriptor);
        const input_node = try gen.pb.cast(exemplar, in_node);
        return emitApply(io, wo, gen, kind, try gen.refConst(io, callee_v), input_node, out_bits, out_ty);
    }
    return emitApply(io, wo, gen, kind, try gen.refConst(io, callee_v), in_node, out_bits, out_ty);
}

/// calleeFlatInput resolves a def'd callee's parameter table to the flat
/// Product descriptor of its declared parameter types, or null.
pub fn calleeFlatInput(io: std.Io, wo: stores.WO, gen: *Gen, head: []const u8) ?myc.AnyType {
    const lam = calleeLambda(gen.asts, head) orelse return null;
    const tree = gen.ab.tree();
    return flatParamType(gen.alloc, io, wo, gen.ro, gen.file_scope, gen.asts, gen.ab, gen.macros, tree, tree.inputs(tree.lambda(lam).input));
}

/// argsFlatType builds the flat Product descriptor from the compiled
/// argument types of a 3+ argument call, or null when any argument's
/// static type is unknown (the concat input then stays nested). It is the
/// fallback for an imported callee whose declaration is not in this file:
/// the arguments' natural widths match the callee's declared parameter
/// types, so casting the input to this shape lets the callee's FIELD
/// bindings slice the right cells.
pub fn argsFlatType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, codes: []const Code) ?myc.AnyType {
    if (codes.len < 3) return null;
    for (codes) |c| if (c.ty == null) return null;
    const fields = alloc.allocWithOptions(myc.AnyType, codes.len, std.mem.Alignment.@"1", null) catch return null;
    defer alloc.free(fields);
    for (codes, 0..) |c, i| {
        fields[i] = anyTypeFor(io, wo, c.ty.?) catch return null;
    }
    return structAnyType(alloc, io, wo, .product, fields) catch null;
}

/// compileContainerCall lowers call syntax on a statically-typed
/// container symbol. The callee's kind comes from its binding type; a
/// non-container callee returns null so the caller falls back to Proc
/// application:
///
///   (xs i)      Array/List element access (B32 index)
///   (xs i v)    Array slot assignment — a functional update
///   (p idx)     Product field access (B32 index)
///   (s idx)     Sum case access — a plain FIELD; the mvm faults when
///               the case is not active
///   (s)         WHICH — the active Sum case index as a B32 value
///   (st name)   Struct field access by name (compile-time resolved via
///               the StructDesc mark)
///   (u name)    TaggedUnion case access by name (SumInfo mark)
///
pub fn compileContainerCall(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, callee: Code, expected: ?myc.DynType) anyerror!?Code {
    const cont0 = callee.ty orelse return null;
    if (cont0 == .tree) {
        const view = try shapeView(io, wo, gen, cont0);
        switch (view.ty) {
            .product, .sum => {
                if (children.len == 1) {
                    if (view.ty != .sum) return null;
                    const which_node = try gen.pb.which(callee.node);
                    const code = Code{ .node = which_node, .bits = @as(?u16, 32), .ty = try bitWidthTy(io, wo, 32) };
                    return try conform(io, wo, gen, scope, diags, code, expected, node);
                }
                if (children.len != 2) return error.UnsupportedBody;
                const v = switch (gen.ab.tree().asUnion(children[1])) {
                    .Number => |n| try astx.parseInt(u16, n, 0),
                    else => return error.StaticIndexRequired,
                };
                const fields: []align(1) const myc.AnyType = switch (view.ty) {
                    .product => |fs| fs,
                    .sum => |cs| cs,
                    else => unreachable,
                };
                if (v >= fields.len) return error.FieldOutOfRange;
                return fieldAccessCodeCtx(io, wo, gen, scope, diags, node, callee, fields[v], @intCast(v), expected, view.binder);
            },
            else => return null,
        }
    }
    const cont = cont0;
    switch (cont) {
        .array, .list => {
            if (children.len == 1) return null;
            if (children.len > 3) return error.UnsupportedBody;
            return compileSlotCall(io, wo, gen, scope, diags, node, children, callee, cont, expected);
        },
        .product, .sum => {
            if (children.len == 1) {
                // Only sums have a tag; a product with no arguments is
                // not a container call and falls through.
                if (cont != .sum) return null;
                return try compileWhichCall(io, wo, gen, scope, diags, node, children, callee, expected);
            }
            if (children.len != 2) return error.UnsupportedBody;
            // A Product or Sum field/case index must be statically known:
            // the result's type is the indexed field's declared type. Sums
            // fault at runtime when the case is not active.
            const v = switch (gen.ab.tree().asUnion(children[1])) {
                .Number => |n| try astx.parseInt(u16, n, 0),
                else => return error.StaticIndexRequired,
            };
            const fields: []align(1) const myc.AnyType = switch (cont) {
                .product => |fs| fs,
                .sum => |cs| cs,
                else => unreachable,
            };
            if (v >= fields.len) return error.FieldOutOfRange;
            return fieldAccessCode(io, wo, gen, scope, diags, node, callee, fields[v], @intCast(v), expected);
        },
        .distinct => {
            // A Distinct is a Struct (Product base + StructDesc mark) or
            // a TaggedUnion (Sum base + SumInfo mark). Symbolic field/case
            // names use dot syntax (`st.field`); call syntax takes a
            // statically-known numeric index.
            const base = try gen.loadDynType(io, wo, cont.distinct.base);
            const fields: []align(1) const myc.AnyType = switch (base) {
                .product => |fs| fs,
                .sum => |cs| cs,
                else => return error.NoFieldNames,
            };
            if (children.len == 1) {
                // WHICH is only meaningful for a sum base.
                if (base != .sum) return null;
                return try compileWhichCall(io, wo, gen, scope, diags, node, children, callee, expected);
            }
            if (children.len != 2) return error.UnsupportedBody;
            const si = switch (gen.ab.tree().asUnion(children[1])) {
                .Number => |n| try astx.parseInt(u16, n, 0),
                else => return error.StaticIndexRequired,
            };
            if (si >= fields.len) return error.FieldOutOfRange;
            // The operand's static type is the Distinct; cast it to its base
            // Product/Sum first (mirroring opField), so FIELD sees a
            // statically-known container.
            const base_exemplar = try gen.typeNode(io, wo, cont.distinct.base);
            const base_node = try gen.pb.cast(base_exemplar, callee.node);
            const base_callee = Code{ .node = base_node, .ty = base };
            return fieldAccessCode(io, wo, gen, scope, diags, node, base_callee, fields[si], si, expected);
        },
        else => return null,
    }
}

/// fieldAccessCode lowers a field/case access to a FIELD with the
/// statically-resolved index. The result carries the field/case's
/// static type; for sums the mvm faults when the case is not active.
pub fn fieldAccessCode(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, callee: Code, field_at: myc.AnyType, si: u32, expected: ?myc.DynType) anyerror!?Code {
    return fieldAccessCodeCtx(io, wo, gen, scope, diags, node, callee, field_at, si, expected, null);
}

pub fn fieldAccessCodeCtx(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, callee: Code, field_at: myc.AnyType, si: u32, expected: ?myc.DynType, binder: ?myc.AnyType) anyerror!?Code {
    const field_ty = try gen.loadDynTypeCtx(io, wo, field_at, binder);
    const field_node = try gen.pb.field(callee.node, try gen.pb.indexConst(si));
    const code = Code{ .node = field_node, .bits = dynTypeBits(field_ty), .ty = field_ty };
    return (try conform(io, wo, gen, scope, diags, code, expected, node));
}

/// resolveMemberIndex resolves a field/case name against a Struct/TaggedUnion
/// Distinct's myccanon TypeInfo mark, returning its index. An unknown name
/// raises `unknown`; a Distinct whose mark is not a TypeInfo (so its fields
/// cannot be named) raises NoFieldNames.
fn resolveMemberIndex(io: std.Io, gen: *Gen, dt: myc.DistinctType, name: []const u8, unknown: anyerror) !u32 {
    const info = myccanon.getTypeInfo(io, gen.alloc, gen.ro, dt) catch |e| switch (e) {
        error.WrongTypeForTypeInfo => return error.NoFieldNames,
        else => return e,
    };
    defer myccanon.freeTypeInfo(gen.alloc, info);
    return info.fieldIndex(name) orelse unknown;
}

/// joinSegs writes the dotted form of `segs` into `buf`, returning the slice
/// or null when a segment is not a symbol or the buffer is too small.
fn joinSegs(tree: astx.Tree, segs: []const ast_mod.Node, buf: []u8) ?[]const u8 {
    var len: usize = 0;
    for (segs, 0..) |seg, i| {
        const text = tree.symbolText(seg) orelse return null;
        if (i != 0) {
            if (len == buf.len) return null;
            buf[len] = '.';
            len += 1;
        }
        if (text.len > buf.len - len) return null;
        @memcpy(buf[len..][0..text.len], text);
        len += text.len;
    }
    return buf[0..len];
}

/// compileTypeMemberAccess treats a dotted name as member access on a type
/// value: the longest prefix that resolves to a Struct, TaggedUnion, or Enum
/// type selects the type, and the remaining segments project through it.
/// A Struct or TaggedUnion member evaluates to an AnyType value of the
/// member's type (the same shape `#anyType` emits); an Enum member is the
/// named value of the enum. Returns null when no prefix names a type.
fn compileTypeMemberAccess(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, segs: []const ast_mod.Node, expected: ?myc.DynType) anyerror!?Code {
    const tree = gen.ab.tree();
    var prefix_end: usize = segs.len - 1;
    while (prefix_end >= 1) : (prefix_end -= 1) {
        var buf: [astx.symbol_name_buf_len]u8 = undefined;
        const name = joinSegs(tree, segs[0..prefix_end], &buf) orelse continue;
        const ty = sc.resolveTypeSym(gen.alloc, io, wo, gen.ro, gen.file_scope, gen.asts, tree, name) catch |e| switch (e) {
            error.InvalidTypeExpr => continue,
            else => return e,
        };
        return try projectTypeValue(io, wo, gen, scope, diags, node, ty, segs[prefix_end..], expected);
    }
    return null;
}

/// projectTypeValue walks `segs` as member names on the type `ty` and
/// returns the last member's value: an AnyType constant for a Struct or
/// TaggedUnion member, an enum value for an Enum member.
fn projectTypeValue(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, ty: myc.DynType, segs: []const ast_mod.Node, expected: ?myc.DynType) anyerror!Code {
    var cur = ty;
    for (segs, 0..) |seg, i| {
        const last = i + 1 == segs.len;
        if (cur != .distinct) return error.NoFieldNames;
        const d = cur.distinct;
        if (try myccanon.isEnum(io, gen.alloc, gen.ro, d)) {
            if (!last) return error.NoFieldNames;
            const name = gen.ab.tree().symbolText(seg) orelse return error.NoFieldNames;
            return compileEnumValue(io, wo, gen, scope, diags, node, d, name, expected);
        }
        const base_ty = try gen.loadDynType(io, wo, d.base);
        const fields: []align(1) const myc.AnyType = switch (base_ty) {
            .product => |fs| fs,
            .sum => |cs| cs,
            else => return error.NoFieldNames,
        };
        const unknown: anyerror = if (base_ty == .sum) error.UnionUnknownCase else error.StructUnknownField;
        const name = gen.ab.tree().symbolText(seg) orelse return error.NoFieldNames;
        const si = try resolveMemberIndex(io, gen, d, name, unknown);
        if (si >= fields.len) return unknown;
        if (last) {
            // The member's type, boxed as an AnyType value (like #anyType).
            const box_ty: myc.DynType = .{ .any_type = .{} };
            var member_at = fields[si];
            const box = try gen.addConst(tightBytes(myc.AnyType, &member_at), try anyTypeFor(io, wo, box_ty));
            const code: Code = .{ .node = box, .bits = null, .ty = box_ty };
            return conform(io, wo, gen, scope, diags, code, expected, node);
        }
        cur = try gen.loadDynType(io, wo, fields[si]);
    }
    return error.NoFieldNames;
}

/// compileDotAccess lowers a dotted value expression `base.field.field...`
/// where `base` is a value and each following segment symbolically names a
/// field of a Struct or a case of a TaggedUnion. Each access resolves the
/// name to a static index against the Distinct's TypeInfo mark and lowers to
/// a plain FIELD, so the result carries the member's static type. The base
/// resolves under its plain symbol name (a local, def, imported value, or
/// builtin); the joined name was already tried by the caller. A base that
/// names a *type* instead of a value takes the type-member path
/// (compileTypeMemberAccess).
pub fn compileDotAccess(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, parts: ast_mod.DotPair, expected: ?myc.DynType) anyerror!Code {
    // The nested DotPair folds left (`a.b.c` is `((a.b).c)`); flatten it to
    // its segments in order so each one can be resolved as a field/case name.
    var segs: std.ArrayList(ast_mod.Node) = .empty;
    defer segs.deinit(gen.alloc);
    try dotSegments(gen.alloc, gen.ab.tree(), node, &segs);
    if (segs.items.len < 2) return error.NoFieldNames;
    // A local binding shadows any package-level type of the same name, so it
    // always takes the value path.
    const first_name = gen.ab.tree().symbolText(segs.items[0]) orelse return error.NoFieldNames;
    if (scope.get(first_name) == null) {
        if (try compileTypeMemberAccess(io, wo, gen, scope, diags, node, segs.items, expected)) |code| return code;
    }
    const base_name = gen.ab.tree().symbolText(segs.items[0]) orelse return error.NoFieldNames;
    // The base resolves first. When it does not, the whole dotted name is
    // the useful context (the base alone is often just an import alias, not
    // a value in its own right), so replace the base's detail with the full
    // name.
    var cur = compileSymbolRef(io, wo, gen, scope, diags, segs.items[0], base_name, null) catch |e| {
        if (e == error.UndefinedSymbol) {
            var buf: [astx.symbol_name_buf_len]u8 = undefined;
            if (gen.ab.tree().joinDotPair(parts, &buf)) |full| {
                diags.setDetail(error.UndefinedSymbol, "undefined symbol '{s}'", .{full});
            }
        }
        return e;
    };
    for (segs.items[1..]) |seg| {
        const t = cur.ty orelse return error.NoFieldNames;
        if (t == .tree) {
            const view = try shapeView(io, wo, gen, t);
            const fields: []align(1) const myc.AnyType = switch (view.ty) {
                .product => |fs| fs,
                .sum => |cs| cs,
                else => return error.NoFieldNames,
            };
            const dt = view.distinct orelse return error.NoFieldNames;
            const unknown: anyerror = if (view.ty == .sum) error.UnionUnknownCase else error.StructUnknownField;
            const name = gen.ab.tree().symbolText(seg) orelse return error.NoFieldNames;
            const si = try resolveMemberIndex(io, gen, dt, name, unknown);
            if (si >= fields.len) return unknown;
            cur = (try fieldAccessCodeCtx(io, wo, gen, scope, diags, node, cur, fields[si], si, null, view.binder)) orelse return error.NoFieldNames;
            continue;
        }
        if (t != .distinct) return error.NoFieldNames;
        const base_ty = try gen.loadDynType(io, wo, t.distinct.base);
        const fields: []align(1) const myc.AnyType = switch (base_ty) {
            .product => |fs| fs,
            .sum => |cs| cs,
            else => return error.NoFieldNames,
        };
        const unknown: anyerror = if (base_ty == .sum) error.UnionUnknownCase else error.StructUnknownField;
        const name = gen.ab.tree().symbolText(seg) orelse return error.NoFieldNames;
        const si = try resolveMemberIndex(io, gen, t.distinct, name, unknown);
        if (si >= fields.len) return unknown;
        // FIELD sees a statically-known Product/Sum: cast the Distinct to it.
        const base_exemplar = try gen.typeNode(io, wo, t.distinct.base);
        const base_code = Code{ .node = try gen.pb.cast(base_exemplar, cur.node), .ty = base_ty };
        cur = (try fieldAccessCode(io, wo, gen, scope, diags, node, base_code, fields[si], si, null)) orelse return error.NoFieldNames;
    }
    return conform(io, wo, gen, scope, diags, cur, expected, node);
}

/// compileWhichCall lowers a zero-argument call on a Sum-typed (or
/// Distinct-of-Sum) symbol to WHICH: the active case index as a B32
/// value. Callers have verified the arity is exactly 1.
pub fn compileWhichCall(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, callee: Code, expected: ?myc.DynType) anyerror!?Code {
    _ = children;
    // WHICH extracts the active case index of a Sum. A Distinct (a tagged
    // union) is cast to its base Sum first; an erased operand has no
    // statically-known Sum to inspect, so it is rejected here rather than in
    // the checker.
    const x_node = if (callee.ty) |t| switch (t) {
        .distinct => blk: {
            const exemplar = try gen.typeNode(io, wo, t.distinct.base);
            break :blk try gen.pb.cast(exemplar, callee.node);
        },
        .sum => callee.node,
        else => return error.WhichNonSum,
    } else return error.WhichNonSum;
    const which_node = try gen.pb.which(x_node);
    const code = Code{ .node = which_node, .bits = @as(?u16, 32), .ty = try bitWidthTy(io, wo, 32) };
    return (try conform(io, wo, gen, scope, diags, code, expected, node));
}

/// compileSlotCall lowers array/list call syntax: `(xs i)` accesses the
/// i-th element and `(xs i v)` — arrays only — evaluates to a copy of
/// `xs` with slot i set to v (a functional update). The index is
/// compiled as a B32 value. The VM enforces index bounds and bit widths
/// at runtime.
pub fn compileSlotCall(io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.Node, children: []const ast_mod.Node, callee: Code, cont: myc.DynType, expected: ?myc.DynType) anyerror!?Code {
    const elem_at: myc.AnyType = switch (cont) {
        .array => |a| a.elem,
        .list => |l| l.elem,
        else => unreachable,
    };
    // Load the element type's structure to type the access result and
    // to type-check the assigned value.
    const elem = try gen.loadDynType(io, wo, elem_at);
    const idx = try compileAST(io, wo, gen, scope, diags, children[1], try bitWidthTy(io, wo, 32));
    if (children.len == 2) {
        // Access: (xs i) => T.
        const slot_node = switch (cont) {
            .array => try gen.pb.slot(callee.node, idx.node),
            .list => try gen.pb.listSlot(callee.node, idx.node),
            else => unreachable,
        };
        const code = Code{ .node = slot_node, .bits = dynTypeBits(elem), .ty = elem };
        return (try conform(io, wo, gen, scope, diags, code, expected, node));
    }
    // Assignment: (xs i v) evaluates to a copy of the container with
    // slot i set. Lists are immutable refs with no set lowering, so
    // only arrays support it.
    switch (cont) {
        .array => {},
        .list => return error.ListSetUnsupported,
        else => unreachable,
    }
    const value = try compileAST(io, wo, gen, scope, diags, children[2], elem);
    const updated = try gen.pb.setSlot(callee.node, idx.node, value.node);
    const code = Code{ .node = updated, .bits = callee.bits, .ty = cont };
    return (try conform(io, wo, gen, scope, diags, code, expected, node));
}

/// calleeLambda looks up a symbol's AST definition and returns the Lambda
/// node when the value is a bare Lambda. Returns null when the symbol is not
/// defined or is defined as something else.
pub fn calleeLambda(asts: *const AstIndex, head: []const u8) ?ast_mod.Node {
    const def = asts.get(head) orelse return null;
    if (def.node.tag != .Lambda) return null;
    return def.node;
}

/// calleeParamTypes resolves the declared parameter types of a def'd
/// lambda. The annotations resolve in the declaring file's scope, so a call
/// from another file sees the same types the declaring file compiled. Returns
/// null when the head is not a def'd lambda. The returned slice is allocated
/// from the page allocator (it outlives the gen).
pub fn calleeParamTypes(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, asts: *const AstIndex, tree: astx.Tree, head: []const u8) ?[]const ?myc.DynType {
    const def = asts.get(head) orelse return null;
    if (def.node.tag != .Lambda) return null;
    const lam = def.node;
    const params = tree.inputs(tree.lambda(lam).input);
    const page = alloc;
    const types = page.alloc(?myc.DynType, params.len) catch return null;
    for (params, types) |pair, *t| {
        t.* = resolveType(page, io, wo, ro, def.scope, asts, tree, pair[1]) catch null;
    }
    return types;
}

/// isSelfRef reports whether a node is the `self` symbol: a recursion's
/// apply target, which compiles to the SELF opcode.
pub fn isSelfRef(tree: astx.Tree, node: ast_mod.Node) bool {
    if (node.tag != .Symbol) return false;
    const s = tree.symbolText(node) orelse return false;
    return std.mem.eql(u8, s, "self");
}

/// isProcInput reports whether a compiled Proc value takes an In-only input
/// (no closure-context first parameter), as recorded by proc_input_flag.
pub fn isProcInput(v: myc.AnyValue) bool {
    return v._type.type2.code == .PROC and v._type.type2.data == proc_input_flag;
}

test "descriptorFor round-trips every DynType through staticTypeOfDescriptor" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const wo = store.wo();
    const rw = store.rw();
    const page = alloc;

    // The decoder allocates the per-variant field slices and loadType seeds an
    // arena that is intentionally never freed per call; scope them all here.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try anyTypeFor(io, wo, .{ .bit = .{} });
    const b32_at = try anyTypeFor(io, wo, .{ .array = .{ .elem = bit_at, .len = 32 } });

    const fields = try page.allocWithOptions(myc.AnyType, 2, std.mem.Alignment.@"1", null);
    defer page.free(fields);
    fields[0] = bit_at;
    fields[1] = b32_at;
    const prod_at = try structAnyType(alloc, io, wo, .product, fields);
    const sum_at = try structAnyType(alloc, io, wo, .sum, fields);

    const unit_av = try myc.AnyValue.init(myc.Unit, io, wo, myc.Unit{ .data = .{} });

    const variants = [_]myc.DynType{
        .{ .bit = .{} },
        .{ .opaque_ = .{} },
        .{ .any_prog = .{} },
        .{ .any_type = .{} },
        .{ .any_value = .{} },
        .{ .any_lazy = .{} },
        .{ .type2 = myc.Type2.Product(2) },
        .{ .array = .{ .elem = bit_at, .len = 7 } },
        .{ .ref = .{ .elem = prod_at } },
        .{ .run = .{ .elem = prod_at } },
        .{ .list = .{ .elem = prod_at } },
        .{ .lazy = .{ .out = prod_at } },
        .{ .tree = .{ .node = prod_at } },
        .{ .proc = .{ .in = prod_at, .out = sum_at } },
        .{ .port = .{ .motor = prod_at, .sensor = sum_at } },
        .{ .distinct = .{ .base = bit_at, .mark = unit_av } },
        .{ .sum = fields },
        .{ .product = fields },
    };

    for (variants) |t| {
        const desc = try descriptorForType(a, io, wo, t);
        const got = try myc.staticTypeOfDescriptor(io, a, rw, desc.ty, desc.bytes);
        if (!t.eql(got)) {
            std.debug.print("descriptor round-trip mismatch for {s}\n", .{@tagName(t)});
            return error.DescriptorRoundTripMismatch;
        }
    }
}
