const std = @import("std");
const ast_mod = @import("../ast.zig");
const Parser = @import("../parser.zig").Parser;
const myc = @import("mycelium");
const stores = @import("stores");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");
const errors = @import("errors.zig");
const sc = @import("scope.zig");
const codegen = @import("codegen.zig");
const myccanon = @import("myccanon");

pub const Symbol = sc.Symbol;
pub const CompileError = errors.CompileError;
pub const Diagnostic = errors.Diagnostic;
pub const Diagnostics = errors.Diagnostics;

/// preamble is the embedded preamble source every Compiler is seeded with.
pub const preamble = @embedFile("../preamble.sp");
const AstIndex = sc.AstIndex;
const ValueIndex = sc.ValueIndex;
const FileScope = sc.FileScope;
const MacroIndex = sc.MacroIndex;
const Prim = sc.Prim;
const primFromName = sc.primFromName;
const resolveHeadPrim = sc.resolveHeadPrim;
const isImport = sc.isImport;
const macroDefn = sc.macroDefn;
const expandMacro = sc.expandMacro;
const freeAST = sc.freeAST;
const resolveType = sc.resolveType;

const anyTypeFor = codegen.anyTypeFor;
const makeProcValue = codegen.makeProcValue;
const mainInputAt = codegen.mainInputAt;
const proc_input_flag = codegen.proc_input_flag;
const LambdaKind = codegen.LambdaKind;
const MaxParams = codegen.MaxParams;
const compileLambda = codegen.compileLambda;

const spore = @import("../root.zig");
const Module = spore.Module;
const SourceFile = spore.Module.SourceFile;
const NS = myccanon.NS;
pub const NSEntry = myccanon.NSEntry;

pub const File = struct {
    name: []const u8,
    contents: []const u8,
};

pub const FileSlice = []const File;

// ImportMap holds the Modules a single file imports from, keyed by package
// path. Imports only pollute the namespace of the file that declares them.
pub const ImportMap = std.StringHashMap(Module);

pub const ModuleImportFn = *const fn (data: *anyopaque, io: std.Io, wo: stores.WO, pkgpath: []const u8) anyerror!Module;

pub const ModuleImporter = struct {
    data: *anyopaque,
    func: ModuleImportFn,
};

/// Tests are exported in the module namespace as `test/<description>`: each
/// `(test ...)` directive registers its Proc under that name, so a runner
/// finds every test by scanning ns for the `test/` prefix.
/// Phase selects which half of a two-pass module compile a directive runs
/// in. The collect pass gathers every `def`'s name and AST (so cross-file
/// type and macro references resolve regardless of file order) and resolves
/// imports; the compile pass lowers each `def`'s value into the module
/// namespace.
const Phase = enum { collect, compile };

const CompileCtx = struct {
    _asts: std.ArrayListUnmanaged(ast_mod.AST) = .empty,
    _slices: std.ArrayListUnmanaged([]ast_mod.AST) = .empty,

    fn deinit(self: *CompileCtx, allocator: std.mem.Allocator) void {
        // The ASTs are owned by the parser's arena and are freed by
        // Parser.deinit; only the compiler-allocated slices are freed here.
        self._asts.deinit(allocator);
        for (self._slices.items) |slice| {
            allocator.free(slice);
        }
        self._slices.deinit(allocator);
    }
};

/// lambdaDirectiveValue recognizes a `(#proc <lambda>)` / `(#closure
/// <lambda>)` directive value: an SExpr whose head resolves to the matching
/// primitive and whose single argument is a Lambda. It returns null for any
/// other node, and ExpectedLambdaValue when the head matches but the
/// argument is not a Lambda.
fn lambdaDirectiveValue(node: ast_mod.AST) anyerror!?struct { kind: LambdaKind, lambda: ast_mod.AST.Lambda } {
    const children = switch (node.parsed) {
        .SExpr => |c| c,
        else => return null,
    };
    if (children.len != 2) return null;
    const p = resolveHeadPrim(children) orelse return null;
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

/// MainValue is an inline `(main <value>)` argument compiled during the
/// compile pass: the compiled value plus the declared parameter count when
/// the value is a lambda (0 for a constant, so the constant-init path
/// applies).
const MainValue = struct {
    value: myc.AnyValue,
    arity: usize,
};

/// lambdaValueOf returns the Lambda a definition's value denotes, either a
/// bare Lambda or one wrapped in a `(#proc ...)`/`(#closure ...)` directive.
/// A malformed directive yields null here; toAnyValue reports it.
fn lambdaValueOf(node: ast_mod.AST) ?ast_mod.AST.Lambda {
    if (node.parsed == .Lambda) return node.parsed.Lambda;
    const children = switch (node.parsed) {
        .SExpr => |c| c,
        else => return null,
    };
    if (children.len != 2) return null;
    switch (resolveHeadPrim(children) orelse return null) {
        ._proc, .closure => {},
        else => return null,
    }
    return switch (children[1].parsed) {
        .Lambda => |l| l,
        else => null,
    };
}

/// isScriptDirective reports whether a top-level node is a directive the
/// script compiler processes (its definitions feed later expressions) rather
/// than an expression to be evaluated. The directive set is the same one
/// runDirective recognizes.
fn isScriptDirective(node: ast_mod.AST) bool {
    const children = switch (node.parsed) {
        .SExpr => |c| c,
        else => return false,
    };
    const p = resolveHeadPrim(children) orelse return false;
    return switch (p) {
        .import, .main, ._test => true,
        else => false,
    };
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
            .parser = Parser.init(std.heap.ArenaAllocator.init(allocator)),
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
        var src_writer = wantfs.Writer.init(self.allocator, wo);
        defer src_writer.deinit();
        for (package) |file| {
            try src_writer.putFile(io, file.name, 0o100664, file.contents);
        }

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
        // An inline `(main <value>)` argument — typically a lambda —
        // compiled during the compile pass against the file's scope.
        var main_value: ?MainValue = null;
        // test_names accumulates the prefixed names of the module's
        // `(test ...)` directives, in declaration order. Each name also keys
        // the test's Proc in values_index, so buildNS emits it into the
        // module namespace and a runner can look it up by name.
        var test_names: std.ArrayList([]const u8) = .empty;
        defer test_names.deinit(self.allocator);

        // Parse the preamble once and keep its AST alive in `ctx` for the
        // whole compile, so preamble macros (whose definitions reference the
        // preamble's AST nodes directly) stay valid.
        var preamble_diags = Diagnostics.init(std.heap.ArenaAllocator.init(self.allocator));
        defer preamble_diags.deinit();
        const preamble_ast = try self.parser.parseStr(self.preamble, &preamble_diags);
        try ctx._asts.append(self.allocator, preamble_ast);
        const preamble_nodes = preamble_ast.parsed.Body;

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

        // Parse every file first, keeping each file's AST, import map, and
        // scope alive across both passes. The collect pass gathers def names
        // and resolves imports; the compile pass lowers def values. Splitting
        // the passes lets a file reference a type or macro defined in a later
        // file of the same module.
        var file_scopes: std.ArrayList(FileScope) = .empty;
        defer {
            for (file_scopes.items) |*s| s.deinit();
            file_scopes.deinit(self.allocator);
        }
        var file_imports: std.ArrayList(ImportMap) = .empty;
        defer {
            for (file_imports.items) |*m| m.deinit();
            file_imports.deinit(self.allocator);
        }

        for (package) |file| {
            // Parse errors are recovered and collected into `diags`; the
            // (partial) AST is still compiled so later definitions survive.
            const ast = try self.parser.parseStr(file.contents, diags);
            try ctx._asts.append(self.allocator, ast);

            // Each file has its own import namespace, plus a scope holding the
            // aliases dumped into it (e.g. `bits.B8` -> bits module's B8).
            const imports: ImportMap = .init(self.allocator);
            const scope = FileScope.init(self.allocator);
            try file_imports.append(self.allocator, imports);
            try file_scopes.append(self.allocator, scope);
        }

        // Pass 1 (collect): gather every def's name/AST and resolve imports,
        // so cross-file references resolve regardless of file order.
        for (ctx._asts.items[1..], 0..) |ast, i| {
            for (ast.parsed.Body) |elem| switch (elem) {
                .single => |node| try self.applyDirective(io, wo, ro, &zctx, diags, &file_imports.items[i], &file_scopes.items[i], &ast_index, &values_index, &def_arity, &builtins, &macro_index, &main_node, &main_value, &test_names, .collect, node.*),
                .assign => |a| self.applyAssign(io, wo, &zctx, diags, &file_scopes.items[i], &ast_index, &values_index, &def_arity, &builtins, &macro_index, .collect, a) catch |e| try errors.recordErr(diags, e, a.value.beg, a.value.end),
            };
        }

        // Pass 2 (compile): lower each def's value into the module namespace.
        for (ctx._asts.items[1..], 0..) |ast, i| {
            for (ast.parsed.Body) |elem| switch (elem) {
                .single => |node| try self.applyDirective(io, wo, ro, &zctx, diags, &file_imports.items[i], &file_scopes.items[i], &ast_index, &values_index, &def_arity, &builtins, &macro_index, &main_node, &main_value, &test_names, .compile, node.*),
                .assign => |a| self.applyAssign(io, wo, &zctx, diags, &file_scopes.items[i], &ast_index, &values_index, &def_arity, &builtins, &macro_index, .compile, a) catch |e| try errors.recordErr(diags, e, a.value.beg, a.value.end),
            };
        }

        // The entrypoint is resolved to a Proc (or constant wrapped in one)
        // and stored in the namespace under the empty key "", from where
        // Module.main loads it.
        const main_av = try self.resolveMain(&zctx, io, wo, ro, diags, &values_index, &def_arity, main_node, main_value);

        // files records the compiled package's source files in the module,
        // marshalled into the store so the Module stays non-owning. The
        // names are only borrowed for the duration of the marshal.
        var src_files: std.ArrayList(SourceFile) = .empty;
        defer src_files.deinit(self.allocator);
        for (package) |file| {
            try src_files.append(self.allocator, .{ .name = file.name });
        }

        const module = Module{
            .ns = try buildNS(io, wo, self.allocator, &values_index, main_av),
            .files = try zmyc.marshal([]SourceFile, io, wo, src_files.items),
        };
        // The test names are owned by test_names (values_index borrows them as
        // keys, but frees only the key array, not the strings).
        for (test_names.items) |name| self.allocator.free(name);
        return module;
    }

    /// applyDirective runs a single top-level directive. A failed directive is
    /// recorded in `diags` and does not abort the compile, so the rest of the
    /// file still compiles; only fatal errors (OOM) propagate.
    fn applyDirective(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, zctx: *zmyc.Ctx, diags: *Diagnostics, imports: *ImportMap, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, def_arity: *std.StringHashMap(usize), builtins: *ValueIndex, macro_index: *MacroIndex, main_node: *?ast_mod.AST, main_value: *?MainValue, test_names: *std.ArrayList([]const u8), phase: Phase, node: ast_mod.AST) !void {
        self.runDirective(io, wo, ro, zctx, diags, imports, scope, ast_index, values_index, def_arity, builtins, macro_index, main_node, main_value, test_names, phase, node) catch |e| {
            try errors.recordErr(diags, e, node.beg, node.end);
        };
    }

    /// applyAssign runs a top-level assignment statement, which defines the
    /// label in the module namespace. A failure is recorded in `diags` at the
    /// value's range (an Assign carries no source range of its own).
    fn applyAssign(self: *Self, io: std.Io, wo: stores.WO, zctx: *zmyc.Ctx, diags: *Diagnostics, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, def_arity: *std.StringHashMap(usize), builtins: *const ValueIndex, macro_index: *MacroIndex, phase: Phase, assign: ast_mod.AST.Assign) !void {
        switch (phase) {
            .collect => try self.collectDefName(self.allocator, ast_index, def_arity, macro_index, assign.label, assign.value),
            .compile => try self.compileDefName(zctx, io, wo, self.allocator, diags, ast_index, values_index, builtins, macro_index, scope, assign.label, assign.value),
        }
    }

    fn runDirective(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, zctx: *zmyc.Ctx, diags: *Diagnostics, imports: *ImportMap, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, def_arity: *std.StringHashMap(usize), builtins: *ValueIndex, macro_index: *MacroIndex, main_node: *?ast_mod.AST, main_value: *?MainValue, test_names: *std.ArrayList([]const u8), phase: Phase, node: ast_mod.AST) anyerror!void {
        // Definitions are top-level assignments, not directives; def_arity is
        // threaded only for the assignment path.
        _ = def_arity;
        switch (node.parsed) {
            .Newline, .Comment => return,
            .SExpr => |children| {
                // A directive is a primitive at the head of an SExpr; any
                // other head is not a directive.
                const prim = resolveHeadPrim(children) orelse {
                    // A `#name` head that resolves to no primitive names an
                    // unknown primitive: a semantic error, not a directive
                    // error. Any other unrecognized head is not a directive.
                    // The compile pass only lowers defs; these errors were
                    // already reported in the collect pass.
                    if (phase == .compile) return;
                    if (children.len > 0 and children[0].parsed == .Prim) return error.UnknownPrim;
                    return error.UnknownDirective;
                };
                switch (prim) {
                    .import => {
                        if (phase != .collect) return;
                        try self.resolveImports(io, wo, ro, imports, scope, children);
                    },
                    .main => switch (phase) {
                        .collect => {
                            if (children.len != 2) return error.InvalidDirective;
                            if (main_node.* != null or main_value.* != null) return error.DuplicateMain;
                            main_node.* = children[1];
                        },
                        .compile => {
                            // A symbol argument defers to resolveMain (the
                            // collected node is resolved against the fully
                            // compiled values at the end). Any other value
                            // form — typically an inline lambda — compiles
                            // here, against this file's scope, exactly like
                            // a def's value is.
                            if (children[1].parsed == .Symbol or children[1].parsed == .QSymbol) return;
                            var arity: usize = 0;
                            if (lambdaValueOf(children[1])) |lam| arity = lam[0].parsed.Table.rows.len;
                            if (arity > 1) return error.MainArity;
                            const v = try self.toAnyValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, children[1], ast_index);
                            main_value.* = .{ .value = v, .arity = arity };
                        },
                    },
                    ._test => {
                        if (phase != .compile) return;
                        try self.addTest(zctx, io, wo, diags, values_index, builtins, macro_index, scope, ast_index, test_names, children);
                    },
                    else => {
                        if (phase == .compile) return;
                        return error.UnknownDirective;
                    },
                }
            },
            else => {
                if (phase == .compile) return;
                return error.ExpectedDirective;
            },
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
            var diags = Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
            defer diags.deinit();
            const ast = try self.parser.parseStr(file.contents, &diags);

            for (ast.parsed.Body) |elem| {
                const node = switch (elem) {
                    .single => |n| n.*,
                    .assign => continue,
                };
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

    /// compileScript compiles a single file as a script. Unlike compile, it
    /// does not build a Module: directives (`import`, `def`/`const`, `main`,
    /// `test`) are processed so their definitions are available, and the last
    /// top-level expression is compiled into a zero-input program and returned
    /// as a `myc.Lazy(MT)` value, where `MT` is the mycelium (marshaled) type of
    /// `T`. `MT` is also the expected type the expression is compiled against,
    /// so context-typed literals infer their type. Any non-directive expression
    /// form is accepted (an SExpr, array, table, string, number, ...); Newline
    /// and Comment nodes do not count. Earlier non-directive expressions are
    /// ignored. Diagnostics are recorded in `diags`; a failed script returns
    /// error.CompileFailed.
    pub fn compileScript(self: *Self, comptime T: type, io: std.Io, wo: stores.WO, ro: stores.RO, file: File, diags: *Diagnostics) !myc.AnyValue {
        self.ro = ro;
        if (std.mem.indexOfScalar(u8, file.name, '/') != null) {
            return error.NestedFileName;
        }

        var ast_index: AstIndex = .{};
        defer ast_index.deinit(self.allocator);
        var values_index: ValueIndex = .{};
        defer values_index.deinit(self.allocator);
        var builtins: ValueIndex = .{};
        defer builtins.deinit(self.allocator);
        var ctx: CompileCtx = .{};
        defer ctx.deinit(self.allocator);
        var def_arity: std.StringHashMap(usize) = .init(self.allocator);
        defer {
            var it = def_arity.keyIterator();
            while (it.next()) |key| self.allocator.free(key.*);
            def_arity.deinit();
        }
        var main_node: ?ast_mod.AST = null;
        var main_value: ?MainValue = null;
        var test_names: std.ArrayList([]const u8) = .empty;
        defer {
            for (test_names.items) |name| self.allocator.free(name);
            test_names.deinit(self.allocator);
        }

        var preamble_diags = Diagnostics.init(std.heap.ArenaAllocator.init(self.allocator));
        defer preamble_diags.deinit();
        const preamble_ast = try self.parser.parseStr(self.preamble, &preamble_diags);
        try ctx._asts.append(self.allocator, preamble_ast);
        const preamble_nodes = preamble_ast.parsed.Body;

        var macro_index = try self.collectPreambleMacros(self.allocator, preamble_nodes);
        defer macro_index.deinit();

        var zctx = zmyc.Ctx.init(self.allocator, wo);
        defer zctx.deinit();

        const ast = try self.parser.parseStr(file.contents, diags);
        try ctx._asts.append(self.allocator, ast);

        var imports: ImportMap = .init(self.allocator);
        defer imports.deinit();
        var scope = FileScope.init(self.allocator);
        defer scope.deinit();

        // Directive-only collect and compile passes: defs/imports are lowered
        // into the values index and file scope, exactly like a module, but
        // ordinary expressions are skipped. A top-level assignment is a def.
        for (ast.parsed.Body) |elem| switch (elem) {
            .single => |node| if (isScriptDirective(node.*)) try self.applyDirective(io, wo, ro, &zctx, diags, &imports, &scope, &ast_index, &values_index, &def_arity, &builtins, &macro_index, &main_node, &main_value, &test_names, .collect, node.*),
            .assign => |a| self.applyAssign(io, wo, &zctx, diags, &scope, &ast_index, &values_index, &def_arity, &builtins, &macro_index, .collect, a) catch |e| try errors.recordErr(diags, e, a.value.beg, a.value.end),
        };
        for (ast.parsed.Body) |elem| switch (elem) {
            .single => |node| if (isScriptDirective(node.*)) try self.applyDirective(io, wo, ro, &zctx, diags, &imports, &scope, &ast_index, &values_index, &def_arity, &builtins, &macro_index, &main_node, &main_value, &test_names, .compile, node.*),
            .assign => |a| self.applyAssign(io, wo, &zctx, diags, &scope, &ast_index, &values_index, &def_arity, &builtins, &macro_index, .compile, a) catch |e| try errors.recordErr(diags, e, a.value.beg, a.value.end),
        };

        // The script's result is the last single expression: scanning from the
        // end, assignments and directives are skipped, but trailing comments
        // and whitespace are disallowed.
        var last_expr: ?ast_mod.AST = null;
        var i: usize = ast.parsed.Body.len;
        while (i > 0) {
            i -= 1;
            switch (ast.parsed.Body[i]) {
                .assign => continue,
                .single => |node| {
                    switch (node.parsed) {
                        .Newline, .Comment => {
                            try diags.append("script must end with an expression", node.beg, node.end);
                            return error.CompileFailed;
                        },
                        else => {},
                    }
                    if (isScriptDirective(node.*)) continue;
                    last_expr = node.*;
                    break;
                },
            }
        }
        const expr = last_expr orelse {
            try diags.append("script must end with an expression", 0, 0);
            return error.CompileFailed;
        };

        const lazy_av = codegen.compileScriptProgram(T, ro, &zctx, io, wo, self.allocator, diags, expr, &values_index, &builtins, &scope, &macro_index, &ast_index) catch |e| {
            if (diags.count() > 0) return error.CompileFailed;
            return e;
        };
        if (diags.count() > 0) return error.CompileFailed;
        return lazy_av;
    }

    /// collectPreambleMacros records every `X = (#macro ...)` assignment of
    /// the preamble as X -> define, so preamble macros (e.g. the `Maybe` type
    /// constructor) are available globally before any package file is
    /// compiled. `body` is the preamble's top-level Body. The returned
    /// definitions reference the preamble AST directly, so the preamble AST
    /// must outlive the returned table. The map's keys are slices into the
    /// embedded pretext and are not owned.
    fn collectPreambleMacros(self: *Self, alloc: std.mem.Allocator, body: ast_mod.AST.Body) !MacroIndex {
        _ = self;
        var table: MacroIndex = .init(alloc);

        for (body) |elem| {
            const assign = switch (elem) {
                .assign => |a| a,
                .single => continue,
            };
            // Only `(#macro ...)` values are macro definitions.
            const is_macro = switch (assign.value.parsed) {
                .SExpr => |c| c.len > 0 and switch (c[0].parsed) {
                    .Prim => |p| primFromName(p) == .macro,
                    else => false,
                },
                else => false,
            };
            if (!is_macro) continue;
            try table.put(assign.label, try macroDefn(assign.value));
        }
        return table;
    }

    /// collectDefName gathers one definition (from a top-level assignment) in
    /// the collect pass.
    fn collectDefName(self: *Self, alloc: std.mem.Allocator, ast_index: *AstIndex, def_arity: *std.StringHashMap(usize), macro_index: *MacroIndex, name: []const u8, value: ast_mod.AST) anyerror!void {
        _ = self;
        if (ast_index.contains(name)) {
            return error.DuplicateSymbol;
        }
        try ast_index.put(alloc, name, value);

        // A value whose SExpr head resolves to `#macro` defines a compile-time
        // macro: it is validated, stored in the macro table, and dropped from
        // the runtime namespace (a macro has no runtime representation).
        const is_macro = switch (value.parsed) {
            .SExpr => |c| blk: {
                const p = resolveHeadPrim(c) orelse break :blk false;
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
        if (lambdaValueOf(value)) |lam| {
            const n = lam[0].parsed.Table.rows.len;
            const key = try alloc.dupe(u8, name);
            errdefer alloc.free(key);
            try def_arity.put(key, n);
        }
    }

    /// compileDefName lowers one definition (from a top-level assignment) into
    /// the module namespace.
    fn compileDefName(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, diags: *Diagnostics, ast_index: *AstIndex, values_index: *ValueIndex, builtins: *const ValueIndex, macro_index: *MacroIndex, scope: *const FileScope, name: []const u8, value: ast_mod.AST) anyerror!void {
        // A macro has no runtime representation; it was collected in the
        // first pass and is skipped here.
        const is_macro = switch (value.parsed) {
            .SExpr => |c| blk: {
                const p = resolveHeadPrim(c) orelse break :blk false;
                break :blk p == .macro;
            },
            else => false,
        };
        if (is_macro) return;

        const any_val = if (resolveType(std.heap.page_allocator, io, wo, self.ro, scope, ast_index, value)) |ty| blk: {
            // A type alias: export the symbol as a value whose dynamic type is an
            // AnyType wrapping the resolved descriptor, so a package that imports
            // this one can reference `{pkg}.{name}` in a type position (see
            // resolveTypeSym). The descriptor is resolved from the page allocator:
            // only the posted descriptor kept inside the value survives.
            const at = try anyTypeFor(io, wo, ty);
            break :blk try zmyc.makeAnyValueCtx(zctx, myc.AnyType, io, at);
        } else |_| try self.toAnyValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, value, ast_index);
        try values_index.put(alloc, name, any_val);
    }
    /// addTest registers a `(test ...)` directive. The directive takes exactly
    /// two arguments: a compile-time String description and a test body that
    /// evaluates to a Proc (its precise Proc[testing.T, Unit] shape is
    /// validated by the runner, not the compiler). The body's Proc is entered
    /// into the module namespace under the prefixed name `test/<description>`.
    /// The name is tracked in `test_names` so the (owned) key can be freed once
    /// the namespace is marshalled.
    fn addTest(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values: *ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, scope: *const FileScope, asts: *const AstIndex, test_names: *std.ArrayList([]const u8), nodes: []const ast_mod.AST) anyerror!void {
        if (nodes.len != 3) return error.TestArity;

        // The description must resolve to a compile-time String.
        const desc = try self.resolveConstString(zctx, io, wo, diags, values, builtins, macro_index, scope, asts, nodes[1]) orelse return error.TestDescNotConst;
        defer self.allocator.free(desc);

        // The body must evaluate to a Proc. The compile result already runs the
        // full body codegen, so diagnostics (e.g. a bad body) surface here.
        const proc_value = try self.toAnyValue(zctx, io, wo, diags, values, builtins, macro_index, scope, nodes[2], asts);
        if (proc_value._type.type2.code != .PROC) return error.TestProcMismatch;

        // Register the test Proc in the namespace under "test/<description>" so
        // a runner can look it up by name, then record the prefixed name.
        const name = try std.fmt.allocPrint(self.allocator, "test/{s}", .{desc});
        if (values.contains(name) or asts.contains(name)) {
            self.allocator.free(name);
            return error.DuplicateTest;
        }
        errdefer self.allocator.free(name);
        try values.put(self.allocator, name, proc_value);
        try test_names.append(self.allocator, name);
    }

    /// resolveConstString evaluates an expression node to a compile-time String,
    /// returning its (owned) bytes, or null when the expression is not resolvable
    /// to a String at compile time.
    fn resolveConstString(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values: *const ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, scope: *const FileScope, asts: *const AstIndex, node: ast_mod.AST) anyerror!?[]const u8 {
        const value = self.toAnyValue(zctx, io, wo, diags, values, builtins, macro_index, scope, node, asts) catch return null;
        return zmyc.unwrapAnyValue([]const u8, io, self.allocator, self.ro, value) catch null;
    }

    /// resolveMain resolves the `(main ...)` argument (if any) and turns it
    /// into the module's entrypoint Proc. Main is a function of exactly one
    /// argument whose input is that argument's type as provided — NOT wrapped
    /// in a.Tuple — because mvm.apply hands the marshalled namespace (e.g.
    /// `build.Ctx`) to main as its whole input. A lambda declaring more than
    /// one parameter is a compile error (MainArity). A closure-shaped Proc is
    ///.Tuple[Ctx, In]; promoting one to main "converts it back" to a
    /// Proc[In, Out] by stripping the context. A proc-shaped Proc's input is
    /// already In-only and is reused. Any other compile-time value is wrapped
    /// in a Proc[In, Out] whose single DATA node returns it.
    fn resolveMain(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, ro: stores.RO, diags: *Diagnostics, values_index: *const ValueIndex, def_arity: *const std.StringHashMap(usize), main_node: ?ast_mod.AST, main_value: ?MainValue) anyerror!?myc.AnyValue {
        if (main_value) |mv| {
            if (mv.arity > 1) {
                try errors.recordErr(diags, error.MainArity, 0, 0);
                return null;
            }
            if (mv.value._type.type2.code != .PROC) {
                return try self.constantInit(zctx, io, wo, mv.value);
            }
            return @as(?myc.AnyValue, try self.mainProc(io, wo, ro, mv.arity, mv.value));
        }
        const node = main_node orelse return null;
        // A main argument that is a symbol (possibly qualified, `ns.foo`)
        // defers to the compiled values index; any other node is an inline
        // value compiled in the compile pass.
        switch (node.parsed) {
            .Symbol, .QSymbol => {},
            else => return null,
        }
        var name_buf: [ast_mod.AST.symbol_name_buf_len]u8 = undefined;
        const name = node.symbolName(&name_buf) orelse return null;
        const value = values_index.get(name) orelse {
            try errors.recordErr(diags, error.UndefinedMain, node.beg, node.end);
            return null;
        };

        if (value._type.type2.code != .PROC) {
            return try self.constantInit(zctx, io, wo, value);
        }
        // Already a Proc: promote it to main by re-typing as Proc[In, Out].
        // The arity tells us the shape of In; a lambda may declare zero or one
        // parameter only.
        const n = def_arity.get(name) orelse {
            try errors.recordErr(diags, error.WrongMainType, node.beg, node.end);
            return null;
        };
        if (n > 1) {
            try errors.recordErr(diags, error.MainArity, node.beg, node.end);
            return null;
        }
        return @as(?myc.AnyValue, try self.mainProc(io, wo, ro, n, value));
    }

    /// mainProc reapplies the entrypoint's In type to a def's Proc, converting
    /// Proc.Tuple[Ctx, In], Out] (a closure) or Proc[In, Out] (a proc) into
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
        var ht = try myc.ManagedType.init(io, std.heap.page_allocator, ro, proc_value._type);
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
            // The empty key carries the module's main entrypoint, which is
            // not a symbol importable under the package prefix.
            if (orig.len == 0) continue;
            const full = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ pkgname, orig });
            defer self.allocator.free(full);
            try scope.put(full, e.value);
        }
    }

    // toAnyValue converts a definition's value node into a mycelium value. A
    // bare symbol is resolved as a reference (imported alias, a locally
    // defined value, or a builtin); a Lambda compiles to a Proc (bare, or
    // wrapped in a #proc/#closure directive that selects the shape); any
    // other node is treated as a structural literal.
    fn toAnyValue(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values_index: *const ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, scope: *const FileScope, node: ast_mod.AST, asts: *const AstIndex) anyerror!myc.AnyValue {
        if (try lambdaDirectiveValue(node)) |dv| {
            return try codegen.compileLambda(self.ro, zctx, io, wo, self.allocator, diags, dv.lambda, values_index, builtins, scope, macro_index, asts, dv.kind, null);
        }
        // A bare or qualified symbol is a reference: an imported alias, a
        // locally defined value, or a builtin.
        if (node.parsed == .Symbol or node.parsed == .QSymbol) {
            var buf: [ast_mod.AST.symbol_name_buf_len]u8 = undefined;
            const s = node.symbolName(&buf) orelse return error.UndefinedSymbol;
            if (scope.get(s)) |v| return v;
            if (values_index.get(s)) |v| return v;
            if (builtins.get(s)) |v| return v;
            return error.UndefinedSymbol;
        }
        return switch (node.parsed) {
            .Symbol => |s| blk: {
                if (scope.get(s)) |v| break :blk v;
                if (values_index.get(s)) |v| break :blk v;
                if (builtins.get(s)) |v| break :blk v;
                return error.UndefinedSymbol;
            },
            .Lambda => |lambda| try codegen.compileLambda(self.ro, zctx, io, wo, self.allocator, diags, lambda, values_index, builtins, scope, macro_index, asts, .auto, null),
            else => blk: {
                // An SExpr whose head is a defined macro is expanded one level
                // and the result encoded (recursing), so `(def X (Maybe B8))`
                // resolves the macro at compile time and drops it from output.
                if (node.parsed == .SExpr) {
                    if (try expandMacro(self.allocator, macro_index, node)) |expanded| {
                        defer freeAST(self.allocator, expanded);
                        break :blk try self.toAnyValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, expanded, asts);
                    }
                    // A `(#typed T v)` value materializes the constant `v`
                    // carrying T's descriptor, so an assignment like
                    // `hash = (#typed B256 @...)` exports a properly typed
                    // constant (usable in task tables).
                    const c = node.parsed.SExpr;
                    if (c.len == 3 and c[0].parsed == .Prim and primFromName(c[0].parsed.Prim) == .typed) {
                        break :blk try self.typedConst(zctx, io, wo, scope, asts, c[1], c[2]);
                    }
                }
                break :blk try self.encodeLiteral(zctx, io, wo, node);
            },
        };
    }

    // typedConst materializes a `(#typed T v)` constant: T resolves to a
    // static type and v is a literal whose natural encoding is re-tagged
    // (or rebuilt) with T's descriptor. Supported literal forms: a String
    // (any string type), a CID (a B256 hash: the 256 bits are the cid's
    // bytes), and an Array of Strings (a List[String]).
    fn typedConst(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, scope: *const FileScope, asts: *const AstIndex, ty_node: ast_mod.AST, v_node: ast_mod.AST) anyerror!myc.AnyValue {
        const ty = try resolveType(std.heap.page_allocator, io, wo, self.ro, scope, asts, ty_node);
        switch (v_node.parsed) {
            .String => {
                // The natural String value's descriptor is the string type;
                // the annotation is already carried by the value itself.
                return self.encodeLiteral(zctx, io, wo, v_node);
            },
            .CID => |cid| {
                // A 256-bit constant: the value's blob is the cid's bytes.
                const c = std.mem.bytesToValue(stores.CID, cid.cid[0..]);
                const blob_cid = try wo.post(io, std.mem.asBytes(&c));
                const at = try anyTypeFor(io, wo, ty);
                return myc.AnyValue{ .ref = .{ .cid = blob_cid }, ._type = at };
            },
            .Array => |items| {
                // A list of strings, e.g. the mirrors' url table.
                if (ty != .list) return error.UnsupportedConst;
                var strs: std.ArrayList(myc.String) = .empty;
                defer strs.deinit(self.allocator);
                for (items) |item| {
                    if (item.parsed != .String) return error.UnsupportedConst;
                    try strs.append(self.allocator, try myc.String.init(io, wo, item.parsed.String));
                }
                return myc.AnyValue.init(myc.List(myc.String), io, wo, try myc.List(myc.String).init(io, wo, strs.items));
            },
            else => return error.UnsupportedConst,
        }
    }

    // encodeLiteral structurally encodes an expression node as a mycelium
    // value: atoms become strings, and SExpr/Array.Tuple become lists. An
    // explicit error set is needed because encodeList is mutually recursive.
    fn encodeLiteral(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, node: ast_mod.AST) anyerror!myc.AnyValue {
        return switch (node.parsed) {
            .String => |s| zmyc.makeAnyValueCtx(zctx, []const u8, io, s),
            .Number => |s| zmyc.makeAnyValueCtx(zctx, []const u8, io, s),
            .Symbol => |s| zmyc.makeAnyValueCtx(zctx, []const u8, io, s),
            // A qualified symbol encodes as its joined `qual.sym` name.
            .QSymbol => blk: {
                var buf: [ast_mod.AST.symbol_name_buf_len]u8 = undefined;
                const s = node.symbolName(&buf) orelse return error.UnsupportedExpr;
                break :blk zmyc.makeAnyValueCtx(zctx, []const u8, io, s);
            },
            // A `#prim` token encodes as its name, like a symbol atom.
            .Prim => |p| zmyc.makeAnyValueCtx(zctx, []const u8, io, p),
            .SExpr => |children| try self.encodeList(zctx, io, wo, children),
            .Array => |children| try self.encodeList(zctx, io, wo, children),
            .Tuple => |children| try self.encodeList(zctx, io, wo, children),
            // A Table appears inside type expressions (e.g. `(Struct {x: B8})`);
            // as a value it has no runtime meaning, so it is encoded flat: the
            // pairs' keys and values as one list.
            .Table => |table| blk: {
                var items: std.ArrayList(myc.AnyValue) = .empty;
                defer items.deinit(self.allocator);
                for (table.rows) |pair| {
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

fn lessThanPair(_: void, a: Pair, b: Pair) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

// buildNS marshals the compiled symbols into a marshallable NS, sorted by
// key. Each symbol key is posted to `wo`; values are already mycelium values.
// The resolved main, if any, is stored under the empty key "" so Module.main
// can load the entrypoint from the namespace.
fn buildNS(io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, values_index: *const ValueIndex, main_av: ?myc.AnyValue) !NS {
    var pairs: std.ArrayList(Pair) = .empty;
    defer pairs.deinit(alloc);
    if (main_av) |mv| {
        try pairs.append(alloc, .{ .name = "", .value = mv });
    }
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
