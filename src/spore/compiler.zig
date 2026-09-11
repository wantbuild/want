const std = @import("std");
const ast_mod = @import("ast.zig");
const Parser = @import("parser.zig").Parser;
const ParseError = @import("parser.zig").ParseError;
pub const Diagnostics = @import("diag.zig").Diagnostics;
pub const Diagnostic = @import("diag.zig").Diagnostic;
const vm = @import("mvm");
const myc = @import("mycelium");
const stores = @import("stores");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");

/// CompileError is the error set returned by Compiler.compile. It extends the
/// parser's error set (compilation parses the package files) and the
/// allocator's own error.
pub const CompileError = ParseError || error{
    UndefinedSymbol,
    DuplicateSymbol,
    UnknownDirective,
    ExpectedDirective,
    InvalidDirective,
    DuplicateMain,
    UndefinedMain,
    NestedFileName,
    UnsortedFileSlice,
    UnsupportedBody,
    UnsupportedExpr,
    /// UnknownPrim is raised when an AST `#name` token (at the head of an
    /// SExpr or in a value position) names something that is not one of the
    /// compiler's primitives. It is a semantic error, unlike a syntax error:
    /// the parse accepts any `#name` and the compiler rejects unknown ones.
    UnknownPrim,
    ExpectedSymbol,
    TooManyParameters,
    ExpectedMatchTable,
    EmptyMatch,
    MatchValueNotConstant,
    MatchTypeMismatch,
    MatchTypeUnknown,
    WrongMainType,
    ExpectedInit,
    /// AddTypeMismatch is raised by `#add` when its arguments are not two
    /// equally-sized Array[Bit, n] values.
    AddTypeMismatch,
    /// AddWidthUnsupported is raised by `#add` when its (equally-sized)
    /// arguments are not a supported width. Only Array[Bit, 32] is supported
    /// for now.
    AddWidthUnsupported,
    /// CannotInfer is raised by compileAST when an expected mycelium type is
    /// supplied but the compiler cannot figure out how to compile an AST node
    /// into that type.
    CannotInfer,
    /// Ambiguous is raised by compileAST when no expected type is supplied and
    /// the node's type cannot be determined by the normal rules.
    Ambiguous,
    /// MacroArity is raised when a macro is called with a number of arguments
    /// that does not match the number of parameters it declares.
    MacroArity,
    /// ExpectedMacroParams is raised when a `#macro` definition's first
    /// argument is not a tuple of symbols.
    ExpectedMacroParams,
    /// CannotCloseOver is raised when a `#proc` lambda references a variable
    /// from the enclosing scope that would have to be captured at runtime:
    /// a proc has no closure-context parameter, so the variable cannot be
    /// closed over at compile time.
    CannotCloseOver,
    /// ExpectedLambdaValue is raised when a `#proc`/`#closure` directive is
    /// applied to something other than a lambda expression.
    ExpectedLambdaValue,
    /// StructExpectedTable is raised when a Struct typed literal's value is
    /// not a name-keyed Table.
    StructExpectedTable,
    /// StructArityMismatch is raised when a Struct literal names a different
    /// number of fields than the struct declares.
    StructArityMismatch,
    /// StructUnknownField is raised when a Struct literal names a field the
    /// struct does not declare.
    StructUnknownField,
    /// StructDuplicateField is raised when a Struct literal names a declared
    /// field more than once.
    StructDuplicateField,
    /// StructTooManyFields is raised when a Struct declares more than 255
    /// fields (the StructDesc index is a single byte).
    StructTooManyFields,
    /// UnionExpectedTable is raised when a TaggedUnion typed literal's value
    /// is not a name-keyed Table.
    UnionExpectedTable,
    /// UnionNotSingleCase is raised when a TaggedUnion literal does not name
    /// exactly one case.
    UnionNotSingleCase,
    /// UnionUnknownCase is raised when a TaggedUnion literal names a case the
    /// union does not declare.
    UnionUnknownCase,
    /// UnionWidthUnknown is raised when a TaggedUnion case type has no
    /// statically-known width, so its literal cannot be lowered.
    UnionWidthUnknown,
    /// UnionTooManyCases is raised when a TaggedUnion declares more than 255
    /// cases (the SumInfo index is a single byte).
    UnionTooManyCases,
    /// ListSetUnsupported is raised when call-syntax assignment `(l i v)` is
    /// used on a List: lists are immutable refs with no set lowering, so
    /// only arrays support slot assignment.
    ListSetUnsupported,
    /// NoFieldNames is raised when field-access call syntax is used on a
    /// Distinct whose mark is not a name-index list (a StructDesc or
    /// SumInfo), so its fields cannot be named.
    NoFieldNames,
    /// MainArity is raised when the `(main ...)` directive's argument is a
    /// lambda-valued def declaring more than one parameter: main is a function
    /// of exactly one argument (or zero, for a constant entrypoint).
    MainArity,
    /// NotAProc is raised when a call site's head resolves to a value that is
    /// not a Proc (its descriptor is not a `.proc`), so it cannot be applied.
    NotAProc,
    /// ApplyArgTypeMismatch is raised when a call argument's static type
    /// disagrees with the callee's declared parameter type (the `.in` field of
    /// the callee's Proc descriptor).
    ApplyArgTypeMismatch,
};

pub const preamble = @embedFile("preamble.sp");

/// declaredParamsAt builds the declared parameter product of a lambda: each
/// parameter resolves via resolveType to its real type (String, FS, Port,
/// ...), and a parameter whose annotation fails to resolve (or is AnyValue)
/// becomes an opaque 544-bit AnyValue cell. It is the user-visible In of a
/// multi-parameter proc (and of a closure's In field).
fn declaredParamsAt(io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, asts: *const AstIndex, params: []const ast_mod.AST.Pair) !myc.AnyType {
    const fields = try std.heap.page_allocator.allocWithOptions(myc.AnyType, params.len, std.mem.Alignment.@"1", null);
    defer std.heap.page_allocator.free(fields);
    for (params, 0..) |pair, k| {
        const ty = resolveType(std.heap.page_allocator, io, wo, ro, file_scope, asts, pair.right) catch myc.dyn.Type{ .any_value = .{} };
        fields[k] = try anyTypeFor(io, wo, ty);
    }
    return structAnyType(io, wo, .product, fields);
}

/// paramCellAt resolves a single parameter's declared type to its AnyType
/// descriptor. A one-parameter proc's input is the parameter cell itself (the
/// mvm apply hands the marshalled argument as the proc's whole input), so the
/// "product" is not nested for a single parameter. A parameter whose annotation
/// fails to resolve (or is AnyValue) becomes an opaque AnyValue cell.
fn paramCellAt(io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, asts: *const AstIndex, pair: ast_mod.AST.Pair) !myc.AnyType {
    const ty = resolveType(std.heap.page_allocator, io, wo, ro, file_scope, asts, pair.right) catch myc.dyn.Type{ .any_value = .{} };
    return anyTypeFor(io, wo, ty);
}

/// declaredInputAt is the full input descriptor of a proc/closure lambda: the
/// declared parameter cell for a one-parameter proc, the declared parameter
/// product for a multi-parameter proc, the empty product for a zero-parameter
/// proc, and Product[Ctx, In] for closures where Ctx is the product of the
/// captured variables' types (the empty product when nothing is captured).
/// A parameter whose annotation fails to resolve (or is AnyValue) becomes an
/// opaque AnyValue cell.
fn declaredInputAt(io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, asts: *const AstIndex, params: []const ast_mod.AST.Pair, closure: bool, captures: []const Capture) !myc.AnyType {
    const in_at = if (params.len == 1)
        try paramCellAt(io, wo, ro, file_scope, asts, params[0])
    else
        try declaredParamsAt(io, wo, ro, file_scope, asts, params);
    if (!closure) return in_at;
    const k = captures.len;
    const ctx_fields = try std.heap.page_allocator.allocWithOptions(myc.AnyType, k, std.mem.Alignment.@"1", null);
    defer std.heap.page_allocator.free(ctx_fields);
    for (captures, 0..) |cap, i| ctx_fields[i] = capType(io, wo, cap) catch try anyTypeFor(io, wo, .{ .any_value = .{} });
    const ctx_at = try structAnyType(io, wo, .product, ctx_fields);
    const fields = try std.heap.page_allocator.allocWithOptions(myc.AnyType, 2, std.mem.Alignment.@"1", null);
    defer std.heap.page_allocator.free(fields);
    fields[0] = ctx_at;
    fields[1] = in_at;
    return structAnyType(io, wo, .product, fields);
}

/// MaxParams bounds the number of parameters a lambda may declare; the
/// comptime dispatch below is bounded by it.
const MaxParams = 32;

/// proc_input_flag is recorded in a Proc value's type2.data to mark a proc
/// whose input is In-only, i.e. compiled without the closure-context first
/// parameter (a plain lambda). Closures keep data at 0: their input is
/// Product[Ctx, In]. Call sites read the flag to build the right input shape.
/// type2.data is otherwise unused for PROC types.
const proc_input_flag: u24 = 1;

/// LambdaKind selects how a Lambda is compiled:
///
///   * `.auto` — compile a closure only when the lambda closes over any
///     enclosing-scope variable; otherwise compile a plain proc.
///   * `.closure` — always compile a closure (Product[Ctx, In] input), even
///     when the closure context is Unit.
///   * `.proc` — always compile a plain proc (In-only input); a lambda that
///     closes over enclosing-scope variables is an error, since those cannot
///     be closed over at compile time.
const LambdaKind = enum { auto, closure, proc };

/// Capture is an enclosing-scope variable a lambda's body references: its
/// name plus the binding's statically-known type (the node belongs to the
/// enclosing program and is never used directly by the lambda).
const Capture = struct {
    name: []const u8,
    code: Code,
};

/// lambdaDirectiveValue recognizes a `(#proc <lambda>)` / `(#closure
/// <lambda>)` directive value: an SExpr whose head resolves to the matching
/// primitive and whose single argument is a Lambda. It returns null for any
/// other node, and ExpectedLambdaValue when the head matches but the
/// argument is not a Lambda.
fn lambdaDirectiveValue(prims: *const PrimTable, node: ast_mod.AST) anyerror!?struct { kind: LambdaKind, lambda: ast_mod.AST.Lambda } {
    const children = switch (node.parsed) {
        .SExpr => |c| c,
        else => return null,
    };
    if (children.len != 2) return null;
    const p = resolveHeadPrim(prims, children) orelse return null;
    const kind: LambdaKind = switch (p) {
        ._proc => .proc,
        .closure => .closure,
        else => return null,
    };
    const lambda = switch (children[1].parsed) {
        .Lambda => |l| l,
        else => return error.ExpectedLambdaValue,
    };
    return .{ .kind = kind, .lambda = lambda };
}

/// lambdaValueOf returns the Lambda a definition's value denotes, either a
/// bare Lambda or one wrapped in a `(#proc ...)`/`(#closure ...)` directive.
/// A malformed directive yields null here; toAnyValue reports it.
fn lambdaValueOf(prims: *const PrimTable, node: ast_mod.AST) ?ast_mod.AST.Lambda {
    if (node.parsed == .Lambda) return node.parsed.Lambda;
    const children = switch (node.parsed) {
        .SExpr => |c| c,
        else => return null,
    };
    if (children.len != 2) return null;
    switch (resolveHeadPrim(prims, children) orelse return null) {
        ._proc, .closure => {},
        else => return null,
    }
    return switch (children[1].parsed) {
        .Lambda => |l| l,
        else => null,
    };
}

/// CaptureWalker collects the enclosing-scope variables a lambda's body
/// references. Names bound by the lambda itself — its parameters, `#let`
/// bindings inside the body, and inner lambdas' parameters — are not
/// captures. Call heads are skipped: they resolve at compile time through the
/// values/builtins indexes. Nested lambdas are skipped entirely: they are
/// analyzed when they are compiled. Names that resolve nowhere are left for
/// body compilation to report as undefined symbols.
const CaptureWalker = struct {
    alloc: std.mem.Allocator,
    prims: *const PrimTable,
    parent: *const Scope,
    bound: std.StringHashMap(void),
    captures: std.ArrayList(Capture),

    fn init(alloc: std.mem.Allocator, prims: *const PrimTable, parent: *const Scope) CaptureWalker {
        return .{
            .alloc = alloc,
            .prims = prims,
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
            .Product => |children| for (children) |c| try self.walkNode(c),
            .Array => |children| for (children) |c| try self.walkNode(c),
            .Body => |children| for (children) |c| try self.walkNode(c),
            .Table => |pairs| for (pairs) |pair| try self.walkNode(pair.right),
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
        const prim = resolveHeadPrim(self.prims, children);
        if (prim) |p| {
            // A `#let` table binds its keys within its body only: the binding
            // values are walked first (they see the outer names), then the
            // keys shadow for the body, then the shadowing is reverted. A
            // side-effectful `#let x e` binds x into the current scope for the
            // rest of the enclosing lambda body: its value is walked first,
            // then x is marked bound and NOT reverted.
            if (p == .let and children.len == 3) {
                switch (children[1].parsed) {
                    .Table => |table| {
                        for (table) |pair| try self.walkNode(pair.right);
                        var added: [MaxParams][]const u8 = undefined;
                        var n_added: usize = 0;
                        for (table) |pair| {
                            const nm = switch (pair.left.parsed) {
                                .Symbol => |s| s,
                                else => continue,
                            };
                            if (self.bound.contains(nm)) continue;
                            if (n_added >= added.len) break;
                            try self.bound.put(nm, {});
                            added[n_added] = nm;
                            n_added += 1;
                        }
                        try self.walkNode(children[2]);
                        for (added[0..n_added]) |nm| {
                            _ = self.bound.remove(nm);
                        }
                        return;
                    },
                    .Symbol => |nm| {
                        try self.walkNode(children[2]);
                        if (!self.bound.contains(nm)) {
                            try self.bound.put(nm, {});
                        }
                        return;
                    },
                    else => {},
                }
            }
            // A `#typed` type expression is not value-compiled; only the
            // value argument is walked.
            if (p == .typed and children.len == 3) {
                return self.walkNode(children[2]);
            }
        }
        // The head of an application resolves at compile time (a module-level
        // value), so only the arguments are walked as references.
        for (children[1..]) |c| try self.walkNode(c);
    }
};

/// collectCaptures returns the enclosing-scope variables `lambda`'s body
/// references, in first-encountered order and deduplicated. `parent` is the
/// scope at the lambda's position; null means the lambda has no enclosing
/// scope (a top-level definition), so it can never close over anything. The
/// returned slice is owned by `alloc`.
fn collectCaptures(alloc: std.mem.Allocator, prims: *const PrimTable, lambda: ast_mod.AST.Lambda, parent: ?*const Scope) ![]Capture {
    const p = parent orelse return try alloc.alloc(Capture, 0);
    var w = CaptureWalker.init(alloc, prims, p);
    defer w.deinit();

    // The lambda's own parameters shadow enclosing names.
    for (lambda[0].parsed.Table) |pair| {
        switch (pair.left.parsed) {
            .Symbol => |s| try w.bound.put(s, {}),
            else => {},
        }
    }
    try w.walkNode(lambda[2]);

    return w.captures.toOwnedSlice(alloc);
}

/// numWidth returns the smallest bit width that can hold `v`: 1 bit for 0/1,
/// 8 for a byte, otherwise 16 (the largest value imm can encode is 24 bits,
/// and match value constants are limited to u16).
fn numWidth(v: u16) u8 {
    if (v <= 1) return 1;
    if (v <= 0xFF) return 8;
    return 16;
}

pub const File = struct {
    name: []const u8,
    contents: []const u8,
};

pub const FileSlice = []const File;

pub const Symbol = []const u8;

pub const ModuleImportFn = *const fn (data: *anyopaque, io: std.Io, wo: stores.WO, pkgpath: []const u8) anyerror!Module;

pub const ModuleImporter = struct {
    data: *anyopaque,
    func: ModuleImportFn,
};

pub const NSEntry = zmyc.assertType(struct {
    key: myc.String,
    value: myc.AnyValue,
});

pub const NS = myc.List(zmyc.typeOfMarshal(NSEntry));

pub const Module = struct {
    ns: NS,
    src: wantfs.Root,
    /// init is the module's entrypoint Proc, set by the `(main ...)`
    /// directive. When present it is always a Proc[In, Out] value: a
    /// lambda's Proc[Product[Ctx, In], Out] promoted to main (context
    /// stripped), a Proc[In, Out] used as-is, or, for a non-Procc
    /// compile-time constant, a synthesized Proc[{}, Out] whose single DATA
    /// node returns it.
    init: ?myc.AnyValue,
};

// AstIndex and ValueIndex hold the in-memory compile state. They are not the
// marshalled form; the marshallable NS is built from ValueIndex by compile.
const AstIndex = std.HashMapUnmanaged(
    Symbol,
    ast_mod.AST,
    std.hash_map.StringContext,
    std.hash_map.default_max_load_percentage,
);

const ValueIndex = std.HashMapUnmanaged(
    Symbol,
    myc.AnyValue,
    std.hash_map.StringContext,
    std.hash_map.default_max_load_percentage,
);

/// MacroDef is a compile-time macro: a tuple of parameter symbols whose
/// occurrences in `body` are replaced by the call's arguments. Macros have
/// no runtime representation, so they are dropped from module output.
const MacroDef = struct {
    params: []const ast_mod.AST,
    body: ast_mod.AST,
};

/// MacroIndex maps a macro name to its definition. Keys are slices into
/// source text (the preamble or a package file), so they are not owned.
const MacroIndex = std.StringHashMap(MacroDef);

/// Prim is the compiler's notion of a primitive. It is the closed set of
/// primitives the compiler knows how to lower; AST `#name` tokens are just the
/// name string, resolved to a Prim here (or rejected with UnknownPrim when the
/// name is not a primitive).
const Prim = enum {
    eval,
    apply,
    let,
    _const,
    interact,
    post,
    load,
    unwrapAnyValue,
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
    list,
    typed,

    uncraft,
    which,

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

/// primFromName resolves a primitive's name (from an AST `#name` token) to
/// the compiler's Prim, or null when the name is not a primitive.
fn primFromName(name: []const u8) ?Prim {
    const prims = .{
        .{ "eval", Prim.eval },
        .{ "apply", Prim.apply },
        .{ "let", Prim.let },
        .{ "const", Prim._const },
        .{ "interact", Prim.interact },
        .{ "post", Prim.post },
        .{ "load", Prim.load },
        .{ "unwrapAnyValue", Prim.unwrapAnyValue },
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
        .{ "list", Prim.list },
        .{ "typed", Prim.typed },
        .{ "uncraft", Prim.uncraft },
        .{ "which", Prim.which },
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

/// PrimTable maps a symbol's name to the primitive it resolves to, as
/// declared by the preamble's `(def X #prim)` directives. The compiler uses it
/// to resolve Symbols to primitives at compile time.
const PrimTable = std.StringHashMap(Prim);

// ImportMap holds the Modules a single file imports from, keyed by package
// path. Imports only pollute the namespace of the file that declares them.
const ImportMap = std.StringHashMap(Module);

// FileScope maps the aliases visible in a single file's namespace to values.
// Imported modules dump `{path}.{symbol}` entries here. A type alias is
// exported as a value whose dynamic type is an AnyType — "a value that is a
// type" — so resolveTypeSym recovers it by unwrapping that value. Keys are
// duplicated and owned by the scope, freed on deinit.
const FileScope = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMap(myc.AnyValue),

    fn init(allocator: std.mem.Allocator) FileScope {
        return .{ .allocator = allocator, .map = std.StringHashMap(myc.AnyValue).init(allocator) };
    }

    fn deinit(self: *FileScope) void {
        var it = self.map.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.map.deinit();
    }

    fn get(self: *const FileScope, key: []const u8) ?myc.AnyValue {
        return self.map.get(key);
    }

    fn put(self: *FileScope, key: []const u8, value: myc.AnyValue) !void {
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        try self.map.put(owned, value);
    }
};

/// Code is a compiled expression: the program node it lowered to plus its
/// statically-known bit width (null when the width is dynamic, e.g. an
/// untyped parameter or a function call).
const Code = struct {
    node: myc.ProgBuilder.Node,
    bits: ?u16 = null,
    /// ty is the statically-known mycelium type of the expression, used by
    /// compileAST to check or coerce an expression against an expected type.
    /// null when the type is dynamic (an untyped parameter, a call) or not
    /// tracked by the (width-based) type model.
    ty: ?myc.dyn.Type = null,
};

/// Expect classifies a mycelium expected type into what the spore compiler
/// can statically check against. spore's type model tracks bit widths, so an
/// expected `bit` or `Array[Bit, n]` becomes a concrete width; `any_value`,
/// `any_type` and opaque accept anything; anything else spore cannot
/// synthesize from an expression and is `other`.
const Expect = union(enum) {
    any,
    bitwidth: u16,
    other,
};

/// classifyExpected maps a mycelium type descriptor to an Expect.
fn classifyExpected(exp: myc.dyn.Type) Expect {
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
fn typesMatch(got: myc.dyn.Type, want: myc.dyn.Type) bool {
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

/// listCatType returns the common static type of two List-typed operands
/// (their element types must match), or null when either operand is not a
/// statically-known List. It drives the `concat` lowering: two Strings
/// concatenate to a flat List rather than a nested Product.
fn listCatType(a: ?myc.dyn.Type, b: ?myc.dyn.Type) ?myc.dyn.Type {
    if (a == null or b == null) return null;
    const at = a.?;
    const bt = b.?;
    if (at != .list or bt != .list) return null;
    if (at.list.elem.type2.code != bt.list.elem.type2.code) return null;
    if (at.list.elem.ref.cid != bt.list.elem.ref.cid) return null;
    return at;
}

/// bitWidthTy returns the mycelium type of a width-n bit string: Array[Bit, n].
/// The Bit element descriptor is posted (rather than a zero-ref placeholder),
/// since the runtime type model loads descriptors out of the store.
fn bitWidthTy(io: std.Io, wo: stores.WO, width: u32) !myc.dyn.Type {
    return .{ .array = .{ .elem = try anyTypeFor(io, wo, .{ .bit = .{} }), .len = width } };
}

/// portType returns the structural spore Port type: both motor and sensor are
/// opaque AnyTypes (void), matching what `myc.Port(void, void)` produces.
/// Spore has no first-class motor/sensor types yet, so every `(Port M S)`
/// reference collapses to the same opaque structural type.
fn portType(io: std.Io, wo: stores.WO) !myc.dyn.Type {
    return .{ .port = .{ .motor = try anyTypeFor(io, wo, .{ .product = &.{} }), .sensor = try anyTypeFor(io, wo, .{ .product = &.{} }) } };
}

/// opaqueRefType is the natural type of a bare CID literal: a reference to an
/// opaque pointee (`Ref(Opaque)`), i.e. a 256-bit content address with no
/// statically-known pointee type. In a `(Ref T)` position a CID coerces to the
/// typed reference instead.
fn opaqueRefType(io: std.Io, wo: stores.WO) !myc.dyn.Type {
    return .{ .ref = .{ .elem = try anyTypeFor(io, wo, .{ .opaque_ = .{} }) } };
}

/// InvalidTypeExpr is raised when a type expression cannot be resolved to a
/// mycelium type at compile time.
const InvalidTypeExpr = error.InvalidTypeExpr;

/// TypeName is the head of a type application SExpr: `(Product ...)`,
/// `(Sum ...)`, `(List T)`, `(Array T n)`, `(Port M S)`, `(Proc I O)`,
/// `(Struct {name: T, ...})`, `(TaggedUnion {name: T, ...})`.
const TypeName = union(enum) {
    product,
    sum,
    list,
    array,
    port,
    proc,
    ref,
    @"struct",
    @"union",
};

/// resolveTypeName maps a symbol to the type constructor it names, or null.
fn resolveTypeName(sym: []const u8) ?TypeName {
    if (std.mem.eql(u8, sym, "Product")) return .product;
    if (std.mem.eql(u8, sym, "Sum")) return .sum;
    if (std.mem.eql(u8, sym, "List")) return .list;
    if (std.mem.eql(u8, sym, "Array")) return .array;
    if (std.mem.eql(u8, sym, "Port")) return .port;
    if (std.mem.eql(u8, sym, "Proc")) return .proc;
    if (std.mem.eql(u8, sym, "Ref")) return .ref;
    if (std.mem.eql(u8, sym, "Struct")) return .@"struct";
    if (std.mem.eql(u8, sym, "TaggedUnion")) return .@"union";
    return null;
}

/// anyTypeBytes is the tight (padding-free) byte length of an AnyType value.
const anyTypeBytes = (@bitSizeOf(myc.AnyType) + 7) / 8;

/// tightBytes returns the packed (padding-free) byte representation of a
/// packed struct value: `@sizeOf` includes alignment padding, but mycelium
/// values are serialized back-to-back at their packed bit size, so constants
/// must be recorded without that trailing padding.
fn tightBytes(comptime T: type, x: *const T) []const u8 {
    return std.mem.asBytes(x)[0 .. @bitSizeOf(T) / 8];
}

/// structAnyType packs `fields` into a Product/Sum type descriptor and returns
/// the resulting AnyType.
fn structAnyType(io: std.Io, wo: stores.WO, comptime kind: enum { product, sum }, fields: []align(1) const myc.AnyType) !myc.AnyType {
    const n = fields.len;
    const buf = try std.heap.page_allocator.alloc(u8, n * anyTypeBytes);
    defer std.heap.page_allocator.free(buf);
    for (fields, 0..) |f, i| {
        const fb = std.mem.asBytes(&f);
        @memcpy(buf[i * anyTypeBytes ..][0..anyTypeBytes], fb[0..anyTypeBytes]);
    }
    const cid = try wo.post(io, buf);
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
fn anyTypeFor(io: std.Io, wo: stores.WO, ty: myc.dyn.Type) !myc.AnyType {
    return ty.toAnyType(io, wo);
}

const distinctTypeBytes = @bitSizeOf(myc.DistinctType) / 8;

/// distinctAnyType posts a Distinct descriptor (base type plus StructDesc
/// mark) and returns the AnyType for it. The descriptor is a plain blob
/// posted directly, since types.post does not recognize Distinct.
fn distinctAnyType(io: std.Io, wo: stores.WO, d: myc.DistinctType) !myc.AnyType {
    const buf = try std.heap.page_allocator.alloc(u8, distinctTypeBytes);
    defer std.heap.page_allocator.free(buf);
    @memcpy(buf, std.mem.asBytes(&d)[0..distinctTypeBytes]);
    const cid = try wo.post(io, buf);
    return .{ .ref = .{ .cid = cid }, .type2 = myc.Type2.Distinct };
}
/// StructDescEntry is one row of a StructDesc: a field name and its index in
/// the underlying Product. It mirrors the preamble's `(Product String Byte)`.
const StructDescEntry = struct {
    name: myc.String,
    index: myc.Byte,
};

const StructDescM = myc.List(zmyc.typeOfMarshal(StructDescEntry));

/// buildStructDesc marshals a layout's field names (in declaration order,
/// paired with their indices) into the StructDesc mark value of a Struct's
/// Distinct type.
fn buildStructDesc(io: std.Io, wo: stores.WO, layout: StructLayout) anyerror!myc.AnyValue {
    return buildNameIndexDesc(io, wo, layout.fields, error.StructTooManyFields);
}

/// buildSumInfo marshals a union layout's case names (in declaration order,
/// paired with their indices) into the SumInfo mark value of a TaggedUnion's
/// Distinct type.
fn buildSumInfo(io: std.Io, wo: stores.WO, layout: UnionLayout) anyerror!myc.AnyValue {
    return buildNameIndexDesc(io, wo, layout.fields, error.UnionTooManyCases);
}

fn buildNameIndexDesc(io: std.Io, wo: stores.WO, fields: []const StructLayoutField, too_many: anyerror) anyerror!myc.AnyValue {
    const n = fields.len;
    if (n > 255) return too_many;
    const entries = try std.heap.page_allocator.alloc(StructDescEntry, n);
    defer std.heap.page_allocator.free(entries);
    for (fields, 0..) |f, i| {
        entries[i] = .{ .name = try myc.String.init(io, wo, f.name), .index = @intCast(i) };
    }
    const desc_value = try zmyc.marshal([]StructDescEntry, io, wo, entries[0..n]);
    return myc.AnyValue.init(StructDescM, io, wo, desc_value);
}

/// byteType returns the mycelium type of a Byte (Array[Bit, 8]).
fn byteType(io: std.Io, dst: stores.WO) !myc.DynType {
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
fn makeProcValue(io: std.Io, wo: stores.WO, input_at: myc.AnyType, out_at: myc.AnyType, anyprog: myc.AnyProg, flag: u24) !myc.AnyValue {
    const proc_at = try myc.AnyType.init(myc.ProcType, io, wo, .{ .in = input_at, .out = out_at });
    const PT = myc.Proc(anyopaque, anyopaque);
    const ref = try myc.post(PT, io, wo, PT{ .prog = anyprog });
    var v = myc.AnyValue{ .ref = .{ .cid = ref.cid }, ._type = proc_at };
    v._type.type2.data = flag;
    return v;
}

/// mainInputAt is main's input AnyType: a proc-shaped lambda's input (the
/// single parameter cell of a one-argument main, or the empty product) is
/// reused as-is, since it is already the user-visible In; a closure-shaped
/// lambda's input has its closure-context first field stripped, so the
/// lambda's In (the second field) becomes the entrypoint input.
fn mainInputAt(io: std.Io, wo: stores.WO, ro: stores.RO, proc_value: myc.AnyValue) !myc.AnyType {
    _ = wo;
    var ht = try myc.dyn.ManType.init(io, std.heap.page_allocator, ro, proc_value._type);
    defer ht.deinit();
    const pd = switch (ht.x) {
        .proc => |p| p,
        else => return error.WrongMainType,
    };
    if (proc_value._type.type2.data == proc_input_flag) return pd.in;
    // Closure-shaped: strip the closure-context first field. In is the second
    // field: the single parameter cell, or the empty product.
    const in_ty = try typeFromAnyType(std.heap.page_allocator, io, ro, pd.in);
    switch (in_ty) {
        .product => |fs| {
            if (fs.len >= 2) return fs[1];
            return pd.in;
        },
        else => return pd.in,
    }
}

/// lambdaOutType is the resolved return AnyType of a lambda: the full return
/// type when it resolves, else the simpler expected type, else AnyValue.
fn lambdaOutType(io: std.Io, wo: stores.WO, ret_ty: ?myc.dyn.Type, expected: ?myc.dyn.Type) !myc.AnyType {
    if (ret_ty) |rt| return try anyTypeFor(io, wo, rt);
    if (expected) |et| return try anyTypeFor(io, wo, et);
    return try anyTypeFor(io, wo, .{ .any_value = .{} });
}

/// capType returns the declared type of a captured variable's Ctx slot: the
/// binding's statically-known mycelium type when tracked, else an AnyValue.
fn capType(io: std.Io, wo: stores.WO, cap: Capture) !myc.AnyType {
    const ty = cap.code.ty orelse return anyTypeFor(io, wo, .{ .any_value = .{} });
    return anyTypeFor(io, wo, ty);
}

/// typeFromAnyType recovers a mycelium dyn.Type from its posted descriptor.
/// The descriptor's composite product/sum field slices are read out of the
/// store and deep-copied into `alloc`, so the returned type outlives the
/// short-lived ManType used to decode it.
fn typeFromAnyType(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, at: myc.AnyType) !myc.dyn.Type {
    var ht = try myc.dyn.ManType.init(io, alloc, ro, at);
    defer ht.deinit();
    return dupDynType(alloc, ht.x);
}

/// resolveType resolves a spore type expression (a `def` value) to a mycelium
/// dyn.Type. It understands the built-in type constructors and the prelude
/// aliases; named types are resolved by re-evaluating their `def` AST from
/// `ast_index`, or, for a compound `{pkg}.{symbol}` name, from the imported
/// module's type alias dumped into `file_scope`.
fn resolveType(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, node: ast_mod.AST) anyerror!myc.dyn.Type {
    return switch (node.parsed) {
        .Symbol => |s| try resolveTypeSym(allocator, io, wo, ro, file_scope, ast_index, s),
        .SExpr => |children| try resolveTypeSExpr(allocator, io, wo, ro, file_scope, ast_index, children),
        else => error.InvalidTypeExpr,
    };
}

fn resolveTypeSym(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, s: []const u8) anyerror!myc.dyn.Type {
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
        if (v._type.type2.code == .ANY_TYPE and v.ref.cid != 0) {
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
const StructLayoutField = struct {
    name: []const u8,
    ty: myc.dyn.Type,
};

/// StructLayout is the compile-time description of a `(Struct {name: T, ...})`
/// type: its fields in declaration order. The mark's name->index map and the
/// base product both derive from it.
const StructLayout = struct {
    fields: []const StructLayoutField,
};

const max_type_alias_depth = 32;

/// resolveStructLayout resolves `node` (transitively, through type aliases)
/// to a `Struct {name: T, ...}` layout, or returns null when `node` does not
/// denote a Struct. The returned layout's slice is owned by `alloc`.
fn resolveStructLayout(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, node: ast_mod.AST) anyerror!?StructLayout {
    return resolveStructLayoutDepth(alloc, io, wo, ro, file_scope, ast_index, node, 0);
}

fn resolveStructLayoutDepth(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, node: ast_mod.AST, depth: usize) anyerror!?StructLayout {
    if (depth >= max_type_alias_depth) return null;
    switch (node.parsed) {
        // A Symbol is a defined type: follow its `def` value.
        .Symbol => |s| {
            if (ast_index.get(s)) |def| {
                return resolveStructLayoutDepth(alloc, io, wo, ro, file_scope, ast_index, def, depth + 1);
            }
            return null;
        },
        .SExpr => |children| {
            if (children.len != 2) return null;
            const head = switch (children[0].parsed) {
                .Prim => |p| primFromName(p) == .Struct,
                .Symbol => |s| std.mem.eql(u8, s, "Struct"),
                else => false,
            };
            if (!head) return null;
            const table = switch (children[1].parsed) {
                .Table => |t| t,
                else => return error.InvalidTypeExpr,
            };
            const fields = try alloc.alloc(StructLayoutField, table.len);
            var i: usize = 0;
            for (table) |pair| {
                const nm = switch (pair.left.parsed) {
                    .Symbol => |s| s,
                    else => return error.InvalidTypeExpr,
                };
                fields[i] = .{ .name = nm, .ty = try resolveType(alloc, io, wo, ro, file_scope, ast_index, pair.right) };
                i += 1;
            }
            return .{ .fields = fields };
        },
        else => return null,
    }
}

/// buildStructType resolves a Struct layout into its Distinct value: base is
/// the product of the fields' types (in declaration order), mark is the
/// StructDesc. The returned AnyType is the posted Distinct descriptor.
fn buildStructType(io: std.Io, wo: stores.WO, layout: StructLayout) anyerror!struct { d: myc.DistinctType, at: myc.AnyType } {
    var fields = try std.heap.page_allocator.allocWithOptions(myc.AnyType, layout.fields.len, std.mem.Alignment.@"1", null);
    defer std.heap.page_allocator.free(fields);
    for (layout.fields, 0..) |f, i| fields[i] = try anyTypeFor(io, wo, f.ty);
    const base = try structAnyType(io, wo, .product, fields);
    const mark = try buildStructDesc(io, wo, layout);
    const d = myc.DistinctType{ .base = base, .mark = mark };
    return .{ .d = d, .at = try distinctAnyType(io, wo, d) };
}

/// UnionLayout is the compile-time description of a `(TaggedUnion {name: T,
/// ...})` type: its cases in declaration order. The mark's name->index map
/// and the base Sum both derive from it.
const UnionLayout = struct {
    fields: []const StructLayoutField,
};

/// resolveUnionLayout resolves `node` (transitively, through type aliases)
/// to a `TaggedUnion {name: T, ...}` layout, or returns null when `node`
/// does not denote a TaggedUnion. The returned layout's slice is owned by
/// `alloc`.
fn resolveUnionLayout(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, node: ast_mod.AST) anyerror!?UnionLayout {
    return resolveUnionLayoutDepth(alloc, io, wo, ro, file_scope, ast_index, node, 0);
}

fn resolveUnionLayoutDepth(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, node: ast_mod.AST, depth: usize) anyerror!?UnionLayout {
    if (depth >= max_type_alias_depth) return null;
    switch (node.parsed) {
        // A Symbol is a defined type: follow its `def` value.
        .Symbol => |s| {
            if (ast_index.get(s)) |def| {
                return resolveUnionLayoutDepth(alloc, io, wo, ro, file_scope, ast_index, def, depth + 1);
            }
            return null;
        },
        .SExpr => |children| {
            if (children.len != 2) return null;
            const head = switch (children[0].parsed) {
                .Prim => |p| primFromName(p) == .TaggedUnion,
                .Symbol => |s| std.mem.eql(u8, s, "TaggedUnion"),
                else => false,
            };
            if (!head) return null;
            const table = switch (children[1].parsed) {
                .Table => |t| t,
                else => return error.InvalidTypeExpr,
            };
            const fields = try alloc.alloc(StructLayoutField, table.len);
            var i: usize = 0;
            for (table) |pair| {
                const nm = switch (pair.left.parsed) {
                    .Symbol => |s| s,
                    else => return error.InvalidTypeExpr,
                };
                fields[i] = .{ .name = nm, .ty = try resolveType(alloc, io, wo, ro, file_scope, ast_index, pair.right) };
                i += 1;
            }
            return .{ .fields = fields };
        },
        else => return null,
    }
}

/// buildUnionType resolves a TaggedUnion layout into its Distinct value: base
/// is the Sum of the cases' types (in declaration order), mark is the
/// SumInfo. The returned AnyType is the posted Distinct descriptor.
fn buildUnionType(io: std.Io, wo: stores.WO, layout: UnionLayout) anyerror!struct { d: myc.DistinctType, at: myc.AnyType } {
    var fields = try std.heap.page_allocator.allocWithOptions(myc.AnyType, layout.fields.len, std.mem.Alignment.@"1", null);
    defer std.heap.page_allocator.free(fields);
    for (layout.fields, 0..) |f, i| fields[i] = try anyTypeFor(io, wo, f.ty);
    const base = try structAnyType(io, wo, .sum, fields);
    const mark = try buildSumInfo(io, wo, layout);
    const d = myc.DistinctType{ .base = base, .mark = mark };
    return .{ .d = d, .at = try distinctAnyType(io, wo, d) };
}

/// unionCaseBits returns the statically-known bit width (or null when
/// dynamic) of a TaggedUnion case type's Sum slot. Spore's static type
/// model tracks bit and Array(Bit, n) widths, plus Unit (an empty
/// product, width 0). Any other case type (String, AnyValue, a
/// Struct, a nested non-Unit product, ...) has a runtime-dependent
/// alignment, which is out of scope for now.
fn unionCaseBits(ty: myc.dyn.Type) ?usize {
    return switch (ty) {
        .bit => 1,
        .array => |a| blk: {
            if (a.elem.type2.code != .BIT) break :blk null;
            break :blk @as(usize, @intCast(a.len));
        },
        .product => |fields| if (fields.len == 0) 0 else null,
        .any_value => @bitSizeOf(myc.AnyValue),
        else => null,
    };
}

fn resolveTypeSExpr(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, children: []const ast_mod.AST) anyerror!myc.dyn.Type {
    if (children.len == 0) return error.InvalidTypeExpr;
    const head_sym: ?[]const u8 = switch (children[0].parsed) {
        .Symbol => |s| s,
        else => null,
    };
    const tn = if (head_sym) |s| resolveTypeName(s) else null;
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
            return try portType(io, wo);
        },
        .ref => {
            if (children.len != 2) return error.InvalidTypeExpr;
            const elem = try resolveType(allocator, io, wo, ro, file_scope, ast_index, children[1]);
            return .{ .ref = .{ .elem = try anyTypeFor(io, wo, elem) } };
        },
        .@"struct" => {
            // A Struct's type expression is `(Struct {name: T, ...})`. The
            // resolved type is a Distinct whose base is the product of the
            // field types (in declaration order) and whose mark is the
            // StructDesc: field name -> index.
            if (children.len != 2) return error.InvalidTypeExpr;
            const table = switch (children[1].parsed) {
                .Table => |t| t,
                else => return error.InvalidTypeExpr,
            };
            var fields = try allocator.alloc(StructLayoutField, table.len);
            defer allocator.free(fields);
            for (table, 0..) |pair, k| {
                const nm = switch (pair.left.parsed) {
                    .Symbol => |s| s,
                    else => return error.InvalidTypeExpr,
                };
                fields[k] = .{ .name = nm, .ty = try resolveType(allocator, io, wo, ro, file_scope, ast_index, pair.right) };
            }
            const built = try buildStructType(io, wo, .{ .fields = fields });
            return .{ .distinct = built.d };
        },
        .@"union" => {
            // A TaggedUnion's type expression is `(TaggedUnion {name: T, ...})`.
            // The resolved type is a Distinct whose base is the Sum of the case
            // types (in declaration order) and whose mark is the SumInfo:
            // case name -> index.
            if (children.len != 2) return error.InvalidTypeExpr;
            const table = switch (children[1].parsed) {
                .Table => |t| t,
                else => return error.InvalidTypeExpr,
            };
            var fields = try allocator.alloc(StructLayoutField, table.len);
            defer allocator.free(fields);
            for (table, 0..) |pair, k| {
                const nm = switch (pair.left.parsed) {
                    .Symbol => |s| s,
                    else => return error.InvalidTypeExpr,
                };
                fields[k] = .{ .name = nm, .ty = try resolveType(allocator, io, wo, ro, file_scope, ast_index, pair.right) };
            }
            const built = try buildUnionType(io, wo, .{ .fields = fields });
            return .{ .distinct = built.d };
        },
        .proc => {
            return error.InvalidTypeExpr;
        },
    }
}

/// collectFields resolves each field type in a `(Product {...})`/`(Sum ...)`
/// table and appends its serialized AnyType.
fn collectFields(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, children: []const ast_mod.AST, out: *std.ArrayList(myc.AnyType)) anyerror!void {
    if (children.len == 1) return; // empty (Product)/(Sum)
    // Fields are either a name-keyed table `(Product {a: T, ...})` (names
    // are ignored for structural typing) or positional `(Sum A B, ...)`.
    if (children[1].parsed == .Table) {
        for (children[1].parsed.Table) |pair| {
            const ft = try resolveType(allocator, io, wo, ro, file_scope, ast_index, pair.right);
            try out.append(allocator, try anyTypeFor(io, wo, ft));
        }
        return;
    }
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
fn resolveRetType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, macros: *const MacroIndex, ret: ast_mod.AST) anyerror!?myc.dyn.Type {
    if (ret.parsed == .Symbol) {
        const s = ret.parsed.Symbol;
        if (std.mem.eql(u8, s, "AnyValue")) return null;
        if (std.mem.eql(u8, s, "Unit")) return null;
        if (s.len == 2 and s[0] == 'B' and std.ascii.isDigit(s[1])) return null;
        if (s.len == 3 and s[0] == 'B' and std.ascii.isDigit(s[1]) and std.ascii.isDigit(s[2])) return null;
        return resolveType(std.heap.page_allocator, io, wo, ro, file_scope, ast_index, ret) catch null;
    }
    if (ret.parsed != .SExpr) return null;
    var expanded: ?ast_mod.AST = null;
    defer if (expanded) |e| freeAST(alloc, e);
    const ty_ast = if (try expandMacro(alloc, macros, ret)) |e| blk: {
        expanded = e;
        break :blk e;
    } else ret;
    if (ty_ast.parsed != .SExpr and ty_ast.parsed != .Symbol) return null;
    return resolveType(std.heap.page_allocator, io, wo, ro, file_scope, ast_index, ty_ast) catch null;
}

/// flatParamType builds a flat Product descriptor of a lambda's declared
/// parameter types, or null when any annotation is unresolvable. Call sites of
/// 3+ parameter procs craft their concat-built input into this shape so the
/// callee's FIELD parameter bindings (flat indices) resolve correctly.
fn flatParamType(io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, params: []const ast_mod.AST.Pair) ?myc.AnyType {
    if (params.len < 2) return null;
    const fields = std.heap.page_allocator.allocWithOptions(myc.AnyType, params.len, std.mem.Alignment.@"1", null) catch return null;
    defer std.heap.page_allocator.free(fields);
    for (params, 0..) |pair, k| {
        const ty = resolveType(std.heap.page_allocator, io, wo, ro, file_scope, ast_index, pair.right) catch return null;
        fields[k] = anyTypeFor(io, wo, ty) catch return null;
    }
    return structAnyType(io, wo, .product, fields) catch null;
}

/// fitsWidth reports whether value `v` can be represented at bit width `w`
/// without truncation.
fn fitsWidth(v: u16, w: u16) bool {
    return switch (w) {
        1 => v <= 1,
        8 => v <= 0xFF,
        else => v <= 0xFFFF,
    };
}

/// retExpected derives an expected mycelium type from a lambda's return-type
/// expression. The symbols `AnyValue` and `Unit` mean "no constraint"; a
/// `B<n>` symbol constrains the body to a bit string of that width. Unknown
/// or unsupported widths yield null (no constraint), falling back to the
/// normal translation rules.
fn retExpected(io: std.Io, wo: stores.WO, ret: ast_mod.AST) !?myc.dyn.Type {
    // A `(Port M S)` return type resolves to the structural Port type; the
    // motor/sensor arguments are not yet first-class spore types, so they are
    // structurally void.
    if (ret.parsed == .SExpr) {
        const children = ret.parsed.SExpr;
        if (children.len > 0) {
            const head = switch (children[0].parsed) {
                .Prim => |p| primFromName(p) == .Port,
                .Symbol => |s| std.mem.eql(u8, s, "Port"),
                else => false,
            };
            if (head) return try portType(io, wo);
        }
        return null;
    }
    const s = switch (ret.parsed) {
        .Symbol => |s| s,
        else => return null,
    };
    if (std.mem.eql(u8, s, "AnyValue")) return .{ .any_value = .{} };
    if (std.mem.eql(u8, s, "Unit")) return null;
    if (s.len == 2 and s[0] == 'B' and std.ascii.isDigit(s[1])) {
        const n = s[1] - '0';
        if (n == 1 or n == 8) return try bitWidthTy(io, wo, n);
    }
    if (s.len == 3 and s[0] == 'B' and std.ascii.isDigit(s[1]) and std.ascii.isDigit(s[2])) {
        const n: u8 = tryParseTwoDigits(s[1], s[2]) orelse return null;
        if (n == 16) return try bitWidthTy(io, wo, n);
    }
    return null;
}

fn tryParseTwoDigits(hi: u8, lo: u8) ?u8 {
    if (!std.ascii.isDigit(hi) or !std.ascii.isDigit(lo)) return null;
    return (hi - '0') * 10 + (lo - '0');
}

// isAllDigits reports whether every byte of `s` is an ASCII digit.
fn isAllDigits(s: []const u8) bool {
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return s.len > 0;
}

/// paramWidth returns the static bit width declared by a parameter's type
/// annotation when it is a `B<n>` bit-string type, else null. `AnyValue`,
/// Ports, products, etc. have no statically-known width and return null,
/// leaving the parameter untyped ("an arbitrary value").
fn paramWidth(annot: ast_mod.AST) ?u16 {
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

/// boundParam builds the scope Code for a lambda parameter bound to `node`:
/// when the parameter's type annotation declares a static type the binding
/// carries it, so later uses — a `#add` size check, or container call syntax
/// `(xs i)` — can reason about it. `B<n>` annotations carry a bit width;
/// Array/List/Product/Sum/Distinct annotations resolve to their container
/// type. Any other (or unresolvable) annotation leaves the binding untyped.
fn boundParam(io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, asts: *const AstIndex, node: myc.ProgBuilder.Node, annot: ast_mod.AST) !Code {
    const bits = paramWidth(annot);
    if (bits) |w| {
        return .{ .node = node, .bits = w, .ty = try bitWidthTy(io, wo, w) };
    }
    // Array/List/Product/Sum/Distinct annotations give the binding a
    // statically-known container type, enabling call-syntax access —
    // slot access for arrays/lists and field access for products, sums,
    // structs and tagged unions.
    // The resolved type closure outlives the binding; allocate from the
    // page allocator so per-test leak checking does not flag it.
    const ty = resolveType(std.heap.page_allocator, io, wo, ro, file_scope, asts, annot) catch return .{ .node = node, .bits = null, .ty = null };
    return switch (ty) {
        .array, .list, .product, .sum, .distinct => .{ .node = node, .bits = dynTypeBits(ty), .ty = ty },
        else => .{ .node = node, .bits = null, .ty = null },
    };
}

/// dynTypeBits returns the statically-known bit width of a mycelium type:
/// 1 for Bit and n for Array[Bit, n]; every other type has a runtime size
/// and yields null.
fn dynTypeBits(ty: myc.dyn.Type) ?u16 {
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
fn dupDynType(alloc: std.mem.Allocator, ty: myc.dyn.Type) !myc.dyn.Type {
    return switch (ty) {
        .sum => |fs| .{ .sum = try dupAnyTypeSlice(alloc, fs) },
        .product => |fs| .{ .product = try dupAnyTypeSlice(alloc, fs) },
        else => ty,
    };
}

fn dupAnyTypeSlice(alloc: std.mem.Allocator, fs: []align(1) const myc.AnyType) ![]align(1) myc.AnyType {
    const out = try alloc.allocWithOptions(myc.AnyType, fs.len, std.mem.Alignment.@"1", null);
    @memcpy(out, fs);
    return out;
}

/// Scope is a compile-time symbol table threaded through body compilation.
/// `#let` introduces a child scope; resolution walks the parent chain so an
/// inner name shadows an outer one naturally.
const Scope = struct {
    allocator: std.mem.Allocator,
    parent: ?*const Scope,
    map: std.StringHashMap(Code),

    fn init(allocator: std.mem.Allocator, parent: ?*const Scope) Scope {
        return .{ .allocator = allocator, .parent = parent, .map = std.StringHashMap(Code).init(allocator) };
    }
    fn deinit(self: *Scope) void {
        var it = self.map.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.map.deinit();
    }
    fn get(self: *const Scope, key: []const u8) ?Code {
        var cur: ?*const Scope = self;
        while (cur) |s| {
            if (s.map.get(key)) |b| return b;
            cur = s.parent;
        }
        return null;
    }
    fn put(self: *Scope, key: []const u8, c: Code) !void {
        const gop = try self.map.getOrPut(key);
        if (gop.found_existing) {
            gop.value_ptr.* = c;
            return;
        }
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        gop.key_ptr.* = owned;
        gop.value_ptr.* = c;
    }
};

const CompileCtx = struct {
    _asts: std.ArrayListUnmanaged(ast_mod.AST) = .empty,
    _slices: std.ArrayListUnmanaged([]ast_mod.AST) = .empty,

    fn deinit(self: *CompileCtx, allocator: std.mem.Allocator) void {
        for (self._asts.items) |*ast| {
            ast.deinit(allocator);
        }
        self._asts.deinit(allocator);
        for (self._slices.items) |slice| {
            allocator.free(slice);
        }
        self._slices.deinit(allocator);
    }
};

/// Const is one compile-time constant a body references: its raw value bytes
/// (owned by the page allocator) and its AnyType. The bytes are never freed —
/// the page allocator owns them for the life of the compiler process, matching
/// how the constants product was recorded before.
const Const = struct {
    bytes: []u8,
    ty: myc.AnyType,
};

/// Gen is the state used to lower a single lambda body into a program. It owns
/// the ProgBuilder and the constants the body references (Procs, string
/// literals, type descriptors), packed into the program's data product.
const Gen = struct {
    alloc: std.mem.Allocator,
    pb: *myc.ProgBuilder,
    values: *const ValueIndex,
    builtins: *const ValueIndex,
    /// file_scope holds the importing file's namespace: imported modules dump
    /// `{pkg}.{symbol}` entries here (see dumpModule), so a lambda body may
    /// reference and call them without a local alias.
    file_scope: *const FileScope,
    /// prims resolves Symbols to primitives at compile time. It is only
    /// consulted for the head of an SExpr; a primitive is never a symbol.
    prims: *const PrimTable,
    /// macros resolves Symbols to compile-time macro definitions.
    macros: *const MacroIndex,
    /// zctx caches runtime-derived mycelium type descriptors, needed to
    /// compile a Lambda (a nested Proc) to a value.
    zctx: *zmyc.Ctx,
    /// asts resolves type-constructor symbols to their `def` ASTs, needed to
    /// resolve named type expressions (e.g. a def'd `CSpec`) in `#typed`.
    asts: *const AstIndex,
    /// ro reads type descriptors (posted to the store during compilation)
    /// when sizing craft exemplars.
    ro: stores.RO,
    /// ret_ty is the lambda's resolved return type, used to normalize a
    /// recursion's result (live and dead arms) into the declared return shape
    /// by crafting. null when the declared return type does not resolve.
    ret_ty: ?myc.dyn.Type = null,
    /// input_flat is a flat Product descriptor of the lambda's declared
    /// parameter types. A recursion call site crafts its concat-built input
    /// into this flat product so the callee's FIELD parameter bindings (which
    /// index the input flat) resolve correctly for 3+ parameters.
    input_flat: ?myc.AnyType = null,
    /// consts holds the raw value bytes and types of the compile-time
    /// constants a body references (referenced Proc values, string literals,
    /// type descriptors). They are packed into the program's data product so a
    /// DATA node's `field` picks each one out. The list is growable: nothing
    /// downstream needs a fixed cap — the constants product is bounded only by
    /// the store's max blob size (stores.MAX_BLOB_SIZE) and the u32 field
    /// index that addConst emits per constant.
    consts: std.ArrayList(Const) = .empty,

    fn init(alloc: std.mem.Allocator, pb: *myc.ProgBuilder, values: *const ValueIndex, builtins: *const ValueIndex, file_scope: *const FileScope, prims: *const PrimTable, macros: *const MacroIndex, zctx: *zmyc.Ctx, asts: *const AstIndex, ro: stores.RO) Gen {
        return .{ .alloc = alloc, .pb = pb, .values = values, .builtins = builtins, .file_scope = file_scope, .prims = prims, .macros = macros, .zctx = zctx, .asts = asts, .ro = ro };
    }

    fn deinit(self: *Gen) void {
        self.consts.deinit(self.alloc);
    }

    /// refConst records a referenced value (e.g. a Proc) as a compile-time
    /// constant and returns a `field(DATA, i)` node evaluating to it. It shares
    /// the constants product with addConst, so a body may both reference
    /// values and build literals. The constant's bytes are the referenced
    /// value's own blob (typed by `v._type`), so a FIELD yields the inner
    /// value.
    fn refConst(self: *Gen, io: std.Io, v: myc.AnyValue) !myc.ProgBuilder.Node {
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
    fn addConst(self: *Gen, bytes: []const u8, ty: myc.AnyType) !myc.ProgBuilder.Node {
        const owned = try std.heap.page_allocator.alloc(u8, bytes.len);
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
    fn imm(self: *Gen, io: std.Io, wo: stores.WO, bits: u32, v: u32) !myc.ProgBuilder.Node {
        if (bits > 32) return error.InvalidImmediate;
        const at = try anyTypeFor(io, wo, try bitWidthTy(io, wo, bits));
        var buf: [4]u8 = undefined;
        @memset(&buf, 0);
        // Copy `bits` low bits of `v`, little-endian.
        for (0..bits) |k| {
            const b: u32 = (v >> @intCast(k)) & 1;
            buf[k / 8] |= @as(u8, @intCast(b)) << @intCast(k % 8);
        }
        return self.addConst(buf[0 .. (bits + 7) / 8], at);
    }
    /// compile-time constant and returns its node. CRAFT's type operand is a
    /// node of the target type itself (its static type is the crafted type),
    /// so the exemplar's value bits are all zero; only its type matters. The
    /// recorded byte length must equal the type's runtime bit size in bytes,
    /// since the VM slices constants out of the data product at descriptor
    /// sizes.
    fn craftExemplar(self: *Gen, io: std.Io, wo: stores.WO, at: myc.AnyType) !myc.ProgBuilder.Node {
        // Bit's descriptor is empty; post the empty blob so type-closure
        // reads succeed for comptime-derived descriptors.
        _ = try wo.post(io, &.{});
        var ht = try myc.dyn.ManType.init(io, self.alloc, self.ro, at);
        defer ht.deinit();
        const bits = try ht.x.sizeOf(io, self.alloc, self.ro);
        const buf = try self.alloc.alloc(u8, (bits + 7) / 8);
        defer self.alloc.free(buf);
        @memset(buf, 0);
        return self.addConst(buf, at);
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
        const tys = try std.heap.page_allocator.allocWithOptions(myc.AnyType, n, std.mem.Alignment.@"1", null);
        for (0..n) |i| tys[i] = self.consts.items[i].ty;
        const prod_type = try structAnyType(io, wo, .product, tys);

        // Constant fields are bit-packed into the data product, matching the
        // VM's bit-sliced FIELD reads (opField/sliceBits slice a Product at
        // bit offsets). Byte-aligned constants coincide with bit-packing; a
        // non-byte-aligned constant (a narrow 4-bit or single-bit value) does
        // not, so pack by bit size.
        const sizes = try std.heap.page_allocator.alloc(myc.Size, n);
        var total_bits: myc.Size = 0;
        for (0..n) |i| {
            var ht = try myc.dyn.ManType.init(io, self.alloc, self.ro, self.consts.items[i].ty);
            defer ht.deinit();
            sizes[i] = try ht.x.sizeOf(io, self.alloc, self.ro);
            total_bits += sizes[i];
        }
        const value = try std.heap.page_allocator.alloc(u8, (total_bits + 7) / 8);
        @memset(value, 0);
        var bit_off: myc.Size = 0;
        for (0..n) |i| {
            writeBitsConcat(value, bit_off, sizes[i], self.consts.items[i].bytes);
            bit_off += sizes[i];
        }
        const cid = try wo.post(io, value);
        return .{ .ref = .{ .cid = cid }, ._type = prod_type };
    }
};

/// writeBitsConcat copies `count` bits from the little-endian `src` into
/// `out` at bit offset `bit_off`, matching the VM's Product bit layout.
fn writeBitsConcat(out: []u8, bit_off: myc.Size, count: myc.Size, src: []const u8) void {
    for (0..count) |k| {
        const d = bit_off + k;
        const mask: u8 = @as(u8, 1) << @intCast(d % 8);
        out[d / 8] &= ~mask;
        if ((src[k / 8] >> @intCast(k % 8)) & 1 == 1) {
            out[d / 8] |= mask;
        }
    }
}

// ----------------------------------------------------------------------
// mvm static-analysis wiring
//
// These helpers reconstruct the static shapes a compiled lambda's program is
// checked against (mvm/checks.zig): the program-data product (the recorded
// constants), the declared input shape (matching compileLambdaN's FIELD
// parameter binds), and the lambda's own Proc type for recursion. All check
// Types live in `check_alloc`, a per-lambda arena.

/// checksParamType converts a lambda parameter's static type into a
/// checks.Type: a `B<n>` annotation becomes Array[Bit, n], a resolvable
/// container type (Array/List/Product/Sum/Distinct) converts structurally,
/// and anything else is an untyped AnyValue slot.
fn checksParamType(io: std.Io, wo: stores.WO, gen: *Gen, file_scope: *const FileScope, asts: *const AstIndex, pair: ast_mod.AST.Pair, check_alloc: std.mem.Allocator) !vm.Checks.Type {
    if (paramWidth(pair.right)) |w| {
        return .{ .Array = .{ .elem = &vm.Checks.bit_elem, .n = w } };
    }
    const ty = resolveType(check_alloc, io, wo, gen.ro, file_scope, asts, pair.right) catch return .AnyValue;
    return vm.Checks.typeFromDyn(check_alloc, io, gen.ro, ty) catch .AnyValue;
}

/// checksCodeType converts a scope binding's statically-known type (a
/// Capture or parameter Code) into a checks.Type.
fn checksCodeType(io: std.Io, wo: stores.WO, gen: *Gen, check_alloc: std.mem.Allocator, code: Code) vm.Checks.Type {
    _ = wo;
    if (code.bits) |w| {
        return .{ .Array = .{ .elem = &vm.Checks.bit_elem, .n = w } };
    }
    if (code.ty) |ty| {
        return vm.Checks.typeFromDyn(check_alloc, io, gen.ro, ty) catch .AnyValue;
    }
    return .AnyValue;
}

/// checksParamsProduct is the user-visible In product of a lambda's declared
/// parameter types.
fn checksParamsProduct(io: std.Io, wo: stores.WO, gen: *Gen, file_scope: *const FileScope, asts: *const AstIndex, params: []const ast_mod.AST.Pair, check_alloc: std.mem.Allocator) !vm.Checks.Type {
    const fields = try check_alloc.alloc(vm.Checks.Type, params.len);
    for (params, 0..) |pair, k| {
        fields[k] = try checksParamType(io, wo, gen, file_scope, asts, pair, check_alloc);
    }
    return .{ .Product = fields };
}

/// buildLambdaCheckContext reconstructs the static shapes a compiled lambda's
/// program walks against, matching how compileLambdaN FIELD-binds params. The
/// `self` field is left null; callers set it only when the body recurses.
fn buildLambdaCheckContext(io: std.Io, wo: stores.WO, gen: *Gen, file_scope: *const FileScope, asts: *const AstIndex, comptime n: usize, params: []const ast_mod.AST.Pair, closure: bool, captures: []const Capture, check_alloc: std.mem.Allocator) !vm.Checks.Context {
    var ctx: vm.Checks.Context = .{
        .io = io,
        .ro = gen.ro,
    };

    // data: the program's constants product (empty product when none).
    ctx.data = .{ .Product = &.{} };
    if (gen.consts.items.len > 0) {
        const fields = try check_alloc.alloc(vm.Checks.Type, gen.consts.items.len);
        for (gen.consts.items, 0..) |c, k| {
            fields[k] = try vm.Checks.typeFromAnyType(check_alloc, io, gen.ro, c.ty);
        }
        ctx.data = .{ .Product = fields };
    }

    // input: the declared input shape.
    const in_ty = try checksParamsProduct(io, wo, gen, file_scope, asts, params, check_alloc);
    if (!closure) {
        // A proc's input is In itself. With a single parameter no FIELD bind
        // is emitted: the input node IS the parameter.
        if (n == 1) {
            ctx.input = try checksParamType(io, wo, gen, file_scope, asts, params[0], check_alloc);
        } else {
            ctx.input = in_ty;
        }
    } else {
        // A closure's input is Product[Ctx, In]: the captures product is
        // field 0, the parameters product is field 1.
        const in_ctx = try check_alloc.alloc(vm.Checks.Type, 2);
        in_ctx[0] = .{ .Product = &.{} };
        if (captures.len > 0) {
            const ctx_fields = try check_alloc.alloc(vm.Checks.Type, captures.len);
            for (captures, 0..) |cap, k| ctx_fields[k] = checksCodeType(io, wo, gen, check_alloc, cap.code);
            in_ctx[0] = .{ .Product = ctx_fields };
        }
        in_ctx[1] = if (n == 1)
            try checksParamType(io, wo, gen, file_scope, asts, params[0], check_alloc)
        else
            in_ty;
        ctx.input = .{ .Product = in_ctx };
    }

    ctx.self = null;
    return ctx;
}

/// lambdaSelfType is a recursion's SELF cell type: the lambda's own
/// Proc{in, out}, with out from the declared return type. It mirrors the
/// recursion codegen exactly — `gen.ret_ty orelse expected` — so a bare
/// `B<n>` symbol return (which resolveRetType does not resolve) still shapes
/// the recursion's output.
fn lambdaSelfType(io: std.Io, wo: stores.WO, gen: *Gen, in_ty: vm.Checks.Type, ret_ty: ?myc.dyn.Type, expected: ?myc.dyn.Type, check_alloc: std.mem.Allocator) !vm.Checks.Type {
    _ = wo;
    const in = try check_alloc.create(vm.Checks.Type);
    in.* = in_ty;
    const out = try check_alloc.create(vm.Checks.Type);
    const out_ty = ret_ty orelse expected;
    out.* = if (out_ty) |ot| vm.Checks.typeFromDyn(check_alloc, io, gen.ro, ot) catch .AnyValue else .AnyValue;
    return .{ .Proc = .{ .in = in, .out = out } };
}

/// decodeProgram decodes a builder's emitted slots back into a []myc.I,
/// mirroring VM.loadProg (src/mvm/vm.zig). `data` is the program's constants
/// AnyValue, so the analyzer can read store-backed constants out of it.
fn decodeProgram(alloc: std.mem.Allocator, pb: *myc.ProgBuilder, data: myc.AnyValue) !vm.Prog {
    const nodes = try alloc.alloc(myc.I, pb.n);
    errdefer alloc.free(nodes);
    for (0..pb.n) |k| nodes[k] = myc.ProgBuilder.decode(pb.buf[k]);
    return vm.Prog{ .data = data, .nodes = nodes };
}

/// bodyEmitsSelf reports whether the emitted program references SELF, i.e. a
/// recursion whose apply context the analyzer must supply.
fn bodyEmitsSelf(prog: vm.Prog) bool {
    for (prog.nodes) |node| {
        switch (node) {
            .i0 => |inst| if (inst.class == .SPECIAL and inst.payload.special == .SELF) return true,
            else => {},
        }
    }
    return false;
}

pub const Compiler = struct {
    const Self = @This();
    allocator: std.mem.Allocator,
    parser: Parser,
    preamble: []const u8,
    import_source: ModuleImporter,
    /// ro is the current compilation's read side of the store; Gen uses it
    /// to size craft exemplars. Set at the start of compile/compileSnippet.
    ro: stores.RO = undefined,

    pub fn init(allocator: std.mem.Allocator, preamble_text: []const u8, import_source: ModuleImporter) Self {
        return .{
            .allocator = allocator,
            .parser = Parser.init(allocator),
            .preamble = preamble_text,
            .import_source = import_source,
        };
    }

    pub fn deinit(self: *Self) void {
        self.parser.deinit();
    }

    // Compile parses the package files and produces a marshallable Module
    // whose NS maps each symbol to its value. Module data is written to `wo`
    // and temporary state uses the Compiler's allocator. Errors are collected
    // into `diags`; a failed definition or directive is recorded and the rest
    // of the module still compiles.
    pub fn compile(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, package: FileSlice, diags: *Diagnostics) !Module {
        self.ro = ro;
        // The package files must be sorted by name and each name must be a single
        // path element (no slashes), so the source Root stays flat.
        for (package, 0..) |file, i| {
            if (std.mem.indexOfScalar(u8, file.name, '/') != null) {
                return error.NestedFileName;
            }
            if (i > 0 and std.mem.order(u8, package[i - 1].name, file.name) != .lt) {
                return error.UnsortedFileSlice;
            }
        }

        // Build a source tree of the files passed to compile.
        var src_writer = wantfs.Writer.init(self.allocator, io, wo);
        defer src_writer.deinit();
        for (package) |file| {
            try src_writer.putFile(file.name, 0o100664, file.contents);
        }
        const src = try src_writer.flush();

        var ast_index: AstIndex = .{};
        defer ast_index.deinit(self.allocator);
        var values_index: ValueIndex = .{};
        defer values_index.deinit(self.allocator);
        // builtins are functions available to bodies but not exported in the
        // module's namespace.
        var builtins: ValueIndex = .{};
        defer builtins.deinit(self.allocator);
        var ctx: CompileCtx = .{};
        defer ctx.deinit(self.allocator);
        // def_arity records the number of declared parameters of each
        // codegen'd lambda-valued def, keyed by symbol, so `(main ...)` can
        // rebuild the def's Proc with an In-only input type at compile time.
        var def_arity: std.StringHashMap(usize) = .init(self.allocator);
        defer {
            var it = def_arity.keyIterator();
            while (it.next()) |key| self.allocator.free(key.*);
            def_arity.deinit();
        }
        var main_node: ?ast_mod.AST = null;

        // Parse the preamble once and keep its AST alive in `ctx` for the
        // whole compile, so preamble macros (whose definitions reference the
        // preamble's AST nodes directly) stay valid.
        var preamble_diags = Diagnostics.init(self.allocator);
        defer preamble_diags.deinit();
        const preamble_ast = try self.parser.parseStr(self.preamble, &preamble_diags);
        try ctx._asts.append(self.allocator, preamble_ast);
        const preamble_nodes = preamble_ast.parsed.SExpr;

        // macro_index resolves Symbols to compile-time macros. It is seeded
        // from the preamble's `(def X (#macro ...))` declarations, so preamble
        // macros are available globally, then extended by package files. Keys
        // are slices into the embedded preamble or package source, so they are
        // not owned.
        var macro_index = try self.collectPreambleMacros(self.allocator, preamble_nodes);
        defer macro_index.deinit();

        // zctx caches runtime-derived mycelium type descriptors for this
        // compile's store, so each distinct type (e.g. each Proc arity) has
        // its descriptor closure derived and posted once.
        var zctx = zmyc.Ctx.init(self.allocator, wo);
        defer zctx.deinit();

        // prim_table resolves Symbols to primitives at compile time, built
        // from the preamble's `(def X #prim)` declarations. Keys are slices
        // into the embedded preamble text, so they are not owned.
        var prim_table = try self.collectPreamblePrims(self.allocator);
        defer prim_table.deinit();

        for (package) |file| {
            // Parse errors are recovered and collected into `diags`; the
            // (partial) AST is still compiled so later definitions survive.
            const ast = try self.parser.parseStr(file.contents, diags);
            try ctx._asts.append(self.allocator, ast);
            const nodes = ctx._asts.items[ctx._asts.items.len - 1].parsed.SExpr;

            // Each file has its own import namespace, plus a scope holding the
            // aliases dumped into it (e.g. `bits.B8` -> bits module's B8).
            var imports: ImportMap = .init(self.allocator);
            defer imports.deinit();
            var scope = FileScope.init(self.allocator);
            defer scope.deinit();

            for (nodes) |node| {
                try self.applyDirective(io, wo, ro, &zctx, diags, &imports, &scope, &ast_index, &values_index, &def_arity, &builtins, &prim_table, &macro_index, &main_node, node);
            }
        }

        return .{
            .ns = try buildNS(io, wo, self.allocator, &values_index),
            .src = src,
            .init = try self.resolveMain(&zctx, io, wo, ro, diags, &values_index, &def_arity, main_node),
        };
    }

    /// applyDirective runs a single top-level directive. A failed directive is
    /// recorded in `diags` and does not abort the compile, so the rest of the
    /// file still compiles; only fatal errors (OOM) propagate.
    fn applyDirective(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, zctx: *zmyc.Ctx, diags: *Diagnostics, imports: *ImportMap, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, def_arity: *std.StringHashMap(usize), builtins: *ValueIndex, prim_table: *const PrimTable, macro_index: *MacroIndex, main_node: *?ast_mod.AST, node: ast_mod.AST) !void {
        self.runDirective(io, wo, ro, zctx, diags, imports, scope, ast_index, values_index, def_arity, builtins, prim_table, macro_index, main_node, node) catch |e| {
            try self.recordErr(diags, e, node.beg, node.end);
        };
    }

    fn runDirective(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, zctx: *zmyc.Ctx, diags: *Diagnostics, imports: *ImportMap, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, def_arity: *std.StringHashMap(usize), builtins: *ValueIndex, prim_table: *const PrimTable, macro_index: *MacroIndex, main_node: *?ast_mod.AST, node: ast_mod.AST) anyerror!void {
        switch (node.parsed) {
            .Newline, .Comment => return,
            .SExpr => |children| {
                // A directive is a primitive at the head of an SExpr;
                // the head may be written `#def` or resolve to the
                // `def` primitive via the preamble. Any other head is
                // not a directive.
                const prim = resolveHeadPrim(prim_table, children) orelse {
                    // A `#name` head that resolves to no primitive names an
                    // unknown primitive: a semantic error, not a directive
                    // error. Any other unrecognized head is not a directive.
                    if (children.len > 0 and children[0].parsed == .Prim) return error.UnknownPrim;
                    return error.UnknownDirective;
                };
                switch (prim) {
                    .import => try self.resolveImports(io, wo, ro, imports, scope, children),
                    .def, ._const => try self.addDef(zctx, io, wo, self.allocator, diags, ast_index, values_index, def_arity, builtins, prim_table, macro_index, scope, children),
                    .main => {
                        if (children.len != 2) return error.InvalidDirective;
                        if (main_node.* != null) return error.DuplicateMain;
                        main_node.* = children[1];
                    },
                    else => return error.UnknownDirective,
                }
            },
            else => return error.ExpectedDirective,
        }
    }

    // scanImports returns the unique package paths imported by `package`, in
    // no particular order. The returned strings and slice are owned by `alloc`.
    pub fn scanImports(self: *Self, alloc: std.mem.Allocator, package: FileSlice) ![][]const u8 {
        var seen = std.StringHashMap(void).init(alloc);
        defer seen.deinit();
        var out: std.ArrayList([]const u8) = .empty;
        defer out.deinit(alloc);

        for (package) |file| {
            var diags = Diagnostics.init(alloc);
            defer diags.deinit();
            const ast = try self.parser.parseStr(file.contents, &diags);
            defer @constCast(&ast).deinit(self.allocator);
            const nodes = ast.parsed.SExpr;

            for (nodes) |node| {
                if (node.parsed != .SExpr) continue;
                const children = node.parsed.SExpr;
                if (!isImport(children)) continue;
                for (children[1..]) |child| {
                    const pkgpath = switch (child.parsed) {
                        .String => |s| s,
                        else => continue,
                    };
                    if (seen.contains(pkgpath)) continue;
                    const dup = try alloc.dupe(u8, pkgpath);
                    errdefer alloc.free(dup);
                    try seen.put(dup, {});
                    try out.append(alloc, dup);
                }
            }
        }
        return out.toOwnedSlice(alloc);
    }

    pub fn compileSnippet(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, source: []const u8, diags: *Diagnostics) !Module {
        const pkg = [_]File{.{ .name = "", .contents = source }};
        return self.compile(io, wo, ro, pkg[0..], diags);
    }

    /// collectPreamblePrims parses the preamble and records every
    /// `(def X #prim)` declaration as X -> prim, so the compiler can resolve
    /// Symbols to primitives at compile time. The returned map's keys are
    /// slices into the embedded preamble text and are not owned.
    fn collectPreamblePrims(self: *Self, alloc: std.mem.Allocator) !PrimTable {
        var table: PrimTable = .init(alloc);
        // The preamble is trusted, so parse errors are discarded here.
        var diags = Diagnostics.init(alloc);
        defer diags.deinit();
        const ast = try self.parser.parseStr(self.preamble, &diags);
        defer @constCast(&ast).deinit(alloc);
        const nodes = ast.parsed.SExpr;

        for (nodes) |node| {
            if (node.parsed != .SExpr) continue;
            const children = node.parsed.SExpr;
            if (children.len < 3) continue;
            // Only `def`/`const` directives declare primitives. `def` is the
            // one directive the compiler recognizes directly so the preamble
            // can bootstrap itself.
            const head_prim: ?Prim = switch (children[0].parsed) {
                .Prim => |p| primFromName(p),
                .Symbol => |s| primFromName(s),
                else => null,
            };
            const hp = head_prim orelse continue;
            if (hp != .def and hp != ._const) continue;
            const name = switch (children[1].parsed) {
                .Symbol => |s| s,
                else => continue,
            };
            const prim = switch (children[2].parsed) {
                .Prim => |p| primFromName(p) orelse continue,
                else => continue,
            };
            try table.put(name, prim);
        }
        return table;
    }

    /// collectPreambleMacros records every `(def X (#macro ...))` declaration
    /// of the preamble as X -> define, so preamble macros (e.g. the `Maybe`
    /// type constructor) are available globally before any package file is
    /// compiled. `nodes` are the preamble's top-level SExpr nodes; the returned
    /// definitions reference them directly, so the preamble AST must outlive
    /// the returned table. The map's keys are slices into the embedded pretext
    /// and are not owned.
    fn collectPreambleMacros(self: *Self, alloc: std.mem.Allocator, nodes: []const ast_mod.AST) !MacroIndex {
        _ = self;
        var table: MacroIndex = .init(alloc);

        for (nodes) |node| {
            if (node.parsed != .SExpr) continue;
            const children = node.parsed.SExpr;
            if (children.len < 3) continue;
            const head_prim: ?Prim = switch (children[0].parsed) {
                .Prim => |p| primFromName(p),
                .Symbol => |s| primFromName(s),
                else => null,
            };
            const hp = head_prim orelse continue;
            if (hp != .def and hp != ._const) continue;
            const name = switch (children[1].parsed) {
                .Symbol => |s| s,
                else => continue,
            };
            const value = children[2];
            // Only `(#macro ...)` values are macro definitions.
            const is_macro = switch (value.parsed) {
                .SExpr => |c| c.len > 0 and switch (c[0].parsed) {
                    .Prim => |p| primFromName(p) == .macro,
                    else => false,
                },
                else => false,
            };
            if (!is_macro) continue;
            try table.put(name, try macroDefn(value));
        }
        return table;
    }

    fn addDef(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, diags: *Diagnostics, ast_index: *AstIndex, values_index: *ValueIndex, def_arity: *std.StringHashMap(usize), builtins: *const ValueIndex, prims: *const PrimTable, macro_index: *MacroIndex, scope: *const FileScope, nodes: []const ast_mod.AST) anyerror!void {
        if (nodes.len < 3) return error.InvalidDirective;
        const name = switch (nodes[1].parsed) {
            .Symbol => |s| s,
            else => return error.ExpectedSymbol,
        };
        const value = nodes[2];
        if (ast_index.contains(name)) {
            return error.DuplicateSymbol;
        }
        try ast_index.put(alloc, name, value);

        // A value whose SExpr head resolves to `#macro` defines a compile-time
        // macro: it is validated, stored in the macro table, and dropped from
        // the runtime namespace (a macro has no runtime representation).
        const is_macro = switch (value.parsed) {
            .SExpr => |c| blk: {
                const p = resolveHeadPrim(prims, c) orelse break :blk false;
                break :blk p == .macro;
            },
            else => false,
        };
        if (is_macro) {
            const md = try macroDefn(value);
            try macro_index.put(name, md);
            return;
        }

        // A Lambda value defines a Proc; record its arity so `(main ...)` can
        // rebuild the Proc with an In-only input type. The lambda may be bare
        // or wrapped in a #proc/#closure directive.
        if (lambdaValueOf(prims, value)) |lam| {
            const n = lam[0].parsed.Table.len;
            const key = try alloc.dupe(u8, name);
            errdefer alloc.free(key);
            try def_arity.put(key, n);
        }

        const any_val = if (resolveType(std.heap.page_allocator, io, wo, self.ro, scope, ast_index, value)) |ty| blk: {
            // A type alias: export the symbol as a value whose dynamic type is an
            // AnyType wrapping the resolved descriptor, so a package that imports
            // this one can reference `{pkg}.{name}` in a type position (see
            // resolveTypeSym). The descriptor is resolved from the page allocator:
            // only the posted descriptor kept inside the value survives.
            const at = try anyTypeFor(io, wo, ty);
            break :blk try zmyc.makeAnyValueCtx(zctx, myc.AnyType, io, at);
        } else |_| try self.toAnyValue(zctx, io, wo, diags, values_index, builtins, prims, macro_index, scope, value, ast_index);
        try values_index.put(alloc, name, any_val);
    }

    /// compileLambda compiles a Lambda node to a Proc value, dispatching on
    /// its runtime parameter count (the size of its arguments table). `kind`
    /// selects the closure/proc shape (see LambdaKind); `parent` is the scope
    /// at the lambda's position, used to determine which enclosing-scope
    /// variables the lambda closes over.
    fn compileLambda(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, diags: *Diagnostics, lambda: ast_mod.AST.Lambda, values: *const ValueIndex, builtins: *const ValueIndex, file_scope: *const FileScope, prims: *const PrimTable, macros: *const MacroIndex, asts: *const AstIndex, kind: LambdaKind, parent: ?*const Scope) anyerror!myc.AnyValue {
        const params = lambda[0].parsed.Table;
        const n = params.len;
        const expected = try retExpected(io, wo, lambda[1]);
        const ret_ty = try resolveRetType(alloc, io, wo, self.ro, file_scope, asts, macros, lambda[1]);
        const captures = try collectCaptures(alloc, prims, lambda, parent);
        defer alloc.free(captures);
        if (captures.len > MaxParams) return error.TooManyParameters;
        const closure = switch (kind) {
            .closure => true,
            .proc => if (captures.len > 0) return error.CannotCloseOver else false,
            .auto => captures.len > 0,
        };
        inline for (0..MaxParams + 1) |k| {
            if (n == k) return try self.compileLambdaN(zctx, io, wo, alloc, diags, k, params, expected, ret_ty, lambda[2], values, builtins, file_scope, prims, macros, asts, closure, captures);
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
    fn compileLambdaN(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, diags: *Diagnostics, comptime n: usize, params: []const ast_mod.AST.Pair, expected: ?myc.dyn.Type, ret_ty: ?myc.dyn.Type, body: ast_mod.AST, values: *const ValueIndex, builtins: *const ValueIndex, file_scope: *const FileScope, prims: *const PrimTable, macros: *const MacroIndex, asts: *const AstIndex, closure: bool, captures: []const Capture) anyerror!myc.AnyValue {
        const pb = try alloc.create(myc.ProgBuilder);
        defer alloc.destroy(pb);
        pb.* = myc.ProgBuilder.init(alloc);
        defer pb.deinit();
        var gen = Gen.init(alloc, pb, values, builtins, file_scope, prims, macros, zctx, asts, self.ro);
        gen.ret_ty = ret_ty;
        if (!closure and n >= 2) {
            gen.input_flat = flatParamType(io, wo, gen.ro, gen.file_scope, asts, params);
        }
        defer gen.deinit();

        var scope = Scope.init(alloc, null);
        defer scope.deinit();

        if (n > 0 or captures.len > 0) {
            const input_node = try pb.input();
            if (closure) {
                // A closure's input is Product[Ctx, In]: the captured
                // variables are fields of Ctx (field 0), the parameters are
                // fields of In (field 1).
                if (captures.len > 0) {
                    const ctx_node = try pb.field(input_node, try pb.indexConst(0));
                    for (captures, 0..) |cap, i| {
                        const nd = if (captures.len == 1)
                            ctx_node
                        else
                            try pb.field(ctx_node, try pb.indexConst(@intCast(i)));
                        try scope.put(cap.name, .{ .node = nd, .bits = cap.code.bits, .ty = cap.code.ty });
                    }
                }
                if (n > 0) {
                    const in_prod = try pb.field(input_node, try pb.indexConst(1));
                    for (params, 0..) |pair, k| {
                        const nm = switch (pair.left.parsed) {
                            .Symbol => |s| s,
                            else => return error.ExpectedSymbol,
                        };
                        const nd = if (n == 1)
                            in_prod
                        else
                            try pb.field(in_prod, try pb.indexConst(@intCast(k)));
                        try scope.put(nm, try boundParam(io, wo, gen.ro, gen.file_scope, asts, nd, pair.right));
                    }
                }
            } else {
                // A proc's input is In itself: the parameters are its fields.
                for (params, 0..) |pair, k| {
                    const nm = switch (pair.left.parsed) {
                        .Symbol => |s| s,
                        else => return error.ExpectedSymbol,
                    };
                    const nd = if (n == 1)
                        input_node
                    else
                        try pb.field(input_node, try pb.indexConst(@intCast(k)));
                    try scope.put(nm, try boundParam(io, wo, gen.ro, gen.file_scope, asts, nd, pair.right));
                }
            }
        }

        const body_nodes = body.parsed.Body;
        if (body_nodes.len == 0) return error.EmptyLambdaBody;
        var last: ?Code = null;
        for (body_nodes, 0..) |expr, i| {
            // The last expression is the body's result and is checked against
            // the lambda's declared return type; earlier expressions are
            // statements with no expected type.
            const expr_expected: ?myc.dyn.Type = if (i == body_nodes.len - 1) expected else null;
            const res = self.compileAST(io, wo, &gen, &scope, diags, expr, expr_expected);
            if (res) |code| {
                last = code;
            } else |e| {
                // Record and skip this expression, then keep compiling the rest
                // of the body so a single lambda reports every independent error.
                try self.recordErr(diags, e, expr.beg, expr.end);
            }
        }
        // The program's result is its final node. When the body's result is a
        // node emitted before the last one (e.g. a body that is just a
        // captured variable or an earlier parameter), re-emit it so it is the
        // final node.
        if (last) |code| {
            if (code.node != pb.n - 1) {
                _ = try pb.identity(code.node);
            }
        }

        const data = try gen.finalData(zctx, io, wo);

        // Static analysis: every compiled function is validated by mvm's
        // analyzer (see mvm/checks.zig). A rejection means the codegen
        // produced a program the analyzer cannot walk — an internal compiler
        // error — so it is diagnosed and this def's compile fails.
        var check_arena = std.heap.ArenaAllocator.init(gen.alloc);
        defer check_arena.deinit();
        const check_alloc = check_arena.allocator();
        var ctx = try buildLambdaCheckContext(io, wo, &gen, file_scope, asts, n, params, closure, captures, check_alloc);
        const check_prog = try decodeProgram(gen.alloc, pb, data);
        defer gen.alloc.free(check_prog.nodes);
        if (bodyEmitsSelf(check_prog)) {
            ctx.self = try lambdaSelfType(io, wo, &gen, ctx.input orelse .{ .Product = &.{} }, ret_ty, expected, check_alloc);
        }
        var fail: vm.Checks.CheckFail = undefined;
        vm.Checks.checkProgReport(check_alloc, check_prog, ctx, &fail) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(gen.alloc, "internal compiler error: {s}: {s}", .{ fail.op, @errorName(fail.err) });
            defer gen.alloc.free(msg);
            try diags.append(msg, body.beg, body.end);
            return fail.err;
        };

        const anyprog = try pb.flush(io, wo, data);
        // The input descriptor is built from the lambda's *declared* parameter
        // types (each a real type, an opaque AnyValue cell when unresolvable),
        // wrapped in Product[Ctx, In] for closures. Callers craft their inputs
        // against this exact descriptor.
        const in_at = try declaredInputAt(io, wo, gen.ro, gen.file_scope, asts, params, closure, captures);
        const out_at = try lambdaOutType(io, wo, ret_ty, expected);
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
    fn compileAST(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, expected: ?myc.dyn.Type) anyerror!Code {
        return switch (node.parsed) {
            .Number => |s| self.compileNumber(io, wo, gen, diags, node, s, expected),
            .Symbol => |s| self.compileSymbolRef(io, wo, gen, scope, diags, node, s, expected),
            .SExpr => |children| self.compileSExpr(io, wo, gen, scope, diags, node, children, expected),
            // A Lambda compiles to a Proc value, referenced as the program's
            // data. A bare lambda uses the auto rule: a closure only when it
            // closes over enclosing-scope variables.
            .Lambda => |lambda| self.compileLambdaExpr(io, wo, gen, scope, diags, node, lambda, expected, .auto),
            .String => |s| self.compileStringLiteral(io, wo, gen, scope, diags, node, s, expected),
            .Array => |items| self.compileListLiteral(io, wo, gen, scope, diags, node, items, expected),
            .Product => |items| self.compileProductLiteral(io, wo, gen, scope, diags, node, items, expected),
            .Table => |pairs| self.compileTableLiteral(io, wo, gen, scope, diags, node, pairs, expected),
            .CID => |cid| self.compileCidLiteral(io, wo, gen, scope, diags, node, cid.cid, expected),
            // A bare `#name` in value position has no lowering of its own
            // (primitives are only meaningful at the head of an SExpr). It is
            // an unknown primitive unless it resolved at the head of an SExpr,
            // which compileSExpr handles.
            .Prim => error.UnknownPrim,
            else => error.UnsupportedExpr,
        };
    }

    /// compileNumber lowers a number literal. When no expected type is given,
    /// it is emitted at its natural width. When a bit-string type is expected
    /// and the value fits, it is emitted at that width (widths beyond the
    /// 24-bit immediate limit are built by concatenating two 16-bit halves);
    /// otherwise CannotInfer.
    fn compileNumber(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, diags: *Diagnostics, node: ast_mod.AST, s: []const u8, expected: ?myc.dyn.Type) anyerror!Code {
        _ = .{ self, io, wo, diags, node };
        const v = try std.fmt.parseInt(u16, s, 0);
        if (expected) |exp| {
            switch (classifyExpected(exp)) {
                .any => {},
                .bitwidth => |w| {
                    if (!fitsWidth(v, w)) {
                        return error.CannotInfer;
                    }
                    const n = try gen.imm(io, wo, @intCast(w), v);
                    return .{ .node = n, .bits = w, .ty = try bitWidthTy(io, wo, w) };
                },
                .other => {
                    return error.CannotInfer;
                },
            }
        }
        const width: u8 = numWidth(v);
        const n = try gen.imm(io, wo, width, v);
        return .{ .node = n, .bits = width, .ty = try bitWidthTy(io, wo, width) };
    }

    /// compileSymbolRef resolves a symbol to a previously-bound Code. When a
    /// static type is known it must match the expected type; a dynamic symbol
    /// (e.g. an untyped parameter) is only acceptable under an `any` expected
    /// type.
    fn compileSymbolRef(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, s: []const u8, expected: ?myc.dyn.Type) anyerror!Code {
        _ = .{ self, io, wo, diags, node };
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
            // by dumpModule is a mycelium value; reference it directly. The
            // result is dynamic (any expected type only).
            if (gen.file_scope.get(s)) |v| {
                if (expected) |exp| {
                    switch (classifyExpected(exp)) {
                        .any => {},
                        else => return error.CannotInfer,
                    }
                }
                return .{ .node = try gen.refConst(io, v), .bits = null, .ty = null };
            }
            return error.UndefinedSymbol;
        };
        if (expected) |exp| {
            if (b.ty) |got| {
                if (!typesMatch(got, exp)) {
                    if (try self.craftUnitWrap(io, wo, gen, b, got, exp)) |wrapped| return wrapped;
                    return error.CannotInfer;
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

    /// compileLambdaExpr compiles a Lambda node (a nested Proc) to a Proc
    /// value, referenced as the program's data. `kind` selects the closure/
    /// proc shape (see LambdaKind); the current scope is the lambda's
    /// enclosing scope for capture analysis. Only an `any` or Proc expected
    /// type is compatible.
    fn compileLambdaExpr(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, lambda: ast_mod.AST.Lambda, expected: ?myc.dyn.Type, kind: LambdaKind) anyerror!Code {
        _ = .{ self, io, wo, diags, node };
        if (expected) |exp| {
            switch (classifyExpected(exp)) {
                .any => {},
                .bitwidth => {
                    return error.CannotInfer;
                },
                .other => {
                    if (std.meta.activeTag(exp) != .proc) {
                        return error.CannotInfer;
                    }
                },
            }
        }
        const proc_value = try self.compileLambda(gen.zctx, io, wo, gen.alloc, diags, lambda, gen.values, gen.builtins, gen.file_scope, gen.prims, gen.macros, gen.asts, kind, scope);
        return .{ .node = try gen.refConst(io, proc_value), .bits = null, .ty = .{ .proc = .{ .in = std.mem.zeroes(myc.AnyType), .out = std.mem.zeroes(myc.AnyType) } } };
    }

    /// conform checks a compiled Code against an expected type, returning the
    /// Code unchanged when no expected type is given, the Code when its static
    /// type matches, a value crafted into a unit Product[T] or Array[T, 1]
    /// when the result's static type is T, or CannotInfer.
    fn conform(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, result: Code, expected: ?myc.dyn.Type, node: ast_mod.AST) anyerror!Code {
        _ = .{ self, scope, diags, node };
        const exp = expected orelse return result;
        // An `any` expected type (AnyValue, AnyType, opaque) accepts any
        // statically-typed result; a concrete expected type (e.g. Array[Bit,
        // n]) must match the result's static type exactly.
        if (classifyExpected(exp) == .any) return result;
        if (result.ty) |got| {
            if (typesMatch(got, exp)) return result;
            if (try self.craftUnitWrap(io, wo, gen, result, got, exp)) |wrapped| return wrapped;
        }
        return error.CannotInfer;
    }

    /// craftUnitWrap crafts a value of static type T into a unit Product[T]
    /// or Array[T, 1] expected type, returning null when the expected type is
    /// not a unit wrapper or T does not match the wrapped element type. It
    /// also recognizes the bit-level equivalence of Bit and Array[Bit, 1]:
    /// both are a single bit, and slot assignment only checks bit counts.
    fn craftUnitWrap(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, result: Code, got: myc.dyn.Type, exp: myc.dyn.Type) anyerror!?Code {
        // Bit <-> Array[Bit, 1] equivalence: a width-1 bit string and a Bit
        // hold the same bit, so they check against each other unchanged.
        const got_is_one_bit = std.meta.activeTag(got) == .bit or
            (got == .array and got.array.elem.type2.code == .BIT and got.array.len == 1);
        const exp_is_one_bit = std.meta.activeTag(exp) == .bit or
            (exp == .array and exp.array.elem.type2.code == .BIT and exp.array.len == 1);
        if (got_is_one_bit and exp_is_one_bit) return result;
        _ = self;
        const inner: myc.AnyType = switch (exp) {
            .product => |fs| if (fs.len != 1) return null else fs[0],
            .array => |a| if (a.len != 1) return null else a.elem,
            else => return null,
        };
        // Load the inner leaf's dynamic structure to compare with the
        // result's static type.
        _ = try wo.post(io, &.{}); // Bit's empty descriptor blob
        var ht = myc.dyn.ManType.init(io, gen.alloc, gen.ro, inner) catch return null;
        defer ht.deinit();
        if (!typesMatch(got, ht.x)) return null;

        const unit_at = try anyTypeFor(io, wo, exp);
        const exemplar = try gen.craftExemplar(io, wo, unit_at);
        const crafted = try gen.pb.craft(exemplar, result.node);
        return Code{ .node = crafted, .bits = result.bits, .ty = exp };
    }

    /// compileArgSoft compiles an AST node with a *preferred* expected type:
    /// literal nodes (Number, String, Product, Table, Array) are compiled
    /// against that type so they get widened to match; non-literal expressions
    /// (symbol references, SExpr calls) keep their natural behavior by
    /// compiling with null expected. This lets call sites nudge literal widths
    /// without breaking dynamic argument passing.
    fn compileArgSoft(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, arg: ast_mod.AST, preferred: ?myc.dyn.Type) anyerror!Code {
        if (preferred == null) return self.compileAST(io, wo, gen, scope, diags, arg, null);
        return switch (arg.parsed) {
            .Number, .String, .Array, .Product, .Table, .CID => self.compileAST(io, wo, gen, scope, diags, arg, preferred),
            else => self.compileAST(io, wo, gen, scope, diags, arg, null),
        };
    }

    /// recordErr appends a Diagnostic describing a CompileError to `diags`,
    /// using a friendly message for the common errors and a fallback of the
    /// error name otherwise.
    fn recordErr(self: *Self, diags: *Diagnostics, e: anyerror, beg: u32, end: u32) CompileError!void {
        _ = self;
        if (e == error.OutOfMemory) return error.OutOfMemory;
        var buf: [80]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{s}", .{friendlyMsg(e)}) catch @errorName(e);
        try diags.append(msg, beg, end);
    }

    /// compileStringLiteral compiles a string literal to a String value, recorded
    /// as a compile-time constant in the program data.
    fn compileStringLiteral(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, s: []const u8, expected: ?myc.dyn.Type) anyerror!Code {
        const str_val = try myc.String.init(io, wo, s);
        const byte_ty = try anyTypeFor(io, wo, try byteType(io, wo));
        const string_ty = try anyTypeFor(io, wo, .{ .list = .{ .elem = byte_ty } });
        const result = Code{
            .node = try gen.addConst(tightBytes(myc.String, &str_val), string_ty),
            .ty = .{ .list = .{ .elem = byte_ty } },
        };
        return self.conform(io, wo, gen, scope, diags, result, expected, node);
    }

    /// compileCidLiteral compiles a CID literal (`@<64 hex>`) to a 256-bit
    /// content-address constant. In a `(Ref T)` position it coerces to the
    /// typed reference (the same 256 bits tagged with T); in a 256-bit
    /// `Array[Bit]` position (a B256 hash field) it is typed directly as that
    /// bit array — the bits are identical, only the static type tag differs.
    /// Otherwise it has the opaque reference type `Ref(Opaque)`.
    fn compileCidLiteral(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, cid: [32]u8, expected: ?myc.dyn.Type) anyerror!Code {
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
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                }
            }
        }
        const ref_ty: myc.dyn.Type = if (expected) |e| blk: {
            if (std.meta.activeTag(e) == .ref) break :blk e;
            break :blk try opaqueRefType(io, wo);
        } else try opaqueRefType(io, wo);
        const at = try anyTypeFor(io, wo, ref_ty);
        const result = Code{
            .node = try gen.addConst(cid[0..], at),
            .bits = myc.REF_BITS,
            .ty = ref_ty,
        };
        return self.conform(io, wo, gen, scope, diags, result, expected, node);
    }

    /// compileListLiteral compiles an array literal `[a, b, ...]` against an
    /// expected Array[T, n] type: each element is compiled against T, the
    /// element nodes are concatenated, and the bits are crafted with the
    /// array's type. Against an expected List[T] it instead posts the
    /// concatenated element bits as one blob and crafts a {ref, len} List — the
    /// same lowering products use.
    fn compileListLiteral(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, items: []const ast_mod.AST, expected: ?myc.dyn.Type) anyerror!Code {
        if (items.len > MaxParams) return error.TooManyParameters;
        const exp = expected orelse return error.CannotInfer;
        switch (exp) {
            .array => |arr| {
                if (items.len != arr.len) return error.CannotInfer;
                // Elements are compiled against the array's element type so
                // their widths match the layout (e.g. Bits in Array[Bit, n]).
                _ = try wo.post(io, &.{}); // Bit's empty descriptor blob
                var elem_ht = myc.dyn.ManType.init(io, gen.alloc, gen.ro, arr.elem) catch return error.CannotInfer;
                defer elem_ht.deinit();
                var bits = if (items.len == 0) try gen.imm(io, wo, 0, 0) else (try self.compileAST(io, wo, gen, scope, diags, items[0], elem_ht.x)).node;
                for (0..items.len) |i| {
                    if (i == 0) continue;
                    const e = try self.compileAST(io, wo, gen, scope, diags, items[i], elem_ht.x);
                    bits = try gen.pb.concat(bits, e.node);
                }
                const arr_at = try anyTypeFor(io, wo, exp);
                const type_node = try gen.craftExemplar(io, wo, arr_at);
                const crafted = try gen.pb.craft(type_node, bits);
                return self.conform(io, wo, gen, scope, diags, .{ .node = crafted, .ty = exp }, expected, node);
            },
            .list => |l| {
                _ = try wo.post(io, &.{}); // Bit's empty descriptor blob
                var elem_ht = myc.dyn.ManType.init(io, gen.alloc, gen.ro, l.elem) catch return error.CannotInfer;
                defer elem_ht.deinit();
                var bits: ?myc.ProgBuilder.Node = null;
                for (0..items.len) |i| {
                    var elem_node = (try self.compileArgSoft(io, wo, gen, scope, diags, items[i], elem_ht.x)).node;
                    if (concatCellNeedsWrap(elem_ht.x)) {
                        elem_node = try self.wrapCellAsUnit(io, wo, gen, elem_node, elem_ht.x);
                    }
                    bits = if (bits) |b| try gen.pb.concat(b, elem_node) else elem_node;
                }
                if (items.len == 0) bits = try gen.imm(io, wo, 0, 0);
                const crafted = try buildListValue(gen, io, wo, bits.?, items.len, l.elem);
                return self.conform(io, wo, gen, scope, diags, .{ .node = crafted, .ty = exp }, expected, node);
            },
            else => return error.CannotInfer,
        }
    }

    /// buildListValue assembles a mycelium List from concatenated element
    /// bits: post the bits as one blob (a Ref to the packed element array),
    /// then craft a {ref, len} List value naming that blob.
    fn buildListValue(gen: *Gen, io: std.Io, wo: stores.WO, bits: myc.ProgBuilder.Node, len: usize, elem_at: myc.AnyType) anyerror!myc.ProgBuilder.Node {
        const ref = try gen.pb.postRef(bits);
        const len_node = try gen.imm(io, wo, 32, @intCast(len));
        const list_bits = try gen.pb.concat(ref, len_node);
        const list_ty: myc.dyn.Type = .{ .list = .{ .elem = elem_at } };
        const list_at = try anyTypeFor(io, wo, list_ty);
        const exemplar = try gen.craftExemplar(io, wo, list_at);
        return gen.pb.craft(exemplar, list_bits);
    }

    /// concatCellNeedsWrap reports whether a cell whose declared type is `declared`
    /// must be CRAFTed into a unit Product[T] before being CONCAT'd into a
    /// composite. CONCAT is a strict bit-join of statically-known cells; an
    /// erased cell (an AnyValue, an opaque) has no statically-known layout the
    /// analyzer certifies, so it is wrapped (size unchanged — a one-field
    /// product is exactly the cell's own size) and the enclosing product's
    /// CRAFT re-types the packed bits.
    fn concatCellNeedsWrap(declared: myc.dyn.Type) bool {
        return switch (declared) {
            .any_value, .opaque_ => true,
            else => false,
        };
    }

    /// wrapCellAsUnit CRAFTs a value into a unit Product[declared], making it a
    /// strict CONCAT cell. The wrapper is flattened away by the enclosing
    /// product's CRAFT.
    fn wrapCellAsUnit(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, node: myc.ProgBuilder.Node, declared: myc.dyn.Type) anyerror!myc.ProgBuilder.Node {
        _ = self;
        const unit_at = try anyTypeFor(io, wo, .{ .product = &.{try anyTypeFor(io, wo, declared)} });
        const exemplar = try gen.craftExemplar(io, wo, unit_at);
        return gen.pb.craft(exemplar, node);
    }

    /// eraseToAnyValue posts `code`'s value and tags it with its static type,
    /// producing a real 544-bit AnyValue cell (Ref ∥ AnyType ∥ type code). A
    /// value passed into an AnyValue-typed parameter slot is erased this way so
    /// the caller's input packing keeps the declared 544-bit width and the
    /// callee's AnyValue binding reads a true cell. The result is returned
    /// wrapped in a unit Product[AnyValue], so it is a strict CONCAT operand.
    fn eraseToAnyValue(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, code: Code) anyerror!myc.ProgBuilder.Node {
        const at = try anyTypeFor(io, wo, code.ty.?);
        const ref_node = try gen.pb.postRef(code.node);
                    const type_node = try gen.addConst(tightBytes(myc.AnyType, &at), try anyTypeFor(io, wo, .{ .any_type = .{} }));
        const av_bits = try gen.pb.concat(ref_node, type_node);
        const av_at = try anyTypeFor(io, wo, .{ .any_value = .{} });
        const exemplar = try gen.craftExemplar(io, wo, av_at);
        const cell = try gen.pb.craft(exemplar, av_bits);
        return self.wrapCellAsUnit(io, wo, gen, cell, .{ .any_value = .{} });
    }

    /// compileProductLiteral compiles a positional `{a, b}` literal against an
    /// expected product type.
    fn compileProductLiteral(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, items: []const ast_mod.AST, expected: ?myc.dyn.Type) anyerror!Code {
        const exp = expected orelse return error.CannotInfer;
        const fields = switch (exp) {
            .product => |fs| fs,
            else => return error.CannotInfer,
        };
        return self.compileProductVals(io, wo, gen, scope, diags, node, fields, items, expected);
    }

    /// compileTableLiteral compiles a named `{k: v, ...}` literal against an
    /// expected product type (matched by field order).
    fn compileTableLiteral(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, pairs: []const ast_mod.AST.Pair, expected: ?myc.dyn.Type) anyerror!Code {
        const exp = expected orelse return error.CannotInfer;
        const fields = switch (exp) {
            .product => |fs| fs,
            else => return error.UnsupportedExpr, // Sum literals not yet supported
        };
        if (pairs.len != fields.len) return error.CannotInfer;
        if (pairs.len > MaxParams) return error.TooManyParameters;
        var exprs: [MaxParams]ast_mod.AST = undefined;
        for (pairs, 0..) |pair, i| exprs[i] = pair.right;
        return self.compileProductVals(io, wo, gen, scope, diags, node, fields, exprs[0..pairs.len], expected);
    }

    /// compileProductVals builds a Product value from `fields` types and `exprs`
    /// field values: concat the fields, then craft with the product type. Each
    /// field expression is compiled with its declared field type as the
    /// preferred type, widening literals to match.
    fn compileProductVals(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, fields: []align(1) const myc.AnyType, exprs: []const ast_mod.AST, expected: ?myc.dyn.Type) anyerror!Code {
        if (exprs.len == 0 or exprs.len != fields.len) return error.CannotInfer;
        var field_bits: ?myc.ProgBuilder.Node = null;
        for (0..exprs.len) |i| {
            const field_ty = try self.loadDynType(io, wo, gen, fields[i]);
            var field_node = (try self.compileArgSoft(io, wo, gen, scope, diags, exprs[i], field_ty)).node;
            if (concatCellNeedsWrap(field_ty)) {
                field_node = try self.wrapCellAsUnit(io, wo, gen, field_node, field_ty);
            }
            field_bits = if (field_bits) |b| try gen.pb.concat(b, field_node) else field_node;
        }
        const prod_type = try structAnyType(io, wo, .product, fields);
        const type_node = try gen.craftExemplar(io, wo, prod_type);
        const crafted = try gen.pb.craft(type_node, field_bits.?);
        return self.conform(io, wo, gen, scope, diags, .{ .node = crafted, .ty = .{ .product = fields } }, expected, node);
    }

    /// compileStructLiteral compiles a Struct typed literal: `(#typed (Struct
    /// {name: T, ...}) {name: value, ...})`. The value is a name-keyed Table
    /// matched order-independently against the struct's layout; each field is
    /// compiled against its declared type, concat in declaration order, and
    /// crafted with the Distinct descriptor whose mark records the name->index
    /// mapping.
    fn compileStructLiteral(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, value: ast_mod.AST, layout: StructLayout, expected: ?myc.dyn.Type) anyerror!Code {
        const pairs = switch (value.parsed) {
            .Table => |t| t,
            else => return error.StructExpectedTable,
        };
        if (pairs.len != layout.fields.len) return error.StructArityMismatch;
        if (pairs.len > MaxParams) return error.TooManyParameters;
        // A struct must have at least one field to lower a literal.
        if (layout.fields.len == 0) return error.StructArityMismatch;

        // Match each field name to its index in the layout, order-independently.
        var slots: [MaxParams]ast_mod.AST = undefined;
        var filled: [MaxParams]bool = undefined;
        @memset(&filled, false);
        for (pairs) |pair| {
            const nm = switch (pair.left.parsed) {
                .Symbol => |s| s,
                else => return error.StructExpectedTable,
            };
            var matched = false;
            for (layout.fields, 0..) |f, k| {
                if (std.mem.eql(u8, nm, f.name)) {
                    if (filled[k]) return error.StructDuplicateField;
                    slots[k] = pair.right;
                    filled[k] = true;
                    matched = true;
                }
            }
            if (!matched) return error.StructUnknownField;
        }

        var bits: ?myc.ProgBuilder.Node = null;
        for (0..layout.fields.len) |k| {
            const field_ty = layout.fields[k].ty;
            var node = (try self.compileAST(io, wo, gen, scope, diags, slots[k], field_ty)).node;
            if (concatCellNeedsWrap(field_ty)) {
                node = try self.wrapCellAsUnit(io, wo, gen, node, field_ty);
            }
            bits = if (bits) |b| try gen.pb.concat(b, node) else node;
        }

        const built = try buildStructType(io, wo, layout);
        const type_node = try gen.craftExemplar(io, wo, built.at);
        const crafted = try gen.pb.craft(type_node, bits.?);
        return self.conform(io, wo, gen, scope, diags, .{ .node = crafted, .ty = .{ .distinct = built.d } }, expected, value);
    }

    /// compileUnionLiteral compiles a TaggedUnion typed literal: `(#typed
    /// (TaggedUnion {name: T, ...}) {name: value})`. The value is a
    /// single-case, name-keyed Table; the name selects the active case. The
    /// payload is compiled against that case's declared type; then the sum is
    /// assembled as [payload zero-padded to the widest case][tag], and crafted
    /// with the Distinct descriptor. Cases whose type has no statically-known
    /// width (and thus no static alignment) are rejected, since struct/union
    /// alignment is out of scope for now.
    fn compileUnionLiteral(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, value: ast_mod.AST, layout: UnionLayout, expected: ?myc.dyn.Type) anyerror!Code {
        const pairs = switch (value.parsed) {
            .Table => |t| t,
            else => return error.UnionExpectedTable,
        };
        if (pairs.len != 1) return error.UnionNotSingleCase;
        if (pairs.len > MaxParams) return error.TooManyParameters;

        // The single table key names the active case.
        const nm = switch (pairs[0].left.parsed) {
            .Symbol => |s| s,
            else => return error.UnionExpectedTable,
        };
        var sel: usize = undefined;
        var matched = false;
        for (layout.fields, 0..) |f, k| {
            if (std.mem.eql(u8, nm, f.name)) {
                sel = k;
                matched = true;
            }
        }
        if (!matched) return error.UnionUnknownCase;

        // Every case's width must be statically known to lay out the sum slot.
        var max_bits: usize = 0;
        for (layout.fields) |f| {
            const w = unionCaseBits(f.ty) orelse return error.UnionWidthUnknown;
            max_bits = @max(max_bits, w);
        }

        // Compile the payload against its declared case type. The emitted
        // code's static width gives its slot width.
        const payload = try self.compileAST(io, wo, gen, scope, diags, pairs[0].right, layout.fields[sel].ty);
        const w = payload.bits orelse return error.UnionWidthUnknown;
        if (w > max_bits) return error.UnionWidthUnknown;

        // MAKE_SUM assembles the sum's payload+tag; the result is typed as the
        // union's base Sum, then crafted into the Distinct so the value carries
        // the union's descriptor.
        const built = try buildUnionType(io, wo, layout);
        const sum_exemplar = try gen.craftExemplar(io, wo, built.d.base);
        const sum_node = try gen.pb.makeSum(sum_exemplar, try gen.pb.indexConst(@intCast(sel)), payload.node);
        const type_node = try gen.craftExemplar(io, wo, built.at);
        const crafted = try gen.pb.craft(type_node, sum_node);
        return self.conform(io, wo, gen, scope, diags, .{ .node = crafted, .ty = .{ .distinct = built.d } }, expected, value);
    }

    /// compileSumLiteral compiles a bare Sum typed literal: `(#typed (Sum
    /// T0 T1 ...) {k: value})`. The single pair's key is a numeric case
    /// index selecting the active case. It lowers to a single MAKE_SUM: the
    /// sum's descriptor is the (statically known) type operand, the index is
    /// the case's B32 value, and the payload is compiled against the case's
    /// declared type. A zero-width case (Unit) contributes no payload.
    fn compileSumLiteral(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, value: ast_mod.AST, fields: []align(1) const myc.AnyType, expected: ?myc.dyn.Type) anyerror!Code {
        const pairs = switch (value.parsed) {
            .Table => |t| t,
            else => return error.SumExpectedTable,
        };
        if (pairs.len != 1) return error.SumNotSingleCase;
        const sel: usize = switch (pairs[0].left.parsed) {
            .Number => |s| std.fmt.parseInt(usize, s, 0) catch return error.SumExpectedIndex,
            else => return error.SumExpectedIndex,
        };
        if (sel >= fields.len) return error.SumCaseOutOfRange;

        // Load the selected case's dynamic type to type the payload. A
        // zero-width case (Unit) contributes no payload bits.
        const ct = try self.loadDynType(io, wo, gen, fields[sel]);
        const w = try self.atSize(io, gen, fields[sel]);
        const payload = if (w > 0)
            (try self.compileAST(io, wo, gen, scope, diags, pairs[0].right, ct)).node
        else
            try gen.imm(io, wo, 0, 0);

        const sum_at = try structAnyType(io, wo, .sum, fields);
        const type_node = try gen.craftExemplar(io, wo, sum_at);
        const built = try gen.pb.makeSum(type_node, try gen.pb.indexConst(@intCast(sel)), payload);
        return self.conform(io, wo, gen, scope, diags, .{ .node = built, .ty = .{ .sum = fields } }, expected, value);
    }

    /// compileSExpr lowers an SExpr: a primitive form at the head (`let`
    /// bindings, `match`, `cond`, `condNot`, `concat`, `unite`, `xor`), or a
    /// function application. Primitives are only handled at the head of an
    /// SExpr; a primitive is never a symbol, so one in any other position is
    /// rejected by compileAST. `expected` threads the desired mycelium type to
    /// forms that can be checked against it.
    fn compileSExpr(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, children: []const ast_mod.AST, expected: ?myc.dyn.Type) anyerror!Code {
        const prim = resolveHeadPrim(gen.prims, children);
        if (prim) |p| {
            switch (p) {
                // let {k: e, ...} body..., or the side-effectful statement
                // form: let x e binds x into the current scope for the rest of
                // the lambda body, evaluating to Unit.
                .let => {
                    if (children.len != 3) return error.UnsupportedBody;
                    switch (children[1].parsed) {
                        .Table => |table| {
                            var child = Scope.init(gen.alloc, scope);
                            defer child.deinit();
                            for (table) |pair| {
                                const nm = switch (pair.left.parsed) {
                                    .Symbol => |s| s,
                                    else => return error.ExpectedSymbol,
                                };
                                // Binding expressions are type-checked against
                                // the value they will feed when reachable; for
                                // now they are compiled without an expected
                                // type.
                                const v = try self.compileAST(io, wo, gen, scope, diags, pair.right, null);
                                try child.put(nm, v);
                            }
                            return self.compileAST(io, wo, gen, &child, diags, children[2], expected);
                        },
                        .Symbol => |nm| {
                            // The binding value sees the outer names; it is
                            // compiled without an expected type like the table
                            // form's binding expressions.
                            const v = try self.compileAST(io, wo, gen, scope, diags, children[2], null);
                            try scope.put(nm, v);
                            const unit: Code = .{ .node = try gen.imm(io, wo, 0, 0), .ty = .{ .product = &.{} } };
                            return self.conform(io, wo, gen, scope, diags, unit, expected, node);
                        },
                        else => return error.UnsupportedBody,
                    }
                },
                // match: (match <input> { value : <expr>, ... })
                .match => {
                    if (children.len != 3) return error.UnsupportedBody;
                    return self.compileMatch(io, wo, gen, scope, diags, node, children, expected);
                },
                // Primitive op forms: (cond gate x), (condNot gate x),
                // (concat a b), (unite a b), (xor a b). These lower to
                // mycelium instructions rather than to a call of some Proc.
                .cond => {
                    if (children.len != 3) return error.UnsupportedBody;
                    const gate = try self.compileArgSoft(io, wo, gen, scope, diags, children[1], try bitWidthTy(io, wo, 1));
                    const x = try self.compileAST(io, wo, gen, scope, diags, children[2], expected);
                    return self.conform(io, wo, gen, scope, diags, .{ .node = try gen.pb.cond(gate.node, x.node), .bits = x.bits, .ty = x.ty }, expected, node);
                },
                .condNot => {
                    if (children.len != 3) return error.UnsupportedBody;
                    const gate = try self.compileArgSoft(io, wo, gen, scope, diags, children[1], try bitWidthTy(io, wo, 1));
                    const x = try self.compileAST(io, wo, gen, scope, diags, children[2], expected);
                    return self.conform(io, wo, gen, scope, diags, .{ .node = try gen.pb.condNot(gate.node, x.node), .bits = x.bits, .ty = x.ty }, expected, node);
                },
                .concat => {
                    if (children.len != 3) return error.UnsupportedBody;
                    const a = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const b = try self.compileAST(io, wo, gen, scope, diags, children[2], null);
                    // Concatenating two values of the same List element type
                    // (e.g. two Strings) lowers to a real list concat — the two
                    // list cells packed into an Array[List[T], 2] and merged by
                    // LIST_CONCAT — rather than a bit-wise Product merge, which
                    // would nest the cells instead of flattening the bytes.
                    if (listCatType(a.ty, b.ty)) |list_ty| {
                        const list_at = try anyTypeFor(io, wo, list_ty);
                        const arr_at = try myc.AnyType.init(myc.ArrayType, io, wo, .{ .elem = list_at, .len = 2 });
                        const type_node = try gen.craftExemplar(io, wo, arr_at);
                        const cells = try gen.pb.craft(type_node, try gen.pb.concat(a.node, b.node));
                        const result: Code = .{ .node = try gen.pb.listConcat(cells), .ty = list_ty };
                        return self.conform(io, wo, gen, scope, diags, result, expected, node);
                    }
                    const bits = if (a.bits != null and b.bits != null) a.bits.? + b.bits.? else null;
                    const ty = if (bits) |bw| try bitWidthTy(io, wo, bw) else null;
                    const result: Code = .{ .node = try gen.pb.concat(a.node, b.node), .bits = bits, .ty = ty };
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                .unite => {
                    if (children.len != 3) return error.UnsupportedBody;
                    const a = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const b = try self.compileAST(io, wo, gen, scope, diags, children[2], null);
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
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                .xor => {
                    if (children.len != 3) return error.UnsupportedBody;
                    // xor compiles inline (no secondary Proc), so it never needs a
                    // second Builder. a and b are 1-bit; concat to a 2-bit select
                    // and MUX over the [0,1,1,0] truth table.
                    const a = try self.compileArgSoft(io, wo, gen, scope, diags, children[1], try bitWidthTy(io, wo, 1));
                    const b = try self.compileArgSoft(io, wo, gen, scope, diags, children[2], try bitWidthTy(io, wo, 1));
                    const sel = try gen.pb.concat(a.node, b.node);
                    const table = try gen.imm(io, wo, 4, 0b0110);
                    const result = try gen.pb.mux(table, sel);
                    const code = Code{ .node = result, .bits = @as(?u16, 1), .ty = try bitWidthTy(io, wo, 1) };
                    return self.conform(io, wo, gen, scope, diags, code, expected, node);
                },
                // eq(a, b) => Bit: content equality of two runtime values.
                .eq => {
                    if (children.len != 3) return error.UnsupportedBody;
                    const a = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const b = try self.compileArgSoft(io, wo, gen, scope, diags, children[2], a.ty);
                    const code = Code{ .node = try gen.pb.eq(a.node, b.node), .bits = @as(?u16, 1), .ty = try bitWidthTy(io, wo, 1) };
                    return self.conform(io, wo, gen, scope, diags, code, expected, node);
                },
                // add(a, b) => Array[Bit, 32]: modular 32-bit addition. Both
                // operands must be statically Array[Bit, 32]; an unknown or
                // differing width is a type error, and any other equal width is
                // unsupported for now. It lowers to an apply of the add32
                // accelerator Proc (a full-adder program) to concat(a, b).
                .add => {
                    if (children.len != 3) return error.UnsupportedBody;
                    return self.compileAdd(io, wo, gen, scope, diags, node, children, expected);
                },
                // field(prod, i) evaluates to the i-th field of a Product.
                .field => {
                    if (children.len != 3) return error.UnsupportedBody;
                    const prod = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const idx = try self.compileAST(io, wo, gen, scope, diags, children[2], try bitWidthTy(io, wo, 32));
                    // A Distinct operand (a Struct/TaggedUnion spelled through
                    // a primitive field form) is UNCRAFTed to its base first,
                    // so FIELD sees a statically-known container.
                    const prod_node = if (prod.ty) |t| (if (t == .distinct) try gen.pb.uncraft(prod.node) else prod.node) else prod.node;
                    const result: Code = .{ .node = try gen.pb.field(prod_node, idx.node) };
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                // listslot(list, idx) evaluates to the idx-th element of a List.
                .listslot => {
                    if (children.len != 3) return error.UnsupportedBody;
                    const list = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const idx = try self.compileAST(io, wo, gen, scope, diags, children[2], try bitWidthTy(io, wo, 32));
                    const result: Code = .{ .node = try gen.pb.listSlot(list.node, idx.node) };
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                // list([a, b, ...]) builds a mycelium List from an array
                // literal. The element type is taken from the first element
                // (the elements must agree on a uniform type/layout).
                .list => {
                    if (children.len != 2) return error.UnsupportedBody;
                    const items = switch (children[1].parsed) {
                        .Array => |a| a,
                        else => return error.ListExpectedArray,
                    };
                    if (items.len > MaxParams) return error.TooManyParameters;
                    if (items.len == 0) return error.CannotInfer;
                    const first = try self.compileAST(io, wo, gen, scope, diags, items[0], null);
                    const elem_ty = first.ty orelse return error.CannotInfer;
                    const elem_at = anyTypeFor(io, wo, elem_ty) catch return error.CannotInfer;
                    var bits = first.node;
                    for (1..items.len) |i| {
                        const e = try self.compileArgSoft(io, wo, gen, scope, diags, items[i], elem_ty);
                        bits = try gen.pb.concat(bits, e.node);
                    }
                    const crafted = try buildListValue(gen, io, wo, bits, items.len, elem_at);
                    return self.conform(io, wo, gen, scope, diags, .{ .node = crafted, .ty = .{ .list = .{ .elem = elem_at } } }, expected, node);
                },
                // typed(T, expr) compiles `expr` with expected type T, where T is
                // a type expression known at compile time.
                .typed => {
                    if (children.len != 3) return error.UnsupportedBody;
                    // A macro-headed type expression (e.g. `(Maybe AnyValue)`,
                    // where Maybe is the preamble `(Sum elem Unit)` macro)
                    // expands before layout/type resolution.
                    var expanded: ?ast_mod.AST = null;
                    defer if (expanded) |e| freeAST(gen.alloc, e);
                    const type_expr = if (try expandMacro(gen.alloc, gen.macros, children[1])) |e| blk: {
                        expanded = e;
                        break :blk e;
                    } else children[1];
                    // A Struct type compiles its value as a name-keyed literal
                    // matched order-independently against the struct layout.
                    if (try resolveStructLayout(std.heap.page_allocator, io, wo, gen.ro, gen.file_scope, gen.asts, type_expr)) |layout| {
                        defer std.heap.page_allocator.free(layout.fields);
                        return self.compileStructLiteral(io, wo, gen, scope, diags, children[2], layout, expected);
                    }
                    // A TaggedUnion compiles its value as a single-case, name-keyed
                    // literal (the name selects the active case).
                    if (try resolveUnionLayout(std.heap.page_allocator, io, wo, gen.ro, gen.file_scope, gen.asts, type_expr)) |layout| {
                        defer std.heap.page_allocator.free(layout.fields);
                        return self.compileUnionLiteral(io, wo, gen, scope, diags, children[2], layout, expected);
                    }
                    const ty = try resolveType(std.heap.page_allocator, io, wo, gen.ro, gen.file_scope, gen.asts, type_expr);
                    // A bare Sum compiles its value as a single-case, index-keyed
                    // literal (the numeric key selects the active case).
                    if (ty == .sum) {
                        return self.compileSumLiteral(io, wo, gen, scope, diags, children[2], ty.sum, expected);
                    }
                    const result = try self.compileAST(io, wo, gen, scope, diags, children[2], ty);
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                // uncraft(x) deconstructs a crafted value: a Distinct drops
                // its mark, a List becomes Product[Ref[Array[T, n]], B32].
                // The result type is dynamic.
                .uncraft => {
                    if (children.len != 2) return error.UnsupportedBody;
                    const x = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const result: Code = .{ .node = try gen.pb.uncraft(x.node) };
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                // which(x) evaluates to the active Sum case index as a B32.
                .which => {
                    if (children.len != 2) return error.UnsupportedBody;
                    const x = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const result: Code = .{ .node = try gen.pb.which(x.node), .bits = @as(?u16, 32), .ty = try bitWidthTy(io, wo, 32) };
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                // interact(port, value) sends `value` to the host on `port`
                // and evaluates to the response.
                .interact => {
                    if (children.len != 3) return error.UnsupportedBody;
                    const port = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const value = try self.compileAST(io, wo, gen, scope, diags, children[2], null);
                    const result: Code = .{ .node = try gen.pb.interact(port.node, value.node) };
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                // post(x) => Ref[T]
                .post => {
                    if (children.len != 2) return error.UnsupportedBody;
                    const x = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const result: Code = .{ .node = try gen.pb.postRef(x.node) };
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                // load(ref) => T
                .load => {
                    if (children.len != 2) return error.UnsupportedBody;
                    const ref = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const result: Code = .{ .node = try gen.pb.loadRef(ref.node) };
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                // unwrapAnyValue(T, av) => T: derefs an AnyValue, checking its
                // runtime descriptor matches the compile-time type T. The
                // context marshals its ports as AnyValue-wrapped Port tokens;
                // unwrapAnyValue loads the token (typed by T) so it can be used
                // as interact's port argument or an Input/Output sum payload.
                // A mismatch panics at runtime.
                .unwrapAnyValue => {
                    if (children.len != 3) return error.UnsupportedBody;
                    const ty = try resolveType(std.heap.page_allocator, io, wo, gen.ro, gen.file_scope, gen.asts, children[1]);
                    const at = try anyTypeFor(io, wo, ty);
                    // Compile the AnyValue operand first so the type descriptor
                    // constant (emitted by addConst) lands immediately before
                    // the ANYVALUE_UNWRAP, within its 8-bit relative operand
                    // range.
                    const av = try self.compileAST(io, wo, gen, scope, diags, children[2], null);
        const type_node = try gen.addConst(tightBytes(myc.AnyType, &at), try anyTypeFor(io, wo, .{ .any_type = .{} }));
                    const result: Code = .{ .node = try gen.pb.anyValueUnwrap(av.node, type_node), .bits = dynTypeBits(ty), .ty = ty };
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                // apply(proc, input) => output. When the callee is the self
                // op (a recursion), the result has the enclosing lambda's
                // return type; the input is compiled at its natural width
                // (typed B<n> forces the declared parameter width).
                .apply => {
                    if (children.len != 3) return error.UnsupportedBody;
                    const proc = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const input = try self.compileAST(io, wo, gen, scope, diags, children[2], null);
                    var input_node = input.node;
                    const is_self = isSelfRef(children[1]);
                    if (is_self) {
                        if (gen.input_flat) |flat| {
                            // A 3+ parameter recursion's concat-built input is
                            // nested; craft it into the lambda's flat parameter
                            // product so its FIELD bindings resolve.
                            const exemplar = try gen.craftExemplar(io, wo, flat);
                            input_node = try gen.pb.craft(exemplar, input_node);
                        }
                    }
                    var result: Code = .{ .node = try gen.pb.apply(proc.node, input_node) };
                    if (is_self) {
                        // The recursion returns the lambda's own type: the
                        // resolved return type (e.g. (Maybe AnyValue)), or the
                        // simpler expected type (e.g. B8) when unresolved.
                        const out_ty = gen.ret_ty orelse expected;
                        if (out_ty) |rt| {
                            if (classifyExpected(rt) != .any) {
                                // Normalize both the live result and the
                                // dead-arm placeholder to the declared return
                                // shape, so every match arm is a single cell
                                // of that shape.
                                const out_at = try anyTypeFor(io, wo, rt);
                                const exemplar = try gen.craftExemplar(io, wo, out_at);
                                const crafted = try gen.pb.craft(exemplar, result.node);
                                result = .{ .node = crafted, .ty = rt };
                                if (std.meta.activeTag(rt) == .array) {
                                    result.bits = @intCast(rt.array.len);
                                }
                            }
                        }
                    }
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                // eval(lazy) => T
                .eval => {
                    if (children.len != 2) return error.UnsupportedBody;
                    const lazy = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const result: Code = .{ .node = try gen.pb.eval(lazy.node) };
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                // const(x) evaluates to its argument, marking it a
                // compile-time constant.
                ._const => {
                    if (children.len != 2) return error.UnsupportedBody;
                    return self.compileAST(io, wo, gen, scope, diags, children[1], expected);
                },
                // (#proc <lambda>) compiles the lambda as a proc: an In-only
                // input, no closure-context parameter. The lambda must not
                // close over any enclosing-scope variable: those cannot be
                // closed over at compile time, so a capturing lambda is an
                // error. The 3-argument form is the mycelium-level
                // proc(in_ty, out_ty, anyprog) constructor.
                ._proc => {
                    if (children.len == 2) {
                        const lambda = switch (children[1].parsed) {
                            .Lambda => |l| l,
                            else => return error.ExpectedLambdaValue,
                        };
                        return self.compileLambdaExpr(io, wo, gen, scope, diags, node, lambda, expected, .proc);
                    }
                    if (children.len != 4) return error.UnsupportedBody;
                    const in_ty = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
                    const out_ty = try self.compileAST(io, wo, gen, scope, diags, children[2], null);
                    const prog = try self.compileAST(io, wo, gen, scope, diags, children[3], null);
                    const result: Code = .{ .node = try gen.pb.procSep(in_ty.node, out_ty.node, prog.node) };
                    return self.conform(io, wo, gen, scope, diags, result, expected, node);
                },
                // (#closure <lambda>) always compiles the lambda as a closure:
                // a Product[Ctx, In] input with the closure context as the
                // first parameter, even when the context is Unit.
                .closure => {
                    if (children.len != 2) return error.UnsupportedBody;
                    const lambda = switch (children[1].parsed) {
                        .Lambda => |l| l,
                        else => return error.ExpectedLambdaValue,
                    };
                    return self.compileLambdaExpr(io, wo, gen, scope, diags, node, lambda, expected, .closure);
                },
                else => return error.UnsupportedBody,
            }
        } else if (children.len > 0 and children[0].parsed == .Prim) {
            // A `#name` head that resolves to no primitive names an unknown
            // primitive. This is a semantic error: the parse accepts any
            // `#name` token, and satisfying the name at compile time is the
            // compiler's job.
            return error.UnknownPrim;
        }
        return self.compileApply(io, wo, gen, scope, diags, node, children, expected);
    }

    /// compileMatch lowers `(match <input> { value : <expr>, ... })` to
    /// cond/condNot/concat/unite. The input is compared against each table
    /// value in order; the first arm whose value equals the input is
    /// selected. Each arm lowers to `cond(eq(input, v_i), e_i)` with the
    /// "not already matched" condition folded in via `condNot`, and the arms
    /// are united. All arm expressions must be the same type.
    fn compileMatch(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, children: []const ast_mod.AST, expected: ?myc.dyn.Type) anyerror!Code {
        _ = .{ self, io, wo, gen, diags, node };
        const input = try self.compileAST(io, wo, gen, scope, diags, children[1], null);
        const table = switch (children[2].parsed) {
            .Table => |t| t,
            else => return error.ExpectedMatchTable,
        };
        if (table.len == 0) return error.EmptyMatch;

        // Compile each arm, recording its node, its constant value, and its
        // static bit width so we can enforce that all arms have the same type.
        var arms: [MaxParams]Code = undefined;
        var values: [MaxParams]u16 = undefined;
        var ref_bits: ?u16 = null;
        if (table.len > MaxParams) return error.TooManyParameters;
        for (table, 0..) |pair, i| {
            const v = switch (pair.left.parsed) {
                .Number => |s| try std.fmt.parseInt(u16, s, 0),
                else => return error.MatchValueNotConstant,
            };
            const arm = try self.compileAST(io, wo, gen, scope, diags, pair.right, expected);
            // If the arm's width is statically known, it must agree with the
            // first statically-known arm.
            if (arm.bits) |b| {
                if (ref_bits) |r| {
                    if (r != b) return error.MatchTypeMismatch;
                } else {
                    ref_bits = b;
                }
            }
            arms[i] = arm;
            values[i] = v;
        }

        // Build gates: g_i = eq(input, const_i). The constant is emitted at
        // the input's width when known (so byte-length-sensitive eq compares
        // equal-length values, e.g. a B32 WHICH result), else at its own
        // natural width.
        // Build gates: g_i = eq(input, const_i). The constant is emitted at
        // the input's width when known (so byte-length-sensitive eq compares
        // equal-length values, e.g. a B32 WHICH result), else at its own
        // natural width.
        var gates: [MaxParams]myc.ProgBuilder.Node = undefined;
        for (0..table.len) |i| {
            const v = values[i];
            const cwidth: u8 = if (input.bits) |ib|
                if (ib <= 24) @intCast(ib) else 32
            else
                numWidth(v);
            const c = try gen.imm(io, wo, cwidth, v);
            gates[i] = try gen.pb.eq(input.node, c);
        }

        const n = table.len;
        // For two arms unite(a0, rest) selects a0 when gate 0 holds, else
        // rest (defined iff gate 1 holds).
        if (n == 2) {
            const a0 = try gen.pb.cond(gates[0], arms[0].node);
            const a1 = try gen.pb.cond(gates[1], arms[1].node);
            const rest = try gen.pb.condNot(gates[0], a1);
            const result = try gen.pb.unite(a0, rest);
            return .{ .node = result, .bits = ref_bits };
        }
        // More than two arms: fold them into a condNot chain. Each arm
        // cell_i is defined iff its gate g_i holds,no earlier gate holds;
        // at each unite exactly one operand is defined, so earlier arms
        // win in order.
        var cells: [MaxParams]myc.ProgBuilder.Node = undefined;
        for (0..n) |i| {
            // cell_i is defined iff g_i holds. The gates are mutually exclusive
            // when the constants are distinct, so at most one cell is defined.
            cells[i] = try gen.pb.cond(gates[i], arms[i].node);
        }
        var acc = cells[n - 1];
        var k: usize = n - 1;
        while (k > 0) {
            k -= 1;
            acc = try gen.pb.unite(cells[k], try gen.pb.condNot(gates[k], acc));
        }
        return .{ .node = acc, .bits = ref_bits };
    }

    /// compileAdd lowers `(add a b)` to an apply of the add32 accelerator
    /// Proc to Product[a, b] (their concat). Both operands must be statically
    /// known Array[Bit, n] values with the same n, and for now n must be 32:
    /// a wider add has no lowering yet, and a narrower one is rejected too
    /// (the operands are not Array[Bit, 32] as declared). The result is
    /// statically Array[Bit, 32].
    fn compileAdd(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, children: []const ast_mod.AST, expected: ?myc.dyn.Type) anyerror!Code {
        _ = .{ self, io, wo, gen, scope, diags, node };
        // Literal operands are widened to B32 so `(add 1 2)` compiles;
        // non-literals keep their natural width and are checked below.
        const b32 = try bitWidthTy(io, wo, 32);
        const a = try self.compileArgSoft(io, wo, gen, scope, diags, children[1], b32);
        const b = try self.compileArgSoft(io, wo, gen, scope, diags, children[2], b32);
        if (a.bits == null or b.bits == null or a.bits.? != b.bits.?) return error.AddTypeMismatch;
        const width = a.bits.?;
        if (width != 32) return error.AddWidthUnsupported;

        // The add32 accelerator program, built (and written) to the output
        // store at compile time: Proc[Product[Array[Bit, 32], Array[Bit, 32]],
        // Array[Bit, 32]]. The VM accelerates applies whose program is
        // bit-equal to Accels.add32.prog, so this apply runs the native
        // wrapping add; the same blob is now in the store, so a VM without the
        // accelerator can still load and interpret the full-adder program.
        const adder_prog = try vm.accelerators.buildFullAdder(io, wo);
        std.debug.assert(adder_prog == (try vm.accelerators.Accels.add32()).prog);
        const PT = myc.Proc(myc.Product(&.{ u32, u32 }), u32);
        const proc_ty = try zmyc.deriveAnyType(PT, io, wo);
        const proc_node = try gen.addConst(tightBytes(PT, &PT{ .prog = adder_prog }), proc_ty);

        const both = try gen.pb.concat(a.node, b.node);
        const result: Code = .{
            .node = try gen.pb.apply(proc_node, both),
            .bits = @as(?u16, 32),
            .ty = try bitWidthTy(io, wo, 32),
        };
        return self.conform(io, wo, gen, scope, diags, result, expected, node);
    }

    /// erasureParam reports whether a declared parameter type erases a passing
    /// value into a real AnyValue cell: an AnyValue slot (or an unresolvable/
    /// opaque one, whose descriptor falls back to opaque_) has a fixed
    /// 544-bit cell layout instead of a native width, so a concrete argument must
    /// be erased (post + type tag) to match it.
    fn erasureParam(ty: myc.dyn.Type) bool {
        return switch (ty) {
            .any_value, .opaque_ => true,
            else => false,
        };
    }

    /// compileApply lowers `(f a b)` into an APPLY of the referenced Proc to
    /// an input crafted as Product[Ctx, In] with Ctx implicitly empty. When
    /// the head resolves to an Array or List binding, the call is a container
    /// access/assignment instead (see compileContainerCall). The result of a
    /// Proc apply is dynamic, so only an `any` expected type is provable.
    fn compileApply(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, children: []const ast_mod.AST, expected: ?myc.dyn.Type) anyerror!Code {
        // A macro call in expression position expands to its body, which is
        // then compiled normally (so nested macro calls and prim forms expand).
        if (try expandMacro(gen.alloc, gen.macros, node)) |expanded| {
            defer freeAST(gen.alloc, expanded);
            return self.compileAST(io, wo, gen, scope, diags, expanded, expected);
        }
        if (children.len >= 1 and children[0].parsed == .Symbol) {
            const head_sym = children[0].parsed.Symbol;
            if (scope.get(head_sym)) |callee_code| {
                if (try self.compileContainerCall(io, wo, gen, scope, diags, node, children, callee_code, expected)) |code| return code;
            }
        }
        if (expected) |exp| {
            if (classifyExpected(exp) != .any) {
                return error.CannotInfer;
            }
        }
        if (children.len < 1) return error.UnsupportedBody;
        const head = switch (children[0].parsed) {
            .Symbol => |s| s,
            else => return error.UnsupportedBody,
        };
        // Resolve the callee as a plain function: a primitive/def'd Proc in
        // the builtin or values indexes, or an imported symbol (`ns.get`)
        // dumped into the file's scope by dumpModule. Container values (an
        // imported array/list/product/sum) are not plain functions; those use
        // compileContainerCall, so only a Proc-typed scope value qualifies.
        var callee: ?myc.AnyValue = gen.builtins.get(head) orelse gen.values.get(head);
        if (callee == null) {
            if (gen.file_scope.get(head)) |v| {
                if (v._type.type2.code == .PROC) callee = v;
            }
        }
        if (callee == null) return error.UndefinedSymbol;
        const callee_v = callee.?;

        // Resolve the callee's Proc descriptor: the descriptor's in/out are
        // the source of truth for argument types. A def'd lambda in another
        // package (whose AST is unavailable here) carries the same descriptor,
        // so cross-package call sites pack arguments against it too.
        const callee_dyn = try self.loadDynType(io, wo, gen, callee_v._type);
        if (callee_dyn != .proc) return error.NotAProc;
        const pd = callee_dyn.proc;
        const out_ty: ?myc.dyn.Type = try typeFromAnyType(std.heap.page_allocator, io, gen.ro, pd.out);
        const out_bits = if (out_ty) |t| dynTypeBits(t) else null;

        const nargs = children.len - 1;
        if (nargs > MaxParams) return error.TooManyParameters;

        if (isProcInput(callee_v)) {
            return self.compileProcApply(io, wo, gen, scope, diags, callee_v, pd.in, nargs, children, out_bits, out_ty);
        }

        // A closure-shaped callee: the input is Product[Ctx, In] with Ctx the
        // closure context (empty at a call site). The user-visible arguments
        // are passed as In, exactly as before; a def'd lambda in this file
        // supplies declared parameter types to nudge literal widths.
        const param_types = calleeParamTypes(io, wo, gen.ro, gen.file_scope, gen.asts, head);
        var args: [MaxParams]myc.ProgBuilder.Node = undefined;
        var arg_codes: [MaxParams]Code = undefined;
        for (children[1..], 0..) |arg, i| {
            const preferred: ?myc.dyn.Type = if (param_types) |pts| (if (i < pts.len) pts[i] else null) else null;
            var a = try self.compileArgSoft(io, wo, gen, scope, diags, arg, preferred);
            if (param_types) |pts| {
                if (i < pts.len and (pts[i] orelse null) != null and erasureParam(pts[i].?)) {
                    if (a.ty) |at| {
                        if (!erasureParam(at)) a.node = try self.eraseToAnyValue(io, wo, gen, a);
                    }
                }
            }
            args[i] = a.node;
            arg_codes[i] = a;
        }
        const in_node = if (nargs == 1)
            args[0]
        else if (nargs == 0)
            try gen.imm(io, wo, 0, 0)
        else blk: {
            var acc = try gen.pb.concat(args[0], args[1]);
            for (2..nargs) |i| acc = try gen.pb.concat(acc, args[i]);
            break :blk acc;
        };
        const input_node = try gen.pb.concat(try gen.imm(io, wo, 0, 0), in_node);
        // 3+ arguments: the concat chain nests, but the callee FIELD-binds its
        // parameters flat. Craft the bits into a flat product of the callee's
        // declared parameter types so the binding resolves.
        if (nargs >= 3) {
            if (self.calleeFlatInput(io, wo, gen, head)) |flat| {
                const exemplar = try gen.craftExemplar(io, wo, flat);
                return .{ .node = try gen.pb.apply(try gen.refConst(io, callee_v), try gen.pb.craft(exemplar, input_node)), .bits = out_bits, .ty = out_ty };
            }
            // The callee's declaration (an imported closure: no parameter table
            // in this file) is unavailable, so shape the flat product from the
            // compiled arguments' static types.
            if (self.argsFlatType(io, wo, arg_codes[0..nargs])) |flat| {
                const exemplar = try gen.craftExemplar(io, wo, flat);
                return .{ .node = try gen.pb.apply(try gen.refConst(io, callee_v), try gen.pb.craft(exemplar, input_node)), .bits = out_bits, .ty = out_ty };
            }
        }

        const callee_node = try gen.refConst(io, callee_v);
        return .{ .node = try gen.pb.apply(callee_node, input_node), .bits = out_bits, .ty = out_ty };
    }

    /// compileProcApply compiles the descriptor-driven apply of a proc-shaped
    /// callee: each argument is compiled against the callee's declared
    /// parameter type (the `in` product's field, or the single parameter cell
    /// of a one-argument proc). A statically-known argument type that
    /// disagrees with the declared field type is an error (ApplyArgTypeMismatch);
    /// a concrete value passed into an AnyValue (or opaque) slot is erased into
    /// a real 544-bit AnyValue cell so the callee's input packing keeps the
    /// declared width. The nested concat-built input of a 3+ argument call is
    /// crafted into the callee's flat `in` product, matching how the callee
    /// FIELD-binds its parameters.
    fn compileProcApply(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, callee_v: myc.AnyValue, in_descriptor: myc.AnyType, nargs: usize, children: []const ast_mod.AST, out_bits: ?u16, out_ty: ?myc.dyn.Type) anyerror!Code {
        const in_ty = try typeFromAnyType(std.heap.page_allocator, io, gen.ro, in_descriptor);
        const fields: []align(1) const myc.AnyType = switch (in_ty) {
            .product => |fs| fs,
            // A one-parameter proc's input is the parameter cell itself; a
            // zero-parameter proc's input is the empty product.
            else => blk: {
                var single: [1]myc.AnyType align(1) = undefined;
                single[0] = in_descriptor;
                break :blk single[0..];
            },
        };
        if (fields.len != nargs) return error.TooManyParameters;

        var nodes: [MaxParams]myc.ProgBuilder.Node = undefined;
        for (children[1..], 0..) |arg, i| {
            const field_ty = try self.loadDynType(io, wo, gen, fields[i]);
            var a = try self.compileArgSoft(io, wo, gen, scope, diags, arg, field_ty);
            if (erasureParam(field_ty)) {
                // AnyValue/opaque slot: a statically-known concrete value is
                // erased into a real AnyValue cell (post + type tag).
                if (a.ty) |at| {
                    if (!erasureParam(at)) a.node = try self.eraseToAnyValue(io, wo, gen, a);
                }
            } else if (a.ty) |at| {
                if (!typesMatch(at, field_ty)) return error.ApplyArgTypeMismatch;
            }
            nodes[i] = a.node;
        }

        const in_node = if (nargs == 1)
            nodes[0]
        else if (nargs == 0)
            try gen.imm(io, wo, 0, 0)
        else blk: {
            var acc = try gen.pb.concat(nodes[0], nodes[1]);
            for (2..nargs) |i| acc = try gen.pb.concat(acc, nodes[i]);
            break :blk acc;
        };
        if (nargs >= 3) {
            const exemplar = try gen.craftExemplar(io, wo, in_descriptor);
            const input_node = try gen.pb.craft(exemplar, in_node);
            return .{ .node = try gen.pb.apply(try gen.refConst(io, callee_v), input_node), .bits = out_bits, .ty = out_ty };
        }
        return .{ .node = try gen.pb.apply(try gen.refConst(io, callee_v), in_node), .bits = out_bits, .ty = out_ty };
    }

    /// calleeFlatInput resolves a def'd callee's parameter table to the flat
    /// Product descriptor of its declared parameter types, or null.
    fn calleeFlatInput(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, head: []const u8) ?myc.AnyType {
        _ = self;
        const lam = calleeLambda(gen.asts, head) orelse return null;
        return flatParamType(io, wo, gen.ro, gen.file_scope, gen.asts, lam[0].parsed.Table);
    }

    /// argsFlatType builds the flat Product descriptor from the compiled
    /// argument types of a 3+ argument call, or null when any argument's
    /// static type is unknown (the concat input then stays nested). It is the
    /// fallback for an imported callee whose declaration is not in this file:
    /// the arguments' natural widths match the callee's declared parameter
    /// types, so crafting the input to this shape lets the callee's FIELD
    /// bindings slice the right cells.
    fn argsFlatType(self: *Self, io: std.Io, wo: stores.WO, codes: []const Code) ?myc.AnyType {
        _ = self;
        if (codes.len < 3) return null;
        for (codes) |c| if (c.ty == null) return null;
        const fields = std.heap.page_allocator.allocWithOptions(myc.AnyType, codes.len, std.mem.Alignment.@"1", null) catch return null;
        defer std.heap.page_allocator.free(fields);
        for (codes, 0..) |c, i| {
            fields[i] = anyTypeFor(io, wo, c.ty.?) catch return null;
        }
        return structAnyType(io, wo, .product, fields) catch null;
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
    fn compileContainerCall(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, children: []const ast_mod.AST, callee: Code, expected: ?myc.dyn.Type) anyerror!?Code {
        const cont = callee.ty orelse return null;
        switch (cont) {
            .array, .list => {
                if (children.len == 1) return null;
                if (children.len > 3) return error.UnsupportedBody;
                return self.compileSlotCall(io, wo, gen, scope, diags, node, children, callee, cont, expected);
            },
            .product, .sum => {
                if (children.len == 1) {
                    // Only sums have a tag; a product with no arguments is
                    // not a container call and falls through.
                    if (cont != .sum) return null;
                    return try self.compileWhichCall(io, wo, gen, scope, diags, node, children, callee, expected);
                }
                if (children.len != 2) return error.UnsupportedBody;
                // A numeric literal index resolves statically (typed
                // result); a dynamic B32 index expression has a dynamic
                // result. Sums fault at runtime when the case is inactive.
                if (children[1].parsed == .Number) {
                    const v = try std.fmt.parseInt(u16, children[1].parsed.Number, 0);
                    const fields: []align(1) const myc.AnyType = switch (cont) {
                        .product => |fs| fs,
                        .sum => |cs| cs,
                        else => unreachable,
                    };
                    if (v >= fields.len) return error.FieldOutOfRange;
                    return self.fieldAccessCode(io, wo, gen, scope, diags, node, callee, fields[v], @intCast(v), expected);
                }
                const idx = try self.compileAST(io, wo, gen, scope, diags, children[1], try bitWidthTy(io, wo, 32));
                const field_node = try gen.pb.field(callee.node, idx.node);
                const code = Code{ .node = field_node, .bits = null, .ty = null };
                return (try self.conform(io, wo, gen, scope, diags, code, expected, node));
            },
            .distinct => {
                // A Distinct is a Struct (Product base + StructDesc mark) or
                // a TaggedUnion (Sum base + SumInfo mark). The mark resolves
                // field/case names to indices at compile time.
                const base = try self.loadDynType(io, wo, gen, cont.distinct.base);
                const fields: []align(1) const myc.AnyType = switch (base) {
                    .product => |fs| fs,
                    .sum => |cs| cs,
                    else => return error.NoFieldNames,
                };
                if (children.len == 1) {
                    // WHICH is only meaningful for a sum base.
                    if (base != .sum) return null;
                    return try self.compileWhichCall(io, wo, gen, scope, diags, node, children, callee, expected);
                }
                if (children.len != 2) return error.UnsupportedBody;
                const unknown: anyerror = if (base == .sum) error.UnionUnknownCase else error.StructUnknownField;
                const si = try resolveNameIndex(io, gen, cont.distinct.mark, children[1], unknown);
                // The operand's static type is the Distinct; UNCRAFT it to its
                // base Product/Sum first (mirroring opField), so FIELD sees a
                // statically-known container.
                const base_node = try gen.pb.uncraft(callee.node);
                const base_callee = Code{ .node = base_node, .ty = base };
                return self.fieldAccessCode(io, wo, gen, scope, diags, node, base_callee, fields[si], si, expected);
            },
            else => return null,
        }
    }

    /// fieldAccessCode lowers a field/case access to a FIELD with the
    /// statically-resolved index. The result carries the field/case's
    /// static type; for sums the mvm faults when the case is not active.
    fn fieldAccessCode(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, callee: Code, field_at: myc.AnyType, si: u32, expected: ?myc.dyn.Type) anyerror!?Code {
        const field_ty = try self.loadDynType(io, wo, gen, field_at);
        const field_node = try gen.pb.field(callee.node, try gen.pb.indexConst(si));
        const code = Code{ .node = field_node, .bits = dynTypeBits(field_ty), .ty = field_ty };
        return (try self.conform(io, wo, gen, scope, diags, code, expected, node));
    }

    /// loadDynType loads a type descriptor's dynamic structure from the
    /// store, copying slice-backed variants (product/sum field lists) into
    /// the compile allocator so the result outlives the loader's arena.
    fn loadDynType(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, at: myc.AnyType) !myc.dyn.Type {
        _ = self;
        _ = try wo.post(io, &.{}); // Bit's empty descriptor blob
        var ht = myc.dyn.ManType.init(io, gen.alloc, gen.ro, at) catch return error.CannotInfer;
        defer ht.deinit();
        // The loaded structure outlives the loader's arena; allocate from
        // the page allocator so per-test leak checking does not flag it.
        return try dupDynType(std.heap.page_allocator, ht.x);
    }

    /// atSize computes the packed bit width of a type descriptor, recursively
    /// resolving nested product/sum/list/ref/port cases. Unlike unionCaseBits,
    /// it handles arbitrary runtime-sized types (String, Port, nested
    /// products), so a Sum case whose payload is an FS or a Port can be laid
    /// out when constructing a Sum value.
    fn atSize(self: *Self, io: std.Io, gen: *Gen, at: myc.AnyType) !myc.Size {
        _ = self;
        var ht = try myc.dyn.ManType.init(io, gen.alloc, gen.ro, at);
        defer ht.deinit();
        return try ht.x.sizeOf(io, gen.alloc, gen.ro);
    }

    /// resolveNameIndex resolves a field/case *name symbol* against a
    /// StructDesc or SumInfo mark (a List[Product[String, Byte]] value),
    /// returning the field/case's index. An unknown (or non-symbol) name
    /// raises `unknown`.
    fn resolveNameIndex(io: std.Io, gen: *Gen, mark: myc.AnyValue, name_ast: ast_mod.AST, unknown: anyerror) !u32 {
        const name = switch (name_ast.parsed) {
            .Symbol => |s| s,
            else => return error.ExpectedSymbol,
        };
        const raw = try myc.load(StructDescM, io, gen.ro, .{ .cid = mark.ref.cid });
        const entries = try zmyc.unmarshal([]StructDescEntry, gen.alloc, io, gen.ro, raw);
        defer gen.alloc.free(entries);
        for (entries) |e| {
            var buf: [256]u8 = undefined;
            const n = try myc.readString(io, gen.ro, e.name, buf[0..@min(buf.len, e.name.len)]);
            if (std.mem.eql(u8, name, buf[0..n])) return @intCast(e.index);
        }
        return unknown;
    }

    /// compileWhichCall lowers a zero-argument call on a Sum-typed (or
    /// Distinct-of-Sum) symbol to WHICH: the active case index as a B32
    /// value. Callers have verified the arity is exactly 1.
    fn compileWhichCall(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, children: []const ast_mod.AST, callee: Code, expected: ?myc.dyn.Type) anyerror!?Code {
        _ = children;
        const which_node = try gen.pb.which(callee.node);
        const code = Code{ .node = which_node, .bits = @as(?u16, 32), .ty = try bitWidthTy(io, wo, 32) };
        return (try self.conform(io, wo, gen, scope, diags, code, expected, node));
    }

    /// compileSlotCall lowers array/list call syntax: `(xs i)` accesses the
    /// i-th element and `(xs i v)` — arrays only — evaluates to a copy of
    /// `xs` with slot i set to v (a functional update). The index is
    /// compiled as a B32 value. The VM enforces index bounds and bit widths
    /// at runtime.
    fn compileSlotCall(self: *Self, io: std.Io, wo: stores.WO, gen: *Gen, scope: *Scope, diags: *Diagnostics, node: ast_mod.AST, children: []const ast_mod.AST, callee: Code, cont: myc.dyn.Type, expected: ?myc.dyn.Type) anyerror!?Code {
        const elem_at: myc.AnyType = switch (cont) {
            .array => |a| a.elem,
            .list => |l| l.elem,
            else => unreachable,
        };
        // Load the element type's structure to type the access result and
        // to type-check the assigned value.
        const elem = try self.loadDynType(io, wo, gen, elem_at);
        const idx = try self.compileAST(io, wo, gen, scope, diags, children[1], try bitWidthTy(io, wo, 32));
        if (children.len == 2) {
            // Access: (xs i) => T.
            const slot_node = switch (cont) {
                .array => try gen.pb.slot(callee.node, idx.node),
                .list => try gen.pb.listSlot(callee.node, idx.node),
                else => unreachable,
            };
            const code = Code{ .node = slot_node, .bits = dynTypeBits(elem), .ty = elem };
            return (try self.conform(io, wo, gen, scope, diags, code, expected, node));
        }
        // Assignment: (xs i v) evaluates to a copy of the container with
        // slot i set. Lists are immutable refs with no set lowering, so
        // only arrays support it.
        switch (cont) {
            .array => {},
            .list => return error.ListSetUnsupported,
            else => unreachable,
        }
        const value = try self.compileAST(io, wo, gen, scope, diags, children[2], elem);
        const updated = try gen.pb.setSlot(callee.node, idx.node, value.node);
        const code = Code{ .node = updated, .bits = callee.bits, .ty = cont };
        return (try self.conform(io, wo, gen, scope, diags, code, expected, node));
    }

    /// resolveMain resolves the `(main ...)` argument (if any) and turns it
    /// into the module's entrypoint Proc. Main is a function of exactly one
    /// argument whose input is that argument's type as provided — NOT wrapped
    /// in a Product — because mvm.apply hands the marshalled namespace (e.g.
    /// `build.Ctx`) to main as its whole input. A lambda declaring more than
    /// one parameter is a compile error (MainArity). A closure-shaped Proc is
    /// Product[Ctx, In]; promoting one to main "converts it back" to a
    /// Proc[In, Out] by stripping the context. A proc-shaped Proc's input is
    /// already In-only and is reused. Any other compile-time value is wrapped
    /// in a Proc[In, Out] whose single DATA node returns it.
    fn resolveMain(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, ro: stores.RO, diags: *Diagnostics, values_index: *const ValueIndex, def_arity: *const std.StringHashMap(usize), main_node: ?ast_mod.AST) anyerror!?myc.AnyValue {
        const node = main_node orelse return null;
        const name: ?[]const u8 = switch (node.parsed) {
            .Symbol => |s| s,
            else => null,
        };
        const value = if (name) |s|
            values_index.get(s) orelse {
                try self.recordErr(diags, error.UndefinedMain, node.beg, node.end);
                return null;
            }
        else
            try self.encodeLiteral(zctx, io, wo, node);

        if (value._type.type2.code != .PROC) {
            return try self.constantInit(zctx, io, wo, value);
        }
        // Already a Proc: promote it to main by re-typing as Proc[In, Out].
        // The arity tells us the shape of In; a lambda may declare zero or one
        // parameter only.
        const n = if (name) |s|
            def_arity.get(s) orelse {
                try self.recordErr(diags, error.WrongMainType, node.beg, node.end);
                return null;
            }
        else
            0;
        if (n > 1) {
            try self.recordErr(diags, error.MainArity, node.beg, node.end);
            return null;
        }
        return @as(?myc.AnyValue, try self.mainProc(io, wo, ro, n, value));
    }

    /// mainProc reapplies the entrypoint's In type to a def's Proc, converting
    /// Proc[Product[Ctx, In], Out] (a closure) or Proc[In, Out] (a proc) into
    /// the entrypoint's Proc[In, Out].
    fn mainProc(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, n: usize, proc_value: myc.AnyValue) !myc.AnyValue {
        inline for (0..MaxParams + 1) |k| {
            if (n == k) return try self.mainProcN(io, wo, ro, k, proc_value);
        }
        return error.TooManyParameters;
    }

    fn mainProcN(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, comptime n: usize, proc_value: myc.AnyValue) !myc.AnyValue {
        _ = .{ self, n };
        // Re-read the def's program (its data is the packed Proc value, i.e.
        // just the AnyProg) and re-post it under the entrypoint type,
        // preserving the def's declared return type.
        const loaded = try myc.load(myc.Proc(anyopaque, anyopaque), io, ro, .{ .cid = proc_value.ref.cid });
        var ht = try myc.dyn.ManType.init(io, std.heap.page_allocator, ro, proc_value._type);
        defer ht.deinit();
        const out_at = switch (ht.x) {
            .proc => |p| p.out,
            // Not a Proc descriptor (shouldn't happen: mainProc is only called
            // on PROC-typed values); fall back to the value's own type.
            else => proc_value._type,
        };
        const in_at = try mainInputAt(io, wo, ro, proc_value);
        return makeProcValue(io, wo, in_at, out_at, loaded.prog, proc_input_flag);
    }

    // constantInit wraps a non-Procc compile-time value in a Proc[In, Out]
    // (In empty) that returns it via a single DATA node.
    fn constantInit(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, value: myc.AnyValue) !myc.AnyValue {
        _ = zctx;
        const pb = try self.allocator.create(myc.ProgBuilder);
        defer self.allocator.destroy(pb);
        pb.* = myc.ProgBuilder.init(self.allocator);
        defer pb.deinit();
        const data_node = try pb.data();
        _ = data_node;
        const anyprog = try pb.flush(io, wo, value);
        const in_at = try anyTypeFor(io, wo, .{ .product = &.{} });
        return makeProcValue(io, wo, in_at, value._type, anyprog, proc_input_flag);
    }

    // resolveImports fetches each module referenced in an import directive and
    // dumps its symbols into the current file's scope, prefixed with the
    // package path.
    fn resolveImports(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, imports: *ImportMap, scope: *FileScope, children: []const ast_mod.AST) !void {
        for (children[1..]) |child| {
            const pkgpath = switch (child.parsed) {
                .String => |s| s,
                else => continue,
            };
            if (imports.contains(pkgpath)) continue;
            const mod = try (self.import_source.func)(self.import_source.data, io, wo, pkgpath);
            try imports.put(pkgpath, mod);
            try self.dumpModule(io, ro, scope, pkgpath, mod);
        }
    }

    // dumpModule unmarshals `mod`'s namespace and aliases every symbol into
    // `scope` as `{pkgname}.{symbol}` -> value, where `pkgname` is the last
    // path element of the package path. A type alias crosses the boundary as a
    // value whose dynamic type is an AnyType (see addDef), so it is dumped here
    // like any other symbol; resolveTypeSym unwraps it back into a type.
    fn dumpModule(self: *Self, io: std.Io, ro: stores.RO, scope: *FileScope, pkgpath: []const u8, mod: Module) !void {
        if (mod.ns.len == 0) return;
        const pkgname = if (std.mem.lastIndexOfScalar(u8, pkgpath, '/')) |i|
            pkgpath[i + 1 ..]
        else
            pkgpath;
        const entries = try zmyc.unmarshal([]NSEntry, self.allocator, io, ro, mod.ns);
        defer self.allocator.free(entries);
        for (entries) |e| {
            const orig = try zmyc.unmarshal([]u8, self.allocator, io, ro, e.key);
            defer self.allocator.free(orig);
            const full = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ pkgname, orig });
            defer self.allocator.free(full);
            try scope.put(full, e.value);
        }
    }

    // toAnyValue converts a definition's value node into a mycelium value. A
    // bare symbol is resolved as a reference (imported alias or a locally
    // defined value); a Lambda compiles to a Proc (bare, or wrapped in a
    // #proc/#closure directive that selects the shape); any other node is
    // treated as a structural literal.
    fn toAnyValue(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values_index: *const ValueIndex, builtins: *const ValueIndex, prims: *const PrimTable, macro_index: *const MacroIndex, scope: *const FileScope, node: ast_mod.AST, asts: *const AstIndex) anyerror!myc.AnyValue {
        if (try lambdaDirectiveValue(prims, node)) |dv| {
            return try self.compileLambda(zctx, io, wo, self.allocator, diags, dv.lambda, values_index, builtins, scope, prims, macro_index, asts, dv.kind, null);
        }
        return switch (node.parsed) {
            .Symbol => |s| blk: {
                if (scope.get(s)) |v| break :blk v;
                if (values_index.get(s)) |v| break :blk v;
                return error.UndefinedSymbol;
            },
            .Lambda => |lambda| try self.compileLambda(zctx, io, wo, self.allocator, diags, lambda, values_index, builtins, scope, prims, macro_index, asts, .auto, null),
            else => blk: {
                // An SExpr whose head is a defined macro is expanded one level
                // and the result encoded (recursing), so `(def X (Maybe B8))`
                // resolves the macro at compile time and drops it from output.
                if (node.parsed == .SExpr) {
                    if (try expandMacro(self.allocator, macro_index, node)) |expanded| {
                        defer freeAST(self.allocator, expanded);
                        break :blk try self.toAnyValue(zctx, io, wo, diags, values_index, builtins, prims, macro_index, scope, expanded, asts);
                    }
                }
                break :blk try self.encodeLiteral(zctx, io, wo, node);
            },
        };
    }

    // encodeLiteral structurally encodes an expression node as a mycelium
    // value: atoms become strings, and SExpr/Array/Product become lists. An
    // explicit error set is needed because encodeList is mutually recursive.
    fn encodeLiteral(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, node: ast_mod.AST) anyerror!myc.AnyValue {
        return switch (node.parsed) {
            .String => |s| zmyc.makeAnyValueCtx(zctx, []const u8, io, s),
            .Number => |s| zmyc.makeAnyValueCtx(zctx, []const u8, io, s),
            .Symbol => |s| zmyc.makeAnyValueCtx(zctx, []const u8, io, s),
            .SExpr => |children| try self.encodeList(zctx, io, wo, children),
            .Array => |children| try self.encodeList(zctx, io, wo, children),
            .Product => |children| try self.encodeList(zctx, io, wo, children),
            .Body => |children| try self.encodeList(zctx, io, wo, children),
            // A Table appears inside type expressions (e.g. `(Struct {x: B8})`);
            // as a value it has no runtime meaning, so it is encoded flat: the
            // pairs' keys and values as one list.
            .Table => |pairs| blk: {
                var items: std.ArrayList(myc.AnyValue) = .empty;
                defer items.deinit(self.allocator);
                for (pairs) |pair| {
                    try items.append(self.allocator, try self.encodeLiteral(zctx, io, wo, pair.left));
                    try items.append(self.allocator, try self.encodeLiteral(zctx, io, wo, pair.right));
                }
                break :blk zmyc.makeAnyValueCtx(zctx, []myc.AnyValue, io, items.items);
            },
            .Comment, .Newline => zmyc.makeAnyValueCtx(zctx, []const u8, io, ""),
            .CID => |cid| blk: {
                const c = std.mem.bytesToValue(stores.CID, cid.cid[0..]);
                break :blk zmyc.makeAnyValueCtx(zctx, myc.Ref(anyopaque), io, myc.Ref(anyopaque){ .cid = c });
            },
            else => error.UnsupportedExpr,
        };
    }

    fn encodeList(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, nodes: []const ast_mod.AST) anyerror!myc.AnyValue {
        var items: std.ArrayList(myc.AnyValue) = .empty;
        defer items.deinit(self.allocator);
        for (nodes) |n| try items.append(self.allocator, try self.encodeLiteral(zctx, io, wo, n));
        return zmyc.makeAnyValueCtx(zctx, []myc.AnyValue, io, items.items);
    }
};

const Pair = struct {
    name: []const u8,
    value: myc.AnyValue,
};

/// calleeLambda looks up a symbol's AST definition and returns the Lambda
/// node when the value is a bare Lambda, `(#proc Lambda)`, or
/// `(#closure Lambda)`. Returns null when the symbol is not defined,
/// defined as something else, or the SExpr head is not #proc/#closure.
fn calleeLambda(asts: *const AstIndex, head: []const u8) ?ast_mod.AST.Lambda {
    const def = asts.get(head) orelse return null;
    return switch (def.parsed) {
        .Lambda => |l| l,
        .SExpr => |children| blk: {
            if (children.len >= 2) {
                switch (children[1].parsed) {
                    .Lambda => |l| break :blk l,
                    else => break :blk null,
                }
            }
            break :blk null;
        },
        else => null,
    } orelse return null;
}

/// calleeParamTypes resolves the declared parameter types of a def'd
/// lambda. Returns null when the head is not a def'd lambda. The returned
/// slice is allocated from the page allocator (it outlives the gen).
fn calleeParamTypes(io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, asts: *const AstIndex, head: []const u8) ?[]const ?myc.dyn.Type {
    const lam = calleeLambda(asts, head) orelse return null;
    const params = lam[0].parsed.Table;
    const page = std.heap.page_allocator;
    const types = page.alloc(?myc.dyn.Type, params.len) catch return null;
    for (params, types) |pair, *t| {
        t.* = resolveType(page, io, wo, ro, file_scope, asts, pair.right) catch null;
    }
    return types;
}

fn lessThanPair(_: void, a: Pair, b: Pair) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// friendlyMsg maps a CompileError to a human-readable message for
/// diagnostics. Unknown errors fall back to their sender name.
fn friendlyMsg(e: anyerror) []const u8 {
    return switch (e) {
        error.CannotInfer => "could not figure out how to compile into the desired type",
        error.UnsupportedExpr => "unsupported expression",
        error.UnsupportedBody => "unsupported expression form",
        error.UndefinedSymbol => "undefined symbol",
        error.UnknownPrim => "no such primitive",
        error.UnknownDirective => "unknown directive",
        error.ExpectedDirective => "expected a directive",
        error.InvalidDirective => "invalid directive",
        error.DuplicateMain => "duplicate main directive",
        error.UndefinedMain => "main refers to an undefined symbol",
        error.DuplicateSymbol => "duplicate symbol",
        error.NestedFileName => "file names must be single path elements",
        error.UnsortedFileSlice => "package files must be sorted by name",
        error.MatchTypeMismatch => "match arm types differ",
        error.EmptyMatch => "match requires at least one arm",
        error.AddTypeMismatch => "add requires two equally-sized Array[Bit, n] arguments",
        error.AddWidthUnsupported => "add currently supports only Array[Bit, 32]",
        error.MacroArity => "macro called with the wrong number of arguments",
        error.ExpectedMacroParams => "macro parameters must be a tuple of symbols",
        error.CannotCloseOver => "variable cannot be closed over at compile time",
        error.ExpectedLambdaValue => "expected a lambda",
        error.StructExpectedTable => "a struct value must be a name-keyed table",
        error.StructArityMismatch => "struct literal must name every field exactly once",
        error.StructUnknownField => "struct literal names an undeclared field",
        error.StructDuplicateField => "struct literal names a field more than once",
        error.StructTooManyFields => "a struct can have at most 255 fields",
        error.UnionExpectedTable => "a tagged union value must be a name-keyed table",
        error.UnionNotSingleCase => "a tagged union literal must name exactly one case",
        error.UnionUnknownCase => "a tagged union literal names an undeclared case",
        error.UnionWidthUnknown => "tagged union cases must have statically-known widths",
        error.UnionTooManyCases => "a tagged union can have at most 255 cases",
        error.ListSetUnsupported => "lists support only access; slot assignment is array-only",
        error.ListExpectedArray => "list expects an array literal",
        error.NoFieldNames => "type has no field names",
        error.MainArity => "main accepts at most one parameter",
        error.NotAProc => "not a proc",
        error.ApplyArgTypeMismatch => "argument type does not match the proc's declared parameter type",
        else => @errorName(e),
    };
}

// buildNS marshals the compiled symbols into a marshallable NS, sorted by
// key. Each symbol key is posted to `wo`; values are already mycelium values.
fn buildNS(io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, values_index: *const ValueIndex) !NS {
    var pairs: std.ArrayList(Pair) = .empty;
    defer pairs.deinit(alloc);
    var it = values_index.iterator();
    while (it.next()) |kv| {
        try pairs.append(alloc, .{ .name = kv.key_ptr.*, .value = kv.value_ptr.* });
    }
    std.mem.sort(Pair, pairs.items, {}, lessThanPair);

    var entries: std.ArrayList(NSEntry) = .empty;
    defer entries.deinit(alloc);
    for (pairs.items) |p| {
        const key = try myc.String.init(io, wo, p.name);
        try entries.append(alloc, .{ .key = key, .value = p.value });
    }
    return zmyc.marshal([]NSEntry, io, wo, entries.items);
}

/// isSelfRef reports whether a node is the `self` symbol: a recursion's
/// apply target, which compiles to the SELF opcode.
fn isSelfRef(node: ast_mod.AST) bool {
    return switch (node.parsed) {
        .Symbol => |s| std.mem.eql(u8, s, "self"),
        else => false,
    };
}

/// isProcInput reports whether a compiled Proc value takes an In-only input
/// (no closure-context first parameter), as recorded by proc_input_flag.
fn isProcInput(v: myc.AnyValue) bool {
    return v._type.type2.code == .PROC and v._type.type2.data == proc_input_flag;
}

/// resolveHeadPrim returns the primitive an SExpr's head denotes, either by
/// being a `#prim` token or by resolving a Symbol through the preamble's prim
/// table. A primitive is only meaningful at the head of an SExpr; any other
/// position is rejected by the caller. Returns null when the head is not a
/// primitive (e.g. a plain symbol or a literal), so the caller can fall back
/// to function application, or when a `#name` head names an unknown primitive,
/// so the caller reports the semantic error.
fn resolveHeadPrim(prim_table: *const PrimTable, children: []const ast_mod.AST) ?Prim {
    if (children.len == 0) return null;
    return switch (children[0].parsed) {
        .Prim => |p| primFromName(p),
        .Symbol => |s| prim_table.get(s),
        else => null,
    };
}

fn isImport(nodes: []const ast_mod.AST) bool {
    if (nodes.len == 0) return false;
    return switch (nodes[0].parsed) {
        .Prim => |p| primFromName(p) == .import,
        .Symbol => |s| std.mem.eql(u8, s, "import"),
        else => false,
    };
}

/// macroDefn validates a `(#macro {params} body)` value and returns the
/// extracted definition. The head must already resolve to the macro
/// primitive. `#macro` requires exactly two arguments; the first must be a
/// tuple of symbols, the second is the (unexpanded) template body.
fn macroDefn(value: ast_mod.AST) anyerror!MacroDef {
    const children = value.parsed.SExpr;
    if (children.len != 3) return error.MacroArity;
    // The params tuple may parse as a Product (`{a, b, c}`) or, without
    // commas, a Body (`{elem}`); either way each element must be a symbol.
    const params = switch (children[1].parsed) {
        .Product => |p| p,
        .Body => |b| b,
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
fn expandMacro(alloc: std.mem.Allocator, macros: *const MacroIndex, node: ast_mod.AST) !?ast_mod.AST {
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
fn substitute(alloc: std.mem.Allocator, params: []const ast_mod.AST, args: []const ast_mod.AST, node: ast_mod.AST) anyerror!ast_mod.AST {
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
        .Product => |nodes| .{ .Product = try mapSlice(alloc, params, args, nodes) },
        .Array => |nodes| .{ .Array = try mapSlice(alloc, params, args, nodes) },
        .Body => |nodes| .{ .Body = try mapSlice(alloc, params, args, nodes) },
        .Lambda => |children| .{ .Lambda = try mapSlice(alloc, params, args, children) },
        .Table => |pairs| .{ .Table = try mapPairs(alloc, params, args, pairs) },
        else => node.parsed,
    };
    return .{ .beg = node.beg, .end = node.end, .parsed = parsed };
}

fn mapSlice(alloc: std.mem.Allocator, params: []const ast_mod.AST, args: []const ast_mod.AST, nodes: []const ast_mod.AST) anyerror![]ast_mod.AST {
    const out = try alloc.alloc(ast_mod.AST, nodes.len);
    for (nodes, 0..) |n, i| out[i] = try substitute(alloc, params, args, n);
    return out;
}

fn mapPairs(alloc: std.mem.Allocator, params: []const ast_mod.AST, args: []const ast_mod.AST, pairs: []const ast_mod.AST.Pair) anyerror![]ast_mod.AST.Pair {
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
fn freeAST(alloc: std.mem.Allocator, node: ast_mod.AST) void {
    switch (node.parsed) {
        .SExpr => |nodes| freeSlice(alloc, nodes),
        .Product => |nodes| freeSlice(alloc, nodes),
        .Array => |nodes| freeSlice(alloc, nodes),
        .Body => |nodes| freeSlice(alloc, nodes),
        .Lambda => |children| freeSlice(alloc, children),
        .Table => |pairs| {
            for (pairs) |p| {
                freeAST(alloc, p.left);
                freeAST(alloc, p.right);
            }
            alloc.free(pairs);
        },
        else => {},
    }
}

fn freeSlice(alloc: std.mem.Allocator, nodes: []const ast_mod.AST) void {
    for (nodes) |n| freeAST(alloc, n);
    alloc.free(nodes);
}
