pub const std = @import("std");
pub const ast_mod = @import("../ast.zig");
pub const myc = @import("mycelium");
pub const stores = @import("stores");
pub const zmyc = @import("zigcelium");
pub const myccanon = @import("myccanon");
pub const cg = @import("codegen.zig");

pub const Code = cg.Code;
pub const MaxParams = cg.MaxParams;
pub const anyTypeFor = cg.anyTypeFor;
pub const anyTypeBytes = cg.anyTypeBytes;
pub const structAnyType = cg.structAnyType;
pub const distinctAnyType = cg.distinctAnyType;
pub const byteType = cg.byteType;
pub const bitWidthTy = cg.bitWidthTy;
pub const portType = cg.portType;
pub const typeFromAnyType = cg.typeFromAnyType;

pub const Symbol = []const u8;

// AstIndex and ValueIndex hold the in-memory compile state. They are not the
// marshalled form; the marshallable NS is built from ValueIndex by compile.
pub const AstIndex = std.HashMapUnmanaged(
    Symbol,
    ast_mod.AST,
    std.hash_map.StringContext,
    std.hash_map.default_max_load_percentage,
);

pub const ValueIndex = std.HashMapUnmanaged(
    Symbol,
    myc.AnyValue,
    std.hash_map.StringContext,
    std.hash_map.default_max_load_percentage,
);

/// MacroDef is a compile-time macro: a tuple of parameter symbols whose
/// occurrences in `body` are replaced by the call's arguments. Macros have
/// no runtime representation, so they are dropped from module output.
pub const MacroDef = struct {
    params: []const ast_mod.AST,
    body: ast_mod.AST,
};

/// MacroIndex maps a macro name to its definition. Keys are slices into
/// source text (the preamble or a package file), so they are not owned.
pub const MacroIndex = std.StringHashMap(MacroDef);

/// Prim is the compiler's notion of a primitive. It is the closed set of
/// primitives the compiler knows how to lower; AST `#name` tokens are just the
/// name string, resolved to a Prim here (or rejected with UnknownPrim when the
/// name is not a primitive).
pub const Prim = enum {
    eval,
    apply,
    _const,
    interact,
    post,
    load,
    panic,
    unwrapAnyValue,
    unwrapAnyType,
    anyValue,
    anyType,
    import,
    /// main is retained only to recognize the removed `#main` directive and
    /// reject it with a clear error from the compiler.
    main,
    _test,
    match,
    cond,
    condNot,
    concat,
    unite,
    xor,
    add,
    eq,
    listslot,
    list,
    loop,
    map,
    filter,
    flatten,

    uncraft,
    which,

    Array,
    Sum,
    Product,
    List,
    Distinct,
    Struct,
    TaggedUnion,
    Enum,
    Bit,
    Lazy,
    Proc,
    Port,
    Ref,
    Closure,

    lazy,
    macro,
};

/// primFromName resolves a primitive's name (from an AST `#name` token) to
/// the compiler's Prim, or null when the name is not a primitive.
pub fn primFromName(name: []const u8) ?Prim {
    const prims = .{
        .{ "eval", Prim.eval },
        .{ "apply", Prim.apply },
        .{ "const", Prim._const },
        .{ "interact", Prim.interact },
        .{ "post", Prim.post },
        .{ "load", Prim.load },
        .{ "panic", Prim.panic },
        .{ "unwrapAnyValue", Prim.unwrapAnyValue },
        .{ "unwrapAnyType", Prim.unwrapAnyType },
        .{ "anyValue", Prim.anyValue },
        .{ "anyType", Prim.anyType },
        .{ "import", Prim.import },
        .{ "main", Prim.main },
        .{ "test", Prim._test },
        .{ "match", Prim.match },
        .{ "cond", Prim.cond },
        .{ "condNot", Prim.condNot },
        .{ "concat", Prim.concat },
        .{ "unite", Prim.unite },
        .{ "xor", Prim.xor },
        .{ "add", Prim.add },
        .{ "eq", Prim.eq },
        .{ "listslot", Prim.listslot },
        .{ "list", Prim.list },
        .{ "loop", Prim.loop },
        .{ "map", Prim.map },
        .{ "filter", Prim.filter },
        .{ "flatten", Prim.flatten },
        .{ "uncraft", Prim.uncraft },
        .{ "which", Prim.which },
        .{ "Array", Prim.Array },
        .{ "Sum", Prim.Sum },
        .{ "Product", Prim.Product },
        .{ "List", Prim.List },
        .{ "Distinct", Prim.Distinct },
        .{ "Struct", Prim.Struct },
        .{ "TaggedUnion", Prim.TaggedUnion },
        .{ "Enum", Prim.Enum },
        .{ "enum", Prim.Enum },
        .{ "Bit", Prim.Bit },
        .{ "Lazy", Prim.Lazy },
        .{ "Proc", Prim.Proc },
        .{ "Port", Prim.Port },
        .{ "Ref", Prim.Ref },
        .{ "Closure", Prim.Closure },
        .{ "lazy", Prim.lazy },
        .{ "macro", Prim.macro },
    };
    inline for (prims) |p| {
        if (std.mem.eql(u8, name, p[0])) return p[1];
    }
    return null;
}

// FileScope maps the aliases visible in a single file's namespace to values.
// An import binding `sym = (#import "path")` dumps the module's symbols here
// as `{sym}.{symbol}` entries and records `sym` in `modules`. A type alias is
// exported as a value whose dynamic type is an AnyType — "a value that is a
// type" — so resolveTypeSym recovers it by unwrapping that value. Keys are
// duplicated and owned by the scope, freed on deinit.
pub const FileScope = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMap(myc.AnyValue),
    /// modules is the set of module symbols bound in this file's namespace by
    /// import assignments. It is per-file (each file has its own imports), so
    /// it tracks bindings independently of the `{sym}.{symbol}` entries.
    modules: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator) FileScope {
        return .{
            .allocator = allocator,
            .map = std.StringHashMap(myc.AnyValue).init(allocator),
            .modules = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *FileScope) void {
        var it = self.map.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.map.deinit();
        var mit = self.modules.keyIterator();
        while (mit.next()) |key| self.allocator.free(key.*);
        self.modules.deinit();
    }

    pub fn get(self: *const FileScope, key: []const u8) ?myc.AnyValue {
        return self.map.get(key);
    }

    pub fn put(self: *FileScope, key: []const u8, value: myc.AnyValue) !void {
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        try self.map.put(owned, value);
    }

    /// hasModule reports whether `sym` is bound to a module in this file.
    pub fn hasModule(self: *const FileScope, sym: []const u8) bool {
        return self.modules.contains(sym);
    }

    /// addModule records `sym` as a module binding. The key is duplicated and
    /// owned by the scope, freed on deinit.
    pub fn addModule(self: *FileScope, sym: []const u8) !void {
        const owned = try self.allocator.dupe(u8, sym);
        errdefer self.allocator.free(owned);
        try self.modules.put(owned, {});
    }
};

/// Capture is an enclosing-scope variable a lambda's body references: its
/// name plus the binding's statically-known type (the node belongs to the
/// enclosing program and is never used directly by the lambda).
pub const Capture = struct {
    name: []const u8,
    code: Code,
};

/// CaptureWalker collects the enclosing-scope variables a lambda's body
/// references. Names bound by the lambda itself — its parameters, the
/// assignment labels of its own body, and inner lambdas' parameters — are not
/// captures. Call heads are skipped: they resolve at compile time through the
/// values/builtins indexes. Nested lambdas are skipped entirely: they are
/// analyzed when they are compiled. Names that resolve nowhere are left for
/// body compilation to report as undefined symbols.
pub const CaptureWalker = struct {
    alloc: std.mem.Allocator,
    parent: *Scope,
    bound: std.StringHashMap(void),
    captures: std.ArrayList(Capture),

    fn init(alloc: std.mem.Allocator, parent: *Scope) CaptureWalker {
        return .{
            .alloc = alloc,
            .parent = parent,
            .bound = std.StringHashMap(void).init(alloc),
            .captures = .empty,
        };
    }

    fn deinit(self: *CaptureWalker) void {
        self.bound.deinit();
        self.captures.deinit(self.alloc);
    }

    fn hasCapture(self: *const CaptureWalker, name: []const u8) bool {
        for (self.captures.items) |c| {
            if (std.mem.eql(u8, c.name, name)) return true;
        }
        return false;
    }

    fn walkNode(self: *CaptureWalker, node: ast_mod.AST) anyerror!void {
        switch (node.parsed) {
            .Symbol => |s| try self.walkSymbol(s),
            .SExpr => |children| try self.walkSExpr(children),
            .Tuple => |children| for (children) |c| try self.walkNode(c),
            .Array => |children| for (children) |c| try self.walkNode(c),
            .Body => |elems| {
                // Assignment labels bind for the remainder of the body, so
                // they are not captures; the binding values are walked first,
                // then the label is marked bound.
                var added: [MaxParams][]const u8 = undefined;
                var n_added: usize = 0;
                for (elems) |elem| switch (elem) {
                    .assign => |a| {
                        try self.walkNode(a.value);
                        const nm = ast_mod.AST.labelName(a.label);
                        if (!self.bound.contains(nm) and n_added < added.len) {
                            try self.bound.put(nm, {});
                            added[n_added] = nm;
                            n_added += 1;
                        }
                    },
                    .single => |expr| try self.walkNode(expr.*),
                };
                for (added[0..n_added]) |nm| {
                    _ = self.bound.remove(nm);
                }
            },
            .Table => |table| for (table.rows) |pair| try self.walkNode(pair.right),
            .Inputs => |rows| for (rows) |pair| try self.walkNode(pair.right),
            // A nested lambda compiles to its own Proc value; its own body is
            // analyzed (against this scope) when it is compiled.
            .Lambda => {},
            else => {},
        }
    }

    fn walkSymbol(self: *CaptureWalker, s: []const u8) anyerror!void {
        if (self.bound.contains(s)) return;
        if (self.hasCapture(s)) return;
        const b = self.parent.get(s) orelse return;
        try self.captures.append(self.alloc, .{ .name = s, .code = b });
    }

    fn walkSExpr(self: *CaptureWalker, children: []const ast_mod.AST) anyerror!void {
        if (children.len == 0) return;
        // The head of an application resolves at compile time (a module-level
        // value), so only the arguments are walked as references. A type in
        // head position (a type application `(T expr)`) is likewise not a
        // value reference; only its value argument is walked.
        for (children[1..]) |c| try self.walkNode(c);
    }
};

/// collectCaptures returns the enclosing-scope variables `lambda`'s body
/// references, in first-encountered order and deduplicated. `parent` is the
/// scope at the lambda's position; null means the lambda has no enclosing
/// scope (a top-level definition), so it can never close over anything. The
/// returned slice is owned by `alloc`.
pub fn collectCaptures(alloc: std.mem.Allocator, lambda: ast_mod.AST.Lambda, parent: ?*Scope) ![]Capture {
    const p = parent orelse return try alloc.alloc(Capture, 0);
    var w = CaptureWalker.init(alloc, p);
    defer w.deinit();

    // The lambda's own parameters shadow enclosing names.
    for (lambda[0].parsed.Inputs) |pair| {
        switch (pair.left.parsed) {
            .Symbol => |s| try w.bound.put(s, {}),
            else => {},
        }
    }
    try w.walkNode(lambda[2]);

    return w.captures.toOwnedSlice(alloc);
}

/// InvalidTypeExpr is raised when a type expression cannot be resolved to a
/// mycelium type at compile time.
pub const InvalidTypeExpr = error.InvalidTypeExpr;

/// TypeName is the head of a type application SExpr: `(Product ...)`,
/// `(Sum ...)`, `(List T)`, `(Array T n)`, `(Port M S)`, `(Proc I O)`,
/// `(Struct {name: T, ...})`, `(TaggedUnion {name: T, ...})`,
/// `(#enum <nbits> {variants})`.
pub const TypeName = union(enum) {
    product,
    sum,
    list,
    array,
    port,
    proc,
    ref,
    @"struct",
    @"union",
    @"enum",
    closure,
};

/// buildTypeInfo marshals a layout's field names (in declaration order,
/// paired with their base Product/Sum indices) into the myccanon TypeInfo
/// used as the mark of a Struct or TaggedUnion Distinct type. The returned
/// slice is page-allocated; free `info.fields` after annotatedType has
/// marshalled it.
fn buildTypeInfo(fields: []const StructLayoutField) anyerror!myccanon.TypeInfo {
    const infos = try std.heap.page_allocator.alloc(myccanon.FieldInfo, fields.len);
    errdefer std.heap.page_allocator.free(infos);
    for (fields, 0..) |f, i| {
        infos[i] = .{ .name = f.name, .index = @intCast(i) };
    }
    return .{ .fields = infos };
}

/// resolveType resolves a spore type expression (a `def` value) to a mycelium
/// dyn.Type. It understands the built-in type constructors (spelled either
/// bare or as `#name` intrinsics) and the prelude aliases; named types are
/// resolved by re-evaluating their `def` AST from `ast_index`, or, for a
/// compound `{pkg}.{symbol}` name, from the imported module's type alias
/// dumped into `file_scope`.
pub fn resolveType(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, node: ast_mod.AST) anyerror!myc.DynType {
    return switch (node.parsed) {
        .Symbol => |s| try resolveTypeSym(allocator, io, wo, ro, file_scope, ast_index, s),
        .QSymbol => blk: {
            var buf: [ast_mod.AST.symbol_name_buf_len]u8 = undefined;
            const name = node.symbolName(&buf) orelse return error.InvalidTypeExpr;
            break :blk try resolveTypeSym(allocator, io, wo, ro, file_scope, ast_index, name);
        },
        // A bare `#Bit` (or the zero-argument `#Product`/`#Sum`) in a type
        // position.
        .Prim => |p| switch (primFromName(p) orelse return error.InvalidTypeExpr) {
            .Bit => .{ .bit = .{} },
            .Product => .{ .product = &.{} },
            .Sum => .{ .sum = &.{} },
            else => error.InvalidTypeExpr,
        },
        .SExpr => |children| try resolveTypeSExpr(allocator, io, wo, ro, file_scope, ast_index, children),
        else => error.InvalidTypeExpr,
    };
}

pub fn resolveTypeSym(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, s: []const u8) anyerror!myc.DynType {
    if (std.mem.eql(u8, s, "AnyValue")) return .{ .any_value = .{} };
    if (std.mem.eql(u8, s, "AnyType")) return .{ .any_type = .{} };
    if (std.mem.eql(u8, s, "Bit")) return .{ .bit = .{} };
    if (std.mem.eql(u8, s, "Unit")) return .{ .product = &.{} };
    if (std.mem.eql(u8, s, "Empty")) return .{ .sum = &.{} };
    if (std.mem.eql(u8, s, "Opaque")) return .{ .opaque_ = .{} };
    if (std.mem.eql(u8, s, "Byte")) return byteType(io, wo);
    if (std.mem.eql(u8, s, "String")) return .{ .list = .{ .elem = try anyTypeFor(io, wo, try byteType(io, wo)) } };
    if (s.len >= 2 and s[0] == 'B' and isAllDigits(s[1..])) {
        const n = std.fmt.parseInt(u16, s[1..], 10) catch return error.InvalidTypeExpr;
        return try bitWidthTy(io, wo, n);
    }
    // A defined type alias: re-evaluate its `def` value as a type expression.
    if (ast_index.get(s)) |type_ast| {
        return resolveType(allocator, io, wo, ro, file_scope, ast_index, type_ast);
    }
    // A cross-package type alias (`{pkg}.{symbol}`, dumped by dumpModule): the
    // imported module exports it as a value whose dynamic type is an AnyType,
    // wrapping the resolved descriptor. Unwrap that value to recover the type.
    if (file_scope.get(s)) |v| {
        if (v._type.type2.code == .ANY_TYPE) {
            var buf: [anyTypeBytes]u8 = undefined;
            const n = try ro.get(io, v.ref.cid, &buf);
            if (n == anyTypeBytes) {
                var at: myc.AnyType = undefined;
                @memcpy(std.mem.asBytes(&at)[0..anyTypeBytes], &buf);
                return typeFromAnyType(allocator, io, ro, at);
            }
        }
    }
    return error.InvalidTypeExpr;
}

/// StructLayoutField is one field of a Struct: its name (borrowed from the
/// defining source) and its resolved static type.
pub const StructLayoutField = struct {
    name: []const u8,
    ty: myc.DynType,
};

/// StructLayout is the compile-time description of a `(Struct {name: T, ...})`
/// type: its fields in declaration order. The mark's name->index map and the
/// base product both derive from it.
pub const StructLayout = struct {
    fields: []const StructLayoutField,
};

pub const max_type_alias_depth = 32;

/// resolveStructLayout resolves `node` (transitively, through type aliases)
/// to a `Struct {name: T, ...}` layout, or returns null when `node` does not
/// denote a Struct. The returned layout's slice is owned by `alloc`.
pub fn resolveStructLayout(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, node: ast_mod.AST) anyerror!?StructLayout {
    return resolveStructLayoutDepth(alloc, io, wo, ro, file_scope, ast_index, node, 0);
}

/// typeFieldsFromBody extracts a Struct or TaggedUnion declaration's fields
/// from its value: a Body whose exported symbols name the fields in order
/// (`(#Struct {.a = String .b = String})`). Locals and bare statements have
/// no meaning in a type declaration, and the removed `{name: Type}` table
/// form is rejected, both with InvalidTypeExpr.
fn typeFieldsFromBody(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, body: ast_mod.AST.Body) anyerror![]StructLayoutField {
    var fields: std.ArrayList(StructLayoutField) = .empty;
    errdefer fields.deinit(alloc);
    for (body) |elem| switch (elem) {
        .assign => |a| {
            const export_name: []const u8 = switch (a.label) {
                .qsym => |parts| if (ast_mod.AST.isExportDotPair(parts)) parts[1] else return error.InvalidTypeExpr,
                .sym => return error.InvalidTypeExpr,
            };
            try fields.append(alloc, .{
                .name = export_name,
                .ty = try resolveType(alloc, io, wo, ro, file_scope, ast_index, a.value),
            });
        },
        .single => return error.InvalidTypeExpr,
    };
    return fields.toOwnedSlice(alloc);
}

pub fn resolveStructLayoutDepth(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, node: ast_mod.AST, depth: usize) anyerror!?StructLayout {
    if (depth >= max_type_alias_depth) return null;
    switch (node.parsed) {
        // A Symbol is a defined type: follow its `def` value.
        .Symbol => |s| {
            if (ast_index.get(s)) |def| {
                return resolveStructLayoutDepth(alloc, io, wo, ro, file_scope, ast_index, def, depth + 1);
            }
            // A symbol imported from a module this compile did not compile:
            // rebuild the layout from the imported type's posted descriptor.
            return structLayoutFromScope(alloc, io, ro, file_scope, s);
        },
        .QSymbol => {
            var buf: [ast_mod.AST.symbol_name_buf_len]u8 = undefined;
            const s = node.symbolName(&buf) orelse return null;
            return structLayoutFromScope(alloc, io, ro, file_scope, s);
        },
        .SExpr => |children| {
            if (children.len != 2) return null;
            const head = switch (children[0].parsed) {
                .Prim => |p| primFromName(p) == .Struct,
                else => false,
            };
            if (!head) return null;
            const fields = switch (children[1].parsed) {
                .Body => |elems| try typeFieldsFromBody(alloc, io, wo, ro, file_scope, ast_index, elems),
                else => return error.InvalidTypeExpr,
            };
            return .{ .fields = fields };
        },
        else => return null,
    }
}

/// buildStructType resolves a Struct layout into its Distinct value: base is
/// the product of the fields' types (in declaration order), mark is the
/// myccanon TypeInfo. The returned AnyType is the posted Distinct descriptor.
pub fn buildStructType(io: std.Io, wo: stores.WO, layout: StructLayout) anyerror!struct { d: myc.DistinctType, at: myc.AnyType } {
    var fields = try std.heap.page_allocator.allocWithOptions(myc.AnyType, layout.fields.len, std.mem.Alignment.@"1", null);
    defer std.heap.page_allocator.free(fields);
    for (layout.fields, 0..) |f, i| fields[i] = try anyTypeFor(io, wo, f.ty);
    const base = try structAnyType(io, wo, .product, fields);
    const info = try buildTypeInfo(layout.fields);
    defer std.heap.page_allocator.free(info.fields);
    const d = try myccanon.annotatedType(io, wo, std.heap.page_allocator, info, base);
    return .{ .d = d, .at = try distinctAnyType(io, wo, d) };
}

/// UnionLayout is the compile-time description of a `(TaggedUnion {name: T,
/// ...})` type: its cases in declaration order. The mark's name->index map
/// and the base Sum both derive from it.
pub const UnionLayout = struct {
    fields: []const StructLayoutField,
};

/// resolveUnionLayout resolves `node` (transitively, through type aliases)
/// to a `TaggedUnion {name: T, ...}` layout, or returns null when `node`
/// does not denote a TaggedUnion. The returned layout's slice is owned by
/// `alloc`.
pub fn resolveUnionLayout(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, node: ast_mod.AST) anyerror!?UnionLayout {
    return resolveUnionLayoutDepth(alloc, io, wo, ro, file_scope, ast_index, node, 0);
}

pub fn resolveUnionLayoutDepth(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, node: ast_mod.AST, depth: usize) anyerror!?UnionLayout {
    if (depth >= max_type_alias_depth) return null;
    switch (node.parsed) {
        // A Symbol is a defined type: follow its `def` value.
        .Symbol => |s| {
            if (ast_index.get(s)) |def| {
                return resolveUnionLayoutDepth(alloc, io, wo, ro, file_scope, ast_index, def, depth + 1);
            }
            // A symbol imported from a module this compile did not compile:
            // rebuild the layout from the imported type's posted descriptor.
            return unionLayoutFromScope(alloc, io, ro, file_scope, s);
        },
        .QSymbol => {
            var buf: [ast_mod.AST.symbol_name_buf_len]u8 = undefined;
            const s = node.symbolName(&buf) orelse return null;
            return unionLayoutFromScope(alloc, io, ro, file_scope, s);
        },
        .SExpr => |children| {
            if (children.len != 2) return null;
            const head = switch (children[0].parsed) {
                .Prim => |p| primFromName(p) == .TaggedUnion,
                else => false,
            };
            if (!head) return null;
            const fields = switch (children[1].parsed) {
                .Body => |elems| try typeFieldsFromBody(alloc, io, wo, ro, file_scope, ast_index, elems),
                else => return error.InvalidTypeExpr,
            };
            return .{ .fields = fields };
        },
        else => return null,
    }
}

/// buildUnionType resolves a TaggedUnion layout into its Distinct value: base
/// is the Sum of the cases' types (in declaration order), mark is the
/// myccanon TypeInfo. The returned AnyType is the posted Distinct descriptor.
pub fn buildUnionType(io: std.Io, wo: stores.WO, layout: UnionLayout) anyerror!struct { d: myc.DistinctType, at: myc.AnyType } {
    var fields = try std.heap.page_allocator.allocWithOptions(myc.AnyType, layout.fields.len, std.mem.Alignment.@"1", null);
    defer std.heap.page_allocator.free(fields);
    for (layout.fields, 0..) |f, i| fields[i] = try anyTypeFor(io, wo, f.ty);
    const base = try structAnyType(io, wo, .sum, fields);
    const info = try buildTypeInfo(layout.fields);
    defer std.heap.page_allocator.free(info.fields);
    const d = try myccanon.annotatedType(io, wo, std.heap.page_allocator, info, base);
    return .{ .d = d, .at = try distinctAnyType(io, wo, d) };
}

/// ClosureParts is a resolved closure type: the Distinct and its posted
/// AnyType descriptor. in/out/ctx are the closure's user-visible input, output
/// and captured-context types; the base is `Product[Ctx, Proc[Product[Ctx,
/// In], Out]]`.
pub const ClosureParts = struct {
    d: myc.DistinctType,
    at: myc.AnyType,
};

/// buildClosureType builds the Closure Distinct from its In, Out and Ctx
/// AnyType descriptors: the base is `Product[Ctx, Proc[Product[Ctx, In],
/// Out]]` and the mark is the closure kind. The returned `.at` is the posted
/// Distinct descriptor.
pub fn buildClosureType(io: std.Io, wo: stores.WO, in_at: myc.AnyType, out_at: myc.AnyType, ctx_at: myc.AnyType) !ClosureParts {
    const proc_at = try myc.AnyType.init(myc.ProcType, io, wo, .{
        .in = try structAnyType(io, wo, .product, &.{ ctx_at, in_at }),
        .out = out_at,
    });
    const fields = try std.heap.page_allocator.allocWithOptions(myc.AnyType, 2, std.mem.Alignment.@"1", null);
    defer std.heap.page_allocator.free(fields);
    fields[0] = ctx_at;
    fields[1] = proc_at;
    const base = try structAnyType(io, wo, .product, fields);
    const d = try myccanon.annotatedClosureType(io, wo, base);
    return .{ .d = d, .at = try distinctAnyType(io, wo, d) };
}

/// EnumValueLayout is one allowed value of an Enum: its name and its value in
/// the enum's base integer type.
pub const EnumValueLayout = struct {
    name: []const u8,
    value: u32,
};

/// EnumLayout is the compile-time description of an `(enum nbits {...})`
/// type: its allowed values in declaration order.
pub const EnumLayout = struct {
    values: []const EnumValueLayout,
};

/// BuiltEnum is a resolved Enum Distinct together with its posted AnyType.
pub const BuiltEnum = struct {
    d: myc.DistinctType,
    at: myc.AnyType,
};

/// enumBaseType returns the mycelium type of an n-bit enum base: `Array[Bit,
/// n]`. zigcelium special-cases the annotated side so a 1-bit base stays an
/// Array rather than collapsing to the leaf Bit.
pub fn enumBaseType(io: std.Io, wo: stores.WO, n: u32) !myc.DynType {
    // An enum's base is always `Array[Bit, n]` (matching myccanon.EnumBase),
    // even for n == 1: a one-bit enum is distinct from the scalar Bit that a
    // `B1` annotation names.
    return .{ .array = .{ .elem = try anyTypeFor(io, wo, .{ .bit = .{} }), .len = n } };
}

/// buildEnumType resolves an Enum layout into its Distinct value: base is
/// `Array[Bit, nbits]` and mark is the myccanon EnumInfo. The returned AnyType
/// is the posted Distinct descriptor.
pub fn buildEnumType(io: std.Io, wo: stores.WO, nbits: u32, layout: EnumLayout) anyerror!BuiltEnum {
    inline for (0..myccanon.enum_max_width + 1) |k| {
        if (nbits == k) return buildEnumTypeN(k, io, wo, layout);
    }
    return error.InvalidTypeExpr;
}

fn buildEnumTypeN(comptime n: comptime_int, io: std.Io, wo: stores.WO, layout: EnumLayout) anyerror!BuiltEnum {
    const Base = myccanon.EnumBase(n);
    const base = try anyTypeFor(io, wo, try enumBaseType(io, wo, n));
    const infos = try std.heap.page_allocator.alloc(myccanon.EnumValue(Base), layout.values.len);
    defer std.heap.page_allocator.free(infos);
    for (layout.values, 0..) |v, i| {
        infos[i] = .{ .name = v.name, .value = @intCast(v.value) };
    }
    const info = myccanon.EnumInfo(Base){ .values = infos };
    const d = try myccanon.annotatedEnumType(Base, io, wo, info, base);
    return .{ .d = d, .at = try distinctAnyType(io, wo, d) };
}

/// fileScopeAnyType resolves `s` in the file scope and unwraps a value whose
/// dynamic type is an AnyType into the AnyType it carries (the same unwrap
/// resolveTypeSym applies to cross-package type aliases). Returns null when
/// `s` is absent or not an AnyType-carrying value.
fn fileScopeAnyType(io: std.Io, ro: stores.RO, file_scope: *const FileScope, s: []const u8) !?myc.AnyType {
    const v = file_scope.get(s) orelse return null;
    if (v._type.type2.code != .ANY_TYPE) return null;
    var buf: [anyTypeBytes]u8 = undefined;
    const n = try ro.get(io, v.ref.cid, &buf);
    if (n != anyTypeBytes) return null;
    var at: myc.AnyType = undefined;
    @memcpy(std.mem.asBytes(&at)[0..anyTypeBytes], &buf);
    return at;
}

/// distinctFromAnyType loads the Distinct descriptor a posted AnyType wraps,
/// or returns null when `at` is not a Distinct. The descriptor is stored as
/// a plain blob (see distinctAnyType), so it is read back byte-wise.
fn distinctFromAnyType(io: std.Io, ro: stores.RO, at: myc.AnyType) !?myc.DistinctType {
    if (at.type2.code != .DISTINCT) return null;
    const d: myc.DistinctType = myc.load(myc.DistinctType, io, ro, .{ .cid = at.ref.cid }) catch return null;
    return d;
}

/// layoutFromDistinct rebuilds a Struct or TaggedUnion layout from a
/// Distinct's base (field/case types in declaration order) and its
/// myccanon TypeInfo mark. Returns null when the mark is missing or its
/// size disagrees with the base. The layout's slice is owned by `alloc`.
const LayoutKind = enum { product, sum };

fn layoutFromDistinct(comptime Layout: type, comptime kind: LayoutKind, alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, d: myc.DistinctType) anyerror!?Layout {
    const base = try typeFromAnyType(alloc, io, ro, d.base);
    const base_fields = switch (kind) {
        .product => switch (base) {
            .product => |fs| fs,
            else => return null,
        },
        .sum => switch (base) {
            .sum => |cs| cs,
            else => return null,
        },
    };
    const info = myccanon.getTypeInfo(io, alloc, ro, d) catch |e| switch (e) {
        error.WrongTypeForTypeInfo => return null,
        else => return e,
    };
    defer myccanon.freeTypeInfo(alloc, info);
    if (info.fields.len != base_fields.len) return null;
    const fields = try alloc.alloc(StructLayoutField, info.fields.len);
    errdefer alloc.free(fields);
    for (info.fields) |e| {
        if (e.index >= base_fields.len) return null;
        fields[e.index] = .{
            .name = try alloc.dupe(u8, e.name),
            .ty = try typeFromAnyType(alloc, io, ro, base_fields[e.index]),
        };
    }
    return .{ .fields = fields };
}

/// structLayoutFromScope rebuilds a Struct layout for a foreign type: `s` is
/// resolved in the file scope (a symbol imported from a module this compile
/// did not compile), unwrapped to its Distinct descriptor, recognized via
/// myccanon.isStruct, and rebuilt from the base and mark. Returns null when
/// `s` does not denote a Struct. The layout's slice is owned by `alloc`.
fn structLayoutFromScope(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, file_scope: *const FileScope, s: []const u8) anyerror!?StructLayout {
    const at = (try fileScopeAnyType(io, ro, file_scope, s)) orelse return null;
    const d = (try distinctFromAnyType(io, ro, at)) orelse return null;
    if (!try myccanon.isStruct(d)) return null;
    return layoutFromDistinct(StructLayout, .product, alloc, io, ro, d);
}

/// unionLayoutFromScope is structLayoutFromScope for TaggedUnions.
fn unionLayoutFromScope(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, file_scope: *const FileScope, s: []const u8) anyerror!?UnionLayout {
    const at = (try fileScopeAnyType(io, ro, file_scope, s)) orelse return null;
    const d = (try distinctFromAnyType(io, ro, at)) orelse return null;
    if (!try myccanon.isTaggedUnion(d)) return null;
    return layoutFromDistinct(UnionLayout, .sum, alloc, io, ro, d);
}

pub fn resolveTypeSExpr(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, children: []const ast_mod.AST) anyerror!myc.DynType {
    if (children.len == 0) return error.InvalidTypeExpr;
    const tn: ?TypeName = switch (children[0].parsed) {
        // The type constructor spelled as a `#name` intrinsic.
        .Prim => |p| switch (primFromName(p) orelse return error.InvalidTypeExpr) {
            .Product => .product,
            .Sum => .sum,
            .List => .list,
            .Array => .array,
            .Port => .port,
            .Ref => .ref,
            .Proc => .proc,
            .Struct => .@"struct",
            .TaggedUnion => .@"union",
            .Enum => .@"enum",
            .Closure => .closure,
            else => null,
        },
        else => null,
    };
    const kind = tn orelse return error.InvalidTypeExpr;

    switch (kind) {
        .product => {
            var fields: std.ArrayList(myc.AnyType) = .empty;
            defer fields.deinit(allocator);
            try collectFields(allocator, io, wo, ro, file_scope, ast_index, children, &fields);
            const slice = try allocator.allocWithOptions(myc.AnyType, fields.items.len, std.mem.Alignment.@"1", null);
            @memcpy(slice, fields.items);
            return .{ .product = slice };
        },
        .sum => {
            var fields: std.ArrayList(myc.AnyType) = .empty;
            defer fields.deinit(allocator);
            try collectFields(allocator, io, wo, ro, file_scope, ast_index, children, &fields);
            const slice = try allocator.allocWithOptions(myc.AnyType, fields.items.len, std.mem.Alignment.@"1", null);
            @memcpy(slice, fields.items);
            return .{ .sum = slice };
        },
        .list => {
            if (children.len != 2) return error.InvalidTypeExpr;
            return .{ .list = .{ .elem = try anyTypeFor(io, wo, try resolveType(allocator, io, wo, ro, file_scope, ast_index, children[1])) } };
        },
        .array => {
            if (children.len != 3) return error.InvalidTypeExpr;
            const elem = try resolveType(allocator, io, wo, ro, file_scope, ast_index, children[1]);
            const len: u32 = switch (children[2].parsed) {
                .Number => |s| std.fmt.parseInt(u32, s, 0) catch return error.InvalidTypeExpr,
                else => return error.InvalidTypeExpr,
            };
            return .{ .array = .{ .elem = try anyTypeFor(io, wo, elem), .len = len } };
        },
        .port => {
            // `(Port M S)` carries the host port's motor (request) and sensor
            // (response) types. They are resolved like any other type, so a
            // port typed `(Port (Product String AnyValue) AnyValue)` checks its
            // `interact` argument against the real request shape.
            if (children.len != 3) return error.InvalidTypeExpr;
            const motor = try resolveType(allocator, io, wo, ro, file_scope, ast_index, children[1]);
            const sensor = try resolveType(allocator, io, wo, ro, file_scope, ast_index, children[2]);
            return .{ .port = .{
                .motor = try anyTypeFor(io, wo, motor),
                .sensor = try anyTypeFor(io, wo, sensor),
            } };
        },
        .ref => {
            if (children.len != 2) return error.InvalidTypeExpr;
            const elem = try resolveType(allocator, io, wo, ro, file_scope, ast_index, children[1]);
            return .{ .ref = .{ .elem = try anyTypeFor(io, wo, elem) } };
        },
        .@"struct" => {
            // A Struct's type expression is `(Struct {.name = T, ...})`. The
            // resolved type is a Distinct whose base is the product of the
            // field types (in declaration order) and whose mark is the
            // StructDesc: field name -> index.
            if (children.len != 2) return error.InvalidTypeExpr;
            const fields = try typeFieldsFromBody(allocator, io, wo, ro, file_scope, ast_index, switch (children[1].parsed) {
                .Body => |elems| elems,
                else => return error.InvalidTypeExpr,
            });
            defer allocator.free(fields);
            const built = try buildStructType(io, wo, .{ .fields = fields });
            return .{ .distinct = built.d };
        },
        .@"union" => {
            // A TaggedUnion's type expression is `(TaggedUnion {.case = T,
            // ...})`. The resolved type is a Distinct whose base is the Sum
            // of the case types (in declaration order) and whose mark is the
            // SumInfo: case name -> index.
            if (children.len != 2) return error.InvalidTypeExpr;
            const fields = try typeFieldsFromBody(allocator, io, wo, ro, file_scope, ast_index, switch (children[1].parsed) {
                .Body => |elems| elems,
                else => return error.InvalidTypeExpr,
            });
            defer allocator.free(fields);
            const built = try buildUnionType(io, wo, .{ .fields = fields });
            return .{ .distinct = built.d };
        },
        .@"enum" => {
            // An Enum's type expression is `(#enum <nbits> {variants})`. The
            // variants are a tuple of symbols (values are their positional
            // indices) or a table of `symbol: number` (every value provided
            // explicitly). The resolved type is a Distinct whose base is
            // Array[Bit, nbits] and whose mark is the EnumInfo.
            if (children.len != 3) return error.InvalidTypeExpr;
            const nbits: u32 = switch (children[1].parsed) {
                .Number => |s| std.fmt.parseInt(u32, s, 0) catch return error.InvalidTypeExpr,
                else => return error.InvalidTypeExpr,
            };
            if (nbits > myccanon.enum_max_width) return error.InvalidTypeExpr;

            var values: std.ArrayList(EnumValueLayout) = .empty;
            defer values.deinit(allocator);
            switch (children[2].parsed) {
                .Table => |t| {
                    for (t.rows) |pair| {
                        const nm = switch (pair.left.parsed) {
                            .Symbol => |s| s,
                            else => return error.InvalidTypeExpr,
                        };
                        const value: u32 = switch (pair.right.parsed) {
                            .Number => |s| std.fmt.parseInt(u32, s, 0) catch return error.InvalidTypeExpr,
                            else => return error.InvalidTypeExpr,
                        };
                        try values.append(allocator, .{ .name = nm, .value = value });
                    }
                },
                .Tuple => |items| {
                    for (items, 0..) |item, i| {
                        const nm = switch (item.parsed) {
                            .Symbol => |s| s,
                            else => return error.InvalidTypeExpr,
                        };
                        try values.append(allocator, .{ .name = nm, .value = @intCast(i) });
                    }
                },
                // A comma-less `{a b}` parses as a Body of single
                // expressions, one per variant.
                .Body => |elems| {
                    var i: u32 = 0;
                    for (elems) |elem| {
                        const item = switch (elem) {
                            .single => |n| n.*,
                            .assign => return error.InvalidTypeExpr,
                        };
                        const nm = switch (item.parsed) {
                            .Symbol => |s| s,
                            else => return error.InvalidTypeExpr,
                        };
                        try values.append(allocator, .{ .name = nm, .value = i });
                        i += 1;
                    }
                },
                else => return error.InvalidTypeExpr,
            }
            // Every value must fit in `nbits`.
            if (nbits < 32) {
                const limit = @as(u32, 1) << @intCast(nbits);
                for (values.items) |v| {
                    if (v.value >= limit) return error.InvalidTypeExpr;
                }
            }
            const built = try buildEnumType(io, wo, nbits, .{ .values = values.items });
            return .{ .distinct = built.d };
        },
        .proc => {
            if (children.len != 3) return error.InvalidTypeExpr;
            const in = try resolveType(allocator, io, wo, ro, file_scope, ast_index, children[1]);
            const out = try resolveType(allocator, io, wo, ro, file_scope, ast_index, children[2]);
            return .{ .proc = .{ .in = try anyTypeFor(io, wo, in), .out = try anyTypeFor(io, wo, out) } };
        },
        .closure => {
            // A Closure type expression is `(Closure In Out Ctx)`. The
            // resolved type is a Distinct whose base is
            // `Product[Ctx, Proc[Product[Ctx, In], Out]]`.
            if (children.len != 4) return error.InvalidTypeExpr;
            const in_ty = try resolveType(allocator, io, wo, ro, file_scope, ast_index, children[1]);
            const out_ty = try resolveType(allocator, io, wo, ro, file_scope, ast_index, children[2]);
            const ctx_ty = try resolveType(allocator, io, wo, ro, file_scope, ast_index, children[3]);
            const built = try buildClosureType(io, wo, try anyTypeFor(io, wo, in_ty), try anyTypeFor(io, wo, out_ty), try anyTypeFor(io, wo, ctx_ty));
            return .{ .distinct = built.d };
        },
    }
}

/// collectFields resolves each positional field type in a `(Product T ...)` or
/// `(Sum T ...)` and appends its serialized AnyType. Products and Sums are
/// structural: their type expressions are positional, never name-keyed tables
/// (named fields belong to `#Struct`/`#TaggedUnion`).
pub fn collectFields(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, children: []const ast_mod.AST, out: *std.ArrayList(myc.AnyType)) anyerror!void {
    if (children.len == 1) return; // empty (Product)/(Sum)
    for (children[1..]) |c| {
        const ft = try resolveType(allocator, io, wo, ro, file_scope, ast_index, c);
        try out.append(allocator, try anyTypeFor(io, wo, ft));
    }
}

/// resolveRetType extends retExpected: an SExpr return type (e.g.
/// `(Maybe AnyValue)`, `(Product ...)`, `(Sum B8 B16)`) that retExpected leaves
/// unresolved is expanded (macro heads) and resolved to its full mycelium
/// type. This gives a recursion a concrete return shape to normalize against.
/// The special return symbols (AnyValue/Unit/B<n>) keep retExpected's exact
/// behavior; a named type alias (e.g. a def'd `Mount`) resolves to its full
/// type, so a lambda-valued def's Proc carries a real return descriptor.
pub fn resolveRetType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, macros: *const MacroIndex, ret: ast_mod.AST) anyerror!?myc.DynType {
    // A qualified name (`ns.NS`) is always a named type: resolve it directly.
    if (ret.parsed == .QSymbol) {
        return resolveType(std.heap.page_allocator, io, wo, ro, file_scope, ast_index, ret) catch null;
    }
    if (ret.parsed == .Symbol) {
        const s = ret.parsed.Symbol;
        if (std.mem.eql(u8, s, "AnyValue")) return null;
        if (std.mem.eql(u8, s, "Unit")) return null;
        // A `B<n>` symbol constrains the body to a bit string of that width;
        // resolveTypeSym expands it to Bit (n == 1) or Array[Bit, n].
        return resolveType(std.heap.page_allocator, io, wo, ro, file_scope, ast_index, ret) catch null;
    }
    if (ret.parsed != .SExpr) return null;
    var expanded: ?ast_mod.AST = null;
    defer if (expanded) |e| freeAST(alloc, e);
    const ty_ast = if (try expandMacro(alloc, macros, ret)) |e| blk: {
        expanded = e;
        break :blk e;
    } else ret;
    if (ty_ast.parsed != .SExpr and ty_ast.parsed != .Symbol and ty_ast.parsed != .QSymbol) return null;
    return resolveType(std.heap.page_allocator, io, wo, ro, file_scope, ast_index, ty_ast) catch null;
}

/// retExpected derives an expected mycelium type from a lambda's return-type
/// expression. The symbols `AnyValue` and `Unit` mean "no constraint"; a
/// `B<n>` symbol constrains the body to a bit string of that width. Unknown
/// or unsupported widths yield null (no constraint), falling back to the
/// normal translation rules.
pub fn retExpected(io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, ret: ast_mod.AST) !?myc.DynType {
    // A `(Port M S)` return type resolves to the structural Port type with
    // M/S as the motor/sensor descriptors.
    if (ret.parsed == .SExpr) {
        const children = ret.parsed.SExpr;
        if (children.len > 0) {
            const head = switch (children[0].parsed) {
                .Prim => |p| primFromName(p) == .Port,
                else => false,
            };
            if (head) {
                return resolveType(std.heap.page_allocator, io, wo, ro, file_scope, ast_index, ret) catch null;
            }
        }
        return null;
    }
    const s = switch (ret.parsed) {
        .Symbol => |s| s,
        else => return null,
    };
    if (std.mem.eql(u8, s, "AnyValue")) return .{ .any_value = .{} };
    if (std.mem.eql(u8, s, "Unit")) return null;
    // Any `B<n>` bit string: Bit for n == 1, Array[Bit, n] otherwise.
    if (s.len >= 2 and s[0] == 'B' and isAllDigits(s[1..])) {
        const n = std.fmt.parseInt(u16, s[1..], 10) catch return null;
        return try bitWidthTy(io, wo, n);
    }
    return null;
}

pub fn tryParseTwoDigits(hi: u8, lo: u8) ?u8 {
    if (!std.ascii.isDigit(hi) or !std.ascii.isDigit(lo)) return null;
    return (hi - '0') * 10 + (lo - '0');
}

// isAllDigits reports whether every byte of `s` is an ASCII digit.
pub fn isAllDigits(s: []const u8) bool {
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return s.len > 0;
}

/// paramWidth returns the static bit width declared by a parameter's type
/// annotation when it is a `B<n>` bit-string type, else null. `AnyValue`,
/// Ports, products, etc. have no statically-known width and return null,
/// leaving the parameter untyped ("an arbitrary value").
pub fn paramWidth(annot: ast_mod.AST) ?u16 {
    const s = switch (annot.parsed) {
        .Symbol => |s| s,
        else => return null,
    };
    if (s.len == 2 and s[0] == 'B' and std.ascii.isDigit(s[1])) {
        return s[1] - '0';
    }
    if (s.len == 3 and s[0] == 'B' and std.ascii.isDigit(s[1]) and std.ascii.isDigit(s[2])) {
        return tryParseTwoDigits(s[1], s[2]) orelse return null;
    }
    return null;
}

/// Binding is a body-scope entry: the compiled code, whether the usage
/// check applies to it (only assignment labels are checked; parameters,
/// captures, and compiler-introduced names are exempt), whether the
/// binding has been read, and the binding statement's source range for
/// unused diagnostics.
pub const Binding = struct {
    code: Code,
    checked: bool,
    used: bool = false,
    beg: u32 = 0,
    end: u32 = 0,
};

/// Scope is a compile-time symbol table threaded through body compilation.
/// A body's assignment labels extend the scope; resolution walks the parent
/// chain so an inner name shadows an outer one naturally. Reading a binding
/// marks it used; reportUnused yields the checked-but-never-read names.
pub const Scope = struct {
    allocator: std.mem.Allocator,
    parent: ?*Scope,
    map: std.StringHashMap(Binding),

    pub fn init(allocator: std.mem.Allocator, parent: ?*Scope) Scope {
        return .{ .allocator = allocator, .parent = parent, .map = std.StringHashMap(Binding).init(allocator) };
    }
    pub fn deinit(self: *Scope) void {
        var it = self.map.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.map.deinit();
    }
    pub fn get(self: *Scope, key: []const u8) ?Code {
        var cur: ?*Scope = self;
        while (cur) |s| {
            if (s.map.getPtr(key)) |b| {
                b.used = true;
                return b.code;
            }
            cur = s.parent;
        }
        return null;
    }
    pub fn put(self: *Scope, key: []const u8, c: Code, checked: bool, beg: u32, end: u32) !void {
        const gop = try self.map.getOrPut(key);
        if (gop.found_existing) {
            gop.value_ptr.* = .{ .code = c, .checked = checked, .beg = beg, .end = end };
            return;
        }
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        gop.key_ptr.* = owned;
        gop.value_ptr.* = .{ .code = c, .checked = checked, .beg = beg, .end = end };
    }

    /// reportUnused returns every checked binding that was never read, with
    /// the binding statement's source range. The returned slice is owned by
    /// `alloc`.
    pub fn reportUnused(self: *const Scope, alloc: std.mem.Allocator) ![]const UnusedBinding {
        var out: std.ArrayList(UnusedBinding) = .empty;
        errdefer out.deinit(alloc);
        var it = self.map.iterator();
        while (it.next()) |kv| {
            const b = kv.value_ptr.*;
            if (b.checked and !b.used) {
                try out.append(alloc, .{ .name = kv.key_ptr.*, .beg = b.beg, .end = b.end });
            }
        }
        return out.toOwnedSlice(alloc);
    }
};

/// UnusedBinding is a local variable that was bound but never read.
pub const UnusedBinding = struct {
    name: []const u8,
    beg: u32,
    end: u32,
};

/// LabelKind classifies an assignment label: `_` discards, a plain symbol
/// binds a local, a `.sym` DotPair writes to the exports, and any other
/// qualified label is an error (only the export namespace is writable).
pub const LabelKind = enum { discard, local, @"export", qualifier_error };

pub fn classifyLabel(label: ast_mod.AST.AssignLabel) LabelKind {
    return switch (label) {
        .sym => |s| if (std.mem.eql(u8, s, "_")) .discard else .local,
        .qsym => |parts| if (ast_mod.AST.isExportDotPair(parts)) .@"export" else .qualifier_error,
    };
}

/// resolveHeadPrim returns the primitive an SExpr's head denotes. A primitive
/// is only ever spelled as a `#name` token at the head of an SExpr — bare
/// symbols never resolve to primitives, so any other head (a plain symbol or
/// a literal) returns null and the caller falls back to macro expansion or
/// function application. A `#name` head naming an unknown primitive returns
/// null too, so the caller reports the semantic error.
pub fn resolveHeadPrim(children: []const ast_mod.AST) ?Prim {
    if (children.len == 0) return null;
    return switch (children[0].parsed) {
        .Prim => |p| primFromName(p),
        else => null,
    };
}

pub fn isImport(nodes: []const ast_mod.AST) bool {
    if (nodes.len == 0) return false;
    return switch (nodes[0].parsed) {
        .Prim => |p| primFromName(p) == .import,
        else => false,
    };
}

/// importPath extracts the module path from an import SExpr's arguments
/// (`(#import "path")`). Comments and newlines are ignored. It requires
/// exactly one String argument, returning ImportArity when the count is wrong
/// and ImportPath when the argument is not a String.
pub fn importPath(nodes: []const ast_mod.AST) anyerror![]const u8 {
    var path: ?[]const u8 = null;
    var count: usize = 0;
    for (nodes[1..]) |c| switch (c.parsed) {
        .Comment, .Newline => {},
        .String => |s| {
            count += 1;
            path = s;
        },
        else => return error.ImportPath,
    };
    if (count != 1) return error.ImportArity;
    return path.?;
}

/// macroDefn validates a `(#macro (params) body)` value and returns the
/// extracted definition. The head must already resolve to the macro
/// primitive. `#macro` requires exactly two arguments; the first must be an
/// SExpr list of symbols, the second is the (unexpanded) template body.
pub fn macroDefn(value: ast_mod.AST) anyerror!MacroDef {
    const children = value.parsed.SExpr;
    if (children.len != 3) return error.MacroArity;
    const params = switch (children[1].parsed) {
        .SExpr => |p| p,
        else => return error.ExpectedMacroParams,
    };
    for (params) |p| {
        if (p.parsed != .Symbol) return error.ExpectedMacroParams;
    }
    return .{ .params = params, .body = children[2] };
}

/// expandMacro substitutes a macro call's arguments into its body, returning
/// an owned AST (released with freeAST) when `node` is an SExpr whose head is
/// a defined macro, or null when it is not a macro call.
pub fn expandMacro(alloc: std.mem.Allocator, macros: *const MacroIndex, node: ast_mod.AST) !?ast_mod.AST {
    const children = switch (node.parsed) {
        .SExpr => |c| c,
        else => return null,
    };
    if (children.len == 0) return null;
    const head = switch (children[0].parsed) {
        .Symbol => |s| s,
        else => return null,
    };
    const def = macros.get(head) orelse return null;
    const args = children[1..];
    if (args.len != def.params.len) return error.MacroArity;
    return @as(?ast_mod.AST, try substitute(alloc, def.params, args, def.body));
}

/// substitute deep-copies `node`, replacing every Symbol that names one of
/// `params` with a deep copy of the corresponding `args` entry. The returned
/// tree is owned by `alloc` and released with freeAST.
pub fn substitute(alloc: std.mem.Allocator, params: []const ast_mod.AST, args: []const ast_mod.AST, node: ast_mod.AST) anyerror!ast_mod.AST {
    const parsed: @TypeOf(node.parsed) = switch (node.parsed) {
        .Symbol => |name| blk: {
            for (params, args) |p, a| {
                if (std.mem.eql(u8, p.parsed.Symbol, name)) {
                    const sub = try substitute(alloc, params, args, a);
                    break :blk sub.parsed;
                }
            }
            break :blk node.parsed;
        },
        .SExpr => |nodes| .{ .SExpr = try mapSlice(alloc, params, args, nodes) },
        .Tuple => |nodes| .{ .Tuple = try mapSlice(alloc, params, args, nodes) },
        .Array => |nodes| .{ .Array = try mapSlice(alloc, params, args, nodes) },
        .Body => |elems| .{ .Body = try mapBody(alloc, params, args, elems) },
        .Lambda => |children| .{ .Lambda = try mapLambda(alloc, params, args, children) },
        .Lazy => |children| .{ .Lazy = try mapLazy(alloc, params, args, children) },
        .Table => |table| .{ .Table = .{ .rows = try mapPairs(alloc, params, args, table.rows), .trailing_comma = table.trailing_comma } },
        .Inputs => |rows| .{ .Inputs = try mapPairs(alloc, params, args, rows) },
        else => node.parsed,
    };
    return .{ .beg = node.beg, .end = node.end, .parsed = parsed };
}

pub fn mapSlice(alloc: std.mem.Allocator, params: []const ast_mod.AST, args: []const ast_mod.AST, nodes: []const ast_mod.AST) anyerror![]ast_mod.AST {
    const out = try alloc.alloc(ast_mod.AST, nodes.len);
    for (nodes, 0..) |n, i| out[i] = try substitute(alloc, params, args, n);
    return out;
}

/// mapBody deep-copies a Body. Assignment labels are binder positions, so they
/// are copied verbatim; only binding values and single expressions are
/// substituted.
pub fn mapBody(alloc: std.mem.Allocator, params: []const ast_mod.AST, args: []const ast_mod.AST, elems: ast_mod.AST.Body) anyerror!ast_mod.AST.Body {
    const out = try alloc.alloc(ast_mod.AST.BodyElem, elems.len);
    for (elems, 0..) |elem, i| {
        out[i] = switch (elem) {
            .assign => |a| .{ .assign = .{ .beg = a.beg, .end = a.end, .label = a.label, .value = try substitute(alloc, params, args, a.value) } },
            .single => |node| blk: {
                const boxed = try alloc.create(ast_mod.AST);
                boxed.* = try substitute(alloc, params, args, node.*);
                break :blk .{ .single = boxed };
            },
        };
    }
    return out;
}

pub fn mapLambda(alloc: std.mem.Allocator, params: []const ast_mod.AST, args: []const ast_mod.AST, children: ast_mod.AST.Lambda) anyerror!ast_mod.AST.Lambda {
    const out = try alloc.alloc(ast_mod.AST, 3);
    for (children, 0..) |n, i| out[i] = try substitute(alloc, params, args, n);
    return out[0..3];
}

pub fn mapLazy(alloc: std.mem.Allocator, params: []const ast_mod.AST, args: []const ast_mod.AST, children: ast_mod.AST.Lazy) anyerror!ast_mod.AST.Lazy {
    const out = try alloc.alloc(ast_mod.AST, 2);
    for (children, 0..) |n, i| out[i] = try substitute(alloc, params, args, n);
    return out[0..2];
}

pub fn mapPairs(alloc: std.mem.Allocator, params: []const ast_mod.AST, args: []const ast_mod.AST, pairs: []const ast_mod.AST.Pair) anyerror![]ast_mod.AST.Pair {
    const out = try alloc.alloc(ast_mod.AST.Pair, pairs.len);
    for (pairs, 0..) |p, i| {
        out[i].left = try substitute(alloc, params, args, p.left);
        out[i].right = try substitute(alloc, params, args, p.right);
    }
    return out;
}

/// freeAST releases the structured children of an owned AST tree. Atom nodes
/// (Symbol/String/Number/Prim/Ref/Comment/Newline) carry slices into source
/// text and are intentionally not freed.
pub fn freeAST(alloc: std.mem.Allocator, node: ast_mod.AST) void {
    switch (node.parsed) {
        .SExpr => |nodes| freeSlice(alloc, nodes),
        .Tuple => |nodes| freeSlice(alloc, nodes),
        .Array => |nodes| freeSlice(alloc, nodes),
        .Body => |elems| {
            for (elems) |elem| switch (elem) {
                .assign => |a| freeAST(alloc, a.value),
                .single => |expr| {
                    freeAST(alloc, expr.*);
                    alloc.destroy(expr);
                },
            };
            alloc.free(elems);
        },
        .Lambda => |children| freeSlice(alloc, children),
        .Lazy => |children| freeSlice(alloc, children),
        .Table => |table| {
            for (table.rows) |p| {
                freeAST(alloc, p.left);
                freeAST(alloc, p.right);
            }
            alloc.free(table.rows);
        },
        .Inputs => |rows| {
            for (rows) |p| {
                freeAST(alloc, p.left);
                freeAST(alloc, p.right);
            }
            alloc.free(rows);
        },
        else => {},
    }
}

pub fn freeSlice(alloc: std.mem.Allocator, nodes: []const ast_mod.AST) void {
    for (nodes) |n| freeAST(alloc, n);
    alloc.free(nodes);
}
