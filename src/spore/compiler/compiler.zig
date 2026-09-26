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
const importPath = sc.importPath;
const macroDefn = sc.macroDefn;
const expandMacro = sc.expandMacro;
const freeAST = sc.freeAST;
const resolveType = sc.resolveType;
const classifyLabel = sc.classifyLabel;

const anyTypeFor = codegen.anyTypeFor;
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

/// ImportMap is the string-keyed map of already-compiled modules a compile
/// resolves its imports against. Keys are package paths exactly as spelled in
/// the importing source; the Builder populates it (using scanImports to find
/// the required keys), and a missing entry is error.ImportNotFound.
pub const ImportMap = std.StringHashMap(Module);

/// Tests are exported in the module namespace as `test/<description>`: each
/// `(test ...)` directive registers its Proc under that name, so a runner
/// finds every test by scanning ns for the `test/` prefix.
/// Phase selects which half of a two-pass module compile a directive runs
/// in. The collect pass gathers every `def`'s name and AST (so cross-file
/// type and macro references resolve regardless of file order) and resolves
/// import bindings; the compile pass lowers each `def`'s value into the module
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

/// isDirective reports whether a top-level node is a directive the compiler
/// processes (tests) rather than an expression. A real import is a file-scope
/// assignment whose value is `(#import "path")`; the bare `(#import ...)`
/// directive form is still recognized here so it is rejected as an unknown
/// directive instead of being silently compiled as a data value or main.
/// Non-directive expressions are candidates for a script's result or a
/// module's main.
fn isDirective(node: ast_mod.AST) bool {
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

/// importChildren returns the child nodes of `value` when it is an import
/// expression `(#import ...)`, or null otherwise. An import is now the value
/// of a file-scope assignment (`sym = (#import "path")`).
fn importChildren(value: ast_mod.AST) ?[]const ast_mod.AST {
    const children = switch (value.parsed) {
        .SExpr => |c| c,
        else => return null,
    };
    if (!isImport(children)) return null;
    return children;
}

/// scriptResultNode returns the AST of a script's result: the last top-level
/// single expression. Scanning from the end, assignments and directives are
/// skipped, but trailing comments and whitespace are disallowed. A script with
/// no result records a diagnostic and returns error.CompileFailed.
fn scriptResultNode(ast: ast_mod.AST, diags: *Diagnostics) !ast_mod.AST {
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
                if (isDirective(node.*)) continue;
                last_expr = node.*;
                break;
            },
        }
    }
    return last_expr orelse {
        try diags.append("script must end with an expression", 0, 0);
        return error.CompileFailed;
    };
}

pub const Compiler = struct {
    const Self = @This();
    allocator: std.mem.Allocator,
    parser: Parser,
    preamble: []const u8,
    /// imports maps raw import paths to the modules already compiled for them.
    /// The map (and its backing storage) is owned by the caller and must
    /// outlive the Compiler.
    imports: ImportMap,
    /// ro is the current compilation's read side of the store; Gen uses it
    /// to size craft exemplars. Set at the start of compile/compileSnippet.
    ro: stores.RO = undefined,
    /// analyzer is the compilation's program-analysis cache: every emitted
    /// program is validated through it, so a program compiled more than once
    /// (e.g. an imported module) is analyzed only once.
    analyzer: myc.Analyzer,

    pub fn init(allocator: std.mem.Allocator, preamble_text: []const u8, imports: ImportMap) Self {
        return .{
            .allocator = allocator,
            .parser = Parser.init(std.heap.ArenaAllocator.init(allocator)),
            .preamble = preamble_text,
            .imports = imports,
            .analyzer = myc.Analyzer.init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        self.parser.deinit();
        self.analyzer.deinit();
    }

    // Compile parses the package files and produces a marshallable Module
    // whose NS maps each symbol to its value. Module data is written to `wo`
    // and temporary state uses the Compiler's allocator. Errors are collected
    // into `diags`; a failed definition or directive is recorded and the rest
    // of the module still compiles.
    pub fn compile(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, package: FileSlice, diags: *Diagnostics) !Module {
        return self.compileMode(.module, io, wo, ro, package, diags);
    }

    // compileScriptModule compiles a single script (given as raw bytes) into a
    // Module whose `""` entry is the compiled value of the script's last
    // top-level expression. Unlike compileScript (which evaluates the last
    // expression into a Lazy), the expression is compiled as a value: a
    // trailing lambda therefore becomes the module's main Proc, which spore.run
    // executes with the build-context namespace.
    pub fn compileScriptModule(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, script: []const u8, diags: *Diagnostics) !Module {
        const pkg = [_]File{.{ .name = "", .contents = script }};
        return self.compileMode(.script, io, wo, ro, pkg[0..], diags);
    }

    // Mode selects how a package's entrypoint is chosen: a module takes its
    // single unassigned top-level expression, while a script takes its last
    // one. In both modes directives (tests), import bindings, and assignments
    // are processed normally and non-directive expressions are skipped by the
    // passes.
    const Mode = enum { module, script };

    fn compileMode(self: *Self, mode: Mode, io: std.Io, wo: stores.WO, ro: stores.RO, package: FileSlice, diags: *Diagnostics) !Module {
        self.ro = ro;
        // The package files must be sorted by name and each name must be a single
        // path element (no slashes), so the source Segment stays flat.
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
        // test_names accumulates the prefixed names of the module's
        // `(test ...)` directives, in declaration order. Each name also keys
        // the test's Proc in values_index, so buildNS emits it into the
        // module namespace and a runner can look it up by name.
        var test_names: std.ArrayList([]const u8) = .empty;
        defer test_names.deinit(self.allocator);
        // exported is the set of symbols a body wrote with `.name = value`
        // labels (plus every `test/` entry): only these land in the module's
        // namespace.
        var exported: std.StringHashMapUnmanaged(void) = .empty;
        defer exported.deinit(self.allocator);
        // def_order records each top-level definition's name and source
        // range, in declaration order, for the unused-local check.
        var def_order: std.ArrayList(DefName) = .empty;
        defer def_order.deinit(self.allocator);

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

        // Parse every file first, keeping each file's AST and scope alive
        // across both passes. The collect pass gathers def names and resolves
        // import bindings; the compile pass lowers def values. Splitting the
        // passes lets a file reference a type or macro defined in a later file
        // of the same module.
        var file_scopes: std.ArrayList(FileScope) = .empty;
        defer {
            for (file_scopes.items) |*s| s.deinit();
            file_scopes.deinit(self.allocator);
        }

        for (package) |file| {
            // Parse errors are recovered and collected into `diags`; the
            // (partial) AST is still compiled so later definitions survive.
            const ast = try self.parser.parseStr(file.contents, diags);
            try ctx._asts.append(self.allocator, ast);

            // Each file has its own scope holding the aliases dumped into it
            // by its import bindings (e.g. `bits.B8` -> bits module's B8).
            const scope = FileScope.init(self.allocator);
            try file_scopes.append(self.allocator, scope);
        }

        // Pass 1 (collect): gather every def's name/AST and resolve import
        // bindings, so cross-file references resolve regardless of file order.
        for (ctx._asts.items[1..], 0..) |ast, i| {
            for (ast.parsed.Body) |elem| switch (elem) {
                .single => |node| if (isDirective(node.*)) try self.applyDirective(io, wo, &zctx, diags, &file_scopes.items[i], &ast_index, &values_index, &builtins, &macro_index, &test_names, .collect, node.*),
                .assign => |a| self.applyAssign(io, wo, ro, &zctx, diags, &file_scopes.items[i], &ast_index, &values_index, &builtins, &macro_index, &exported, &def_order, .collect, a) catch |e| try errors.recordErr(diags, e, a.value.beg, a.value.end),
            };
        }

        // Pass 2 (compile): lower each def's value into the module namespace.
        // Definitions are lowered in dependency order, not file order: a file
        // may call a function defined in a later file of the same package
        // (e.g. build.sp calling job.sp's spawn/await). Types and macros are
        // already order-independent (pass 1), so only lambda definitions
        // constrain the order; files with no such references keep their
        // ascending file order.
        const order = try self.fileLoweringOrder(ctx._asts.items[1..]);
        defer self.allocator.free(order);
        for (order) |i| {
            const ast = ctx._asts.items[i + 1];
            for (ast.parsed.Body) |elem| switch (elem) {
                .single => |node| if (isDirective(node.*)) try self.applyDirective(io, wo, &zctx, diags, &file_scopes.items[i], &ast_index, &values_index, &builtins, &macro_index, &test_names, .compile, node.*),
                .assign => |a| self.applyAssign(io, wo, ro, &zctx, diags, &file_scopes.items[i], &ast_index, &values_index, &builtins, &macro_index, &exported, &def_order, .compile, a) catch |e| try errors.recordErr(diags, e, a.value.beg, a.value.end),
            };
        }

        // A top-level local must be read at least once. Uses are collected
        // syntactically (every Symbol reference and every import qualifier
        // in the package's sources), then each non-exported definition that
        // no reference names is diagnosed. test/ entries are exempt.
        try self.checkTopLevelLocals(diags, &ast_index, &exported, &def_order, ctx._asts.items[1..]);

        // The entrypoint is stored in the namespace under the empty key "",
        // from where Module.main loads it. A script's entrypoint is the
        // compiled value of its last top-level expression; a module's is its
        // single unassigned expression.
        const main_av = switch (mode) {
            .module => try self.resolveModuleMain(&zctx, io, wo, diags, &values_index, &builtins, &macro_index, ctx._asts.items[1..], file_scopes.items, &ast_index),
            .script => try self.resolveScriptMain(&zctx, io, wo, diags, &values_index, &builtins, &macro_index, &file_scopes.items[0], &ast_index, ctx._asts.items[1]),
        };

        // files records the compiled package's source files in the module,
        // marshalled into the store so the Module stays non-owning. The
        // names are only borrowed for the duration of the marshal.
        var src_files: std.ArrayList(SourceFile) = .empty;
        defer src_files.deinit(self.allocator);
        for (package) |file| {
            try src_files.append(self.allocator, .{ .name = file.name });
        }

        const module = Module{
            .ns = try buildNS(io, wo, self.allocator, &values_index, main_av, &exported),
            .files = try zmyc.marshal([]SourceFile, io, wo, src_files.items),
        };
        // The test names are owned by test_names (values_index borrows them as
        // keys, but frees only the key array, not the strings).
        for (test_names.items) |name| self.allocator.free(name);
        return module;
    }

    /// fileLoweringOrder returns the order package files must have their defs
    /// lowered in: a stable topological order over cross-file calls to lambda
    /// (function) definitions. A call in file i to a lambda defined in file j
    /// yields the edge i -> j, so j is emitted first. Types and macros are
    /// order-independent (resolved in the collect pass), and only call-head
    /// symbols count (a lambda parameter sharing a name with a top-level def
    /// is not mistaken for a call), so they add no edges. Ties break by
    /// ascending file index, so a package with no cross-file calls keeps its
    /// file order. On a call cycle the remaining files are emitted in
    /// ascending order (their references then fail as undefined, as before).
    fn fileLoweringOrder(self: *Self, asts: []const ast_mod.AST) ![]usize {
        const alloc = self.allocator;
        const n = asts.len;

        // owners maps each top-level lambda def to the file that defines it.
        var owners: std.StringHashMapUnmanaged(usize) = .empty;
        defer owners.deinit(alloc);
        for (asts, 0..) |ast, fi| {
            for (ast.parsed.Body) |elem| switch (elem) {
                .assign => |a| {
                    if (a.value.parsed != .Lambda) continue;
                    try owners.put(alloc, ast_mod.AST.labelName(a.label), fi);
                },
                .single => {},
            };
        }

        // deps[i * n + j] is true when file i calls a lambda in file j.
        const deps = try alloc.alloc(bool, n * n);
        defer alloc.free(deps);
        @memset(deps, false);
        const indeg = try alloc.alloc(usize, n);
        defer alloc.free(indeg);
        @memset(indeg, 0);

        for (0..n) |i| {
            var heads = try collectHeadCallNames(alloc, asts[i .. i + 1]);
            defer heads.deinit(alloc);
            var it = heads.keyIterator();
            while (it.next()) |name| {
                const owner = owners.get(name.*) orelse continue;
                if (owner == i or deps[i * n + owner]) continue;
                deps[i * n + owner] = true;
                indeg[i] += 1;
            }
        }

        const order = try alloc.alloc(usize, n);
        const emitted = try alloc.alloc(bool, n);
        defer alloc.free(emitted);
        @memset(emitted, false);
        var count: usize = 0;
        while (count < n) {
            // Emit the lowest-indexed file whose dependencies are all emitted.
            var k: ?usize = null;
            for (0..n) |i| {
                if (!emitted[i] and indeg[i] == 0) {
                    k = i;
                    break;
                }
            }
            if (k == null) {
                // A cycle: emit the rest in ascending order.
                for (0..n) |i| {
                    if (emitted[i]) continue;
                    emitted[i] = true;
                    order[count] = i;
                    count += 1;
                }
                break;
            }
            emitted[k.?] = true;
            order[count] = k.?;
            count += 1;
            for (0..n) |i| {
                if (!emitted[i] and deps[i * n + k.?]) indeg[i] -= 1;
            }
        }
        return order;
    }

    /// applyDirective runs a single top-level directive. A failed directive is
    /// recorded in `diags` and does not abort the compile, so the rest of the
    /// file still compiles; only fatal errors (OOM) propagate.
    fn applyDirective(self: *Self, io: std.Io, wo: stores.WO, zctx: *zmyc.Ctx, diags: *Diagnostics, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, builtins: *ValueIndex, macro_index: *MacroIndex, test_names: *std.ArrayList([]const u8), phase: Phase, node: ast_mod.AST) !void {
        self.runDirective(io, wo, zctx, diags, scope, ast_index, values_index, builtins, macro_index, test_names, phase, node) catch |e| {
            try errors.recordErr(diags, e, node.beg, node.end);
        };
    }

    /// applyAssign runs a top-level assignment statement. The label's kind
    /// selects the behavior: an import binding requires a plain local
    /// label (imports bind a read-only qualifier); `_` compiles the value
    /// and discards it; `.sym` defines an exported symbol; a plain symbol
    /// defines a local (resolvable module-wide, but filtered from the
    /// final namespace). Any other qualified label is an error. A failure
    /// is recorded in `diags` at the value's range (an Assign carries no
    /// source range of its own).
    fn applyAssign(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, zctx: *zmyc.Ctx, diags: *Diagnostics, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, builtins: *const ValueIndex, macro_index: *MacroIndex, exported: ?*std.StringHashMapUnmanaged(void), def_order: ?*std.ArrayList(DefName), phase: Phase, assign: ast_mod.AST.Assign) !void {
        if (importChildren(assign.value)) |children| {
            if (phase != .collect) return;
            // Only a plain local symbol can name an import binding.
            switch (assign.label) {
                .sym => |sym| try self.applyImport(io, wo, ro, scope, ast_index, sym, children),
                else => return error.ImportNotExportable,
            }
            return;
        }
        switch (classifyLabel(assign.label)) {
            .qualifier_error => return error.ExportQualifier,
            .discard => {
                // `_` compiles the value for its effects and binds nothing:
                // it names no module symbol.
                if (phase != .compile) return;
                _ = self.toAnyValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, assign.value, ast_index) catch |e| {
                    try errors.recordErr(diags, e, assign.value.beg, assign.value.end);
                };
            },
            .local, .@"export" => {
                const name = ast_mod.AST.labelName(assign.label);
                if (classifyLabel(assign.label) == .@"export" and phase == .collect) {
                    if (exported) |ex| try ex.put(self.allocator, name, {});
                }
                switch (phase) {
                    .collect => {
                        // A def may not share a name with a module binding in
                        // this file; the import was collected earlier in
                        // source order.
                        if (scope.hasModule(name)) return error.DuplicateSymbol;
                        try self.collectDefName(self.allocator, ast_index, macro_index, def_order.?, name, assign.value, assign.beg, assign.end);
                    },
                    .compile => try self.compileDefName(zctx, io, wo, self.allocator, diags, ast_index, values_index, builtins, macro_index, scope, name, assign.value),
                }
            },
        }
    }

    /// applyImport resolves one `sym = (#import "path")` binding: `sym` must
    /// not already name a module in this file or a def in the package, then
    /// the module is fetched and its exported symbols are dumped into the file
    /// scope as `{sym}.{symbol}`.
    fn applyImport(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, scope: *FileScope, ast_index: *AstIndex, sym: []const u8, children: []const ast_mod.AST) !void {
        // The label is always a regular Symbol by grammar: assignments are
        // only formed when a Symbol is followed by `=`.
        if (scope.hasModule(sym) or ast_index.contains(sym)) return error.DuplicateSymbol;
        _ = wo;
        const pkgpath = try importPath(children);
        const mod = self.imports.get(pkgpath) orelse return error.ImportNotFound;
        try scope.addModule(sym);
        try self.dumpModule(io, ro, scope, sym, mod);
    }

    fn runDirective(self: *Self, io: std.Io, wo: stores.WO, zctx: *zmyc.Ctx, diags: *Diagnostics, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, builtins: *ValueIndex, macro_index: *MacroIndex, test_names: *std.ArrayList([]const u8), phase: Phase, node: ast_mod.AST) anyerror!void {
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
                    // The #main directive was removed. It is still recognized
                    // here so its use produces a clear error rather than being
                    // silently treated as an ordinary expression.
                    .main => {
                        if (phase == .compile) return;
                        return error.RemovedMain;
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
    // no particular order. Imports are file-scope assignments whose value is
    // `(#import "path")`. The returned strings and slice are owned by `alloc`.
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
                const value = switch (elem) {
                    .single => continue,
                    .assign => |a| a.value,
                };
                const children = importChildren(value) orelse continue;
                // A malformed import is reported by the compile pass; skip it
                // here so the dependency scan does not fail spuriously.
                const pkgpath = importPath(children) catch continue;
                if (seen.contains(pkgpath)) continue;
                const dup = try alloc.dupe(u8, pkgpath);
                errdefer alloc.free(dup);
                try seen.put(dup, {});
                try out.append(alloc, dup);
            }
        }
        return out.toOwnedSlice(alloc);
    }

    pub fn compileSnippet(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, source: []const u8, diags: *Diagnostics) !Module {
        const pkg = [_]File{.{ .name = "", .contents = source }};
        return self.compile(io, wo, ro, pkg[0..], diags);
    }

    /// compileScript compiles a single file as a script. Unlike compile, it
    /// does not build a Module: the file's whole Body compiles into a
    /// zero-input program and is returned as a `myc.Lazy(MT)` value, where
    /// `MT` is the mycelium (marshaled) type of `T`. `MT` is also the
    /// expected type the body is compiled against, so context-typed literals
    /// infer their type. A body's value is its last single expression, as
    /// before; a body of assignments only is a value when `MT` is a Distinct
    /// Struct or TaggedUnion — the body's exports name its fields/cases (a
    /// `.want` file's `.input`/`.do` naming a Target's fields). Import
    /// bindings and type defs lower compile-time (they have no runtime
    /// statement); Newline and Comment nodes are layout. Diagnostics are
    /// recorded in `diags`; a failed script returns error.CompileFailed.
    pub fn compileScript(self: *Self, comptime T: type, io: std.Io, wo: stores.WO, ro: stores.RO, file: File, diags: *Diagnostics) !myc.AnyValue {
        const expected_at = try zmyc.deriveAnyType(codegen.scriptMarshaledType(T), io, wo);
        return self.compileScriptAt(io, wo, ro, file, expected_at, diags);
    }

    /// compileScriptAt is compileScript with the expected result type given as
    /// an already-posted `myc.AnyType` descriptor rather than a comptime Zig
    /// type. It is the type-erased entry point a Compilation service calls;
    /// the caller derives `expected_at` from the `T` it will unmarshal.
    pub fn compileScriptAt(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, file: File, expected_at: myc.AnyType, diags: *Diagnostics) !myc.AnyValue {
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
        var test_names: std.ArrayList([]const u8) = .empty;
        defer {
            for (test_names.items) |name| self.allocator.free(name);
            test_names.deinit(self.allocator);
        }
        // Script exports have no namespace to land in; the label kinds are
        // still validated and the unused-local check still applies.
        var exported: std.StringHashMapUnmanaged(void) = .empty;
        defer exported.deinit(self.allocator);
        var def_order: std.ArrayList(DefName) = .empty;
        defer def_order.deinit(self.allocator);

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

        var scope = FileScope.init(self.allocator);
        defer scope.deinit();

        // Directive-only collect and compile passes: defs and import bindings
        // are lowered into the values index and file scope, exactly like a
        // module, but ordinary expressions are skipped. A top-level assignment
        // is a def.
        // Directive-only collect and compile passes: defs and import bindings
        // are lowered into the values index and file scope, exactly like a
        // module, but ordinary expressions are skipped. A top-level assignment
        // is a def.
        for (ast.parsed.Body) |elem| switch (elem) {
            .single => |node| if (isDirective(node.*)) try self.applyDirective(io, wo, &zctx, diags, &scope, &ast_index, &values_index, &builtins, &macro_index, &test_names, .collect, node.*),
            .assign => |a| self.applyAssign(io, wo, ro, &zctx, diags, &scope, &ast_index, &values_index, &builtins, &macro_index, &exported, &def_order, .collect, a) catch |e| try errors.recordErr(diags, e, a.value.beg, a.value.end),
        };
        for (ast.parsed.Body) |elem| switch (elem) {
            .single => |node| if (isDirective(node.*)) try self.applyDirective(io, wo, &zctx, diags, &scope, &ast_index, &values_index, &builtins, &macro_index, &test_names, .compile, node.*),
            .assign => |a| {
                if (ast_mod.AST.isExportLabel(a.label)) {
                    // An export's value also compiles at runtime as a body
                    // statement (the script's Body is the program below),
                    // so its compile-time lowering — kept so other defs'
                    // values can reference it — reports into a scratch
                    // sink: a real failure surfaces once, from the runtime
                    // statement's compile.
                    var scratch = Diagnostics.init(std.heap.ArenaAllocator.init(self.allocator));
                    defer scratch.deinit();
                    self.applyAssign(io, wo, ro, &zctx, &scratch, &scope, &ast_index, &values_index, &builtins, &macro_index, &exported, &def_order, .compile, a) catch {};
                } else {
                    self.applyAssign(io, wo, ro, &zctx, diags, &scope, &ast_index, &values_index, &builtins, &macro_index, &exported, &def_order, .compile, a) catch |e| try errors.recordErr(diags, e, a.value.beg, a.value.end);
                }
            },
        };

        // A script's locals must each be read at least once; its final
        // expression is the result and counts as their use.
        try self.checkTopLevelLocals(diags, &ast_index, &exported, &def_order, ctx._asts.items[1..]);

        // The script compiles as a Body: its statements evaluate in order and
        // its value is the last single expression. The passes above lowered
        // the compile-time statements into the scope and indexes, so the
        // runtime program carries the remaining statements: value assignments
        // (including a body's exports — against a Distinct Struct/TaggedUnion
        // expected type they name the value's fields/cases, as a `.want`
        // file's `.input`/`.do`) and single expressions. Import bindings and
        // type defs are compile-time only (an import is a scope dump; a type
        // constructor expression has no runtime lowering), and Newline/Comment
        // nodes are layout.
        var prog_body: std.ArrayList(ast_mod.AST.BodyElem) = .empty;
        defer prog_body.deinit(self.allocator);
        for (ast.parsed.Body) |elem| switch (elem) {
            .assign => |a| {
                if (importChildren(a.value) != null) continue;
                if (isTypeDef(io, wo, ro, &scope, &ast_index, a.value)) continue;
                try prog_body.append(self.allocator, elem);
            },
            .single => |node| switch (node.parsed) {
                .Newline, .Comment => continue,
                else => try prog_body.append(self.allocator, elem),
            },
        };

        const lazy_av = codegen.compileScriptProgramAt(ro, &zctx, io, wo, self.allocator, diags, prog_body.items, ast.beg, ast.end, &values_index, &builtins, &scope, &macro_index, &ast_index, expected_at, &self.analyzer) catch |e| {
            // A body whose statements all failed to compile (or which holds
            // neither exports usable as a struct value nor a final
            // expression) is the old "no trailing expression" failure.
            if (e == error.EmptyBody and diags.count() == 0) {
                try diags.append("script must end with an expression", ast.beg, ast.end);
                return error.CompileFailed;
            }
            if (diags.count() > 0) return error.CompileFailed;
            return e;
        };
        if (diags.count() > 0) return error.CompileFailed;
        return lazy_av;
    }

    /// isTypeDef reports whether `value` is a type expression: a def whose
    /// value resolves as a mycelium type is compile-time only. Its AnyType
    /// value was lowered into the values index by the compile pass, and a
    /// type constructor has no runtime lowering, so the runtime program must
    /// not carry the statement.
    fn isTypeDef(io: std.Io, wo: stores.WO, ro: stores.RO, scope: *const FileScope, ast_index: *const AstIndex, value: ast_mod.AST) bool {
        return if (resolveType(std.heap.page_allocator, io, wo, ro, scope, ast_index, value)) |_| true else |_| false;
    }

/// DefName is one top-level definition's name and source range, recorded in
/// the collect pass for the unused-local check.
const DefName = struct {
    name: []const u8,
    beg: u32,
    end: u32,
};

/// collectUsedNames returns every name referenced anywhere in the package's
/// ASTs: each bare Symbol and each QSymbol's qualifier (a qualified symbol
/// names an import binding through its qualifier; the qualifier's own name
/// is the reference). Assignment labels are binder positions, not uses, and
/// are skipped. The map is owned by `alloc`.
fn collectUsedNames(alloc: std.mem.Allocator, asts: []const ast_mod.AST) !std.StringHashMapUnmanaged(void) {
    var used: std.StringHashMapUnmanaged(void) = .empty;
    errdefer used.deinit(alloc);

    const Ctx = struct {
        used: *std.StringHashMapUnmanaged(void),
        alloc: std.mem.Allocator,

        fn mark(c: *const @This(), name: []const u8) !void {
            if (name.len == 0) return;
            if (std.mem.eql(u8, name, "_")) return;
            try c.used.put(c.alloc, name, {});
        }

        fn walk(c: *@This(), node: ast_mod.AST) anyerror!void {
            switch (node.parsed) {
                .Symbol => |s| try c.mark(s),
                .QSymbol => |parts| try c.mark(parts[0]),
                .SExpr => |children| for (children) |ch| try c.walk(ch),
                .Tuple => |children| for (children) |ch| try c.walk(ch),
                .Array => |children| for (children) |ch| try c.walk(ch),
                .Table => |table| for (table.rows) |pair| {
                    try c.walk(pair.left);
                    try c.walk(pair.right);
                },
                .Inputs => |rows| for (rows) |pair| {
                    try c.walk(pair.left);
                    try c.walk(pair.right);
                },
                .Lambda => |children| for (children) |ch| try c.walk(ch),
                .Lazy => |children| for (children) |ch| try c.walk(ch),
                .Body => |elems| for (elems) |elem| switch (elem) {
                    // Assignment labels are definitions, not uses; the
                    // label's value and later statements are walked.
                    .assign => |a| try c.walk(a.value),
                    .single => |expr| try c.walk(expr.*),
                },
                else => {},
            }
        }
    };
    var ctx = Ctx{ .used = &used, .alloc = alloc };
    for (asts) |ast| try ctx.walk(ast);
    return used;
}

/// collectHeadCallNames returns the bare symbol names appearing as the head
/// (callee) of an application anywhere in `asts`. Unlike collectUsedNames it
/// ignores argument and parameter symbols, so a local binding that shares a
/// name with a top-level function is not mistaken for a call to it. This is
/// what fileLoweringOrder uses to order files that call a function defined in
/// a later file of the same package.
fn collectHeadCallNames(alloc: std.mem.Allocator, asts: []const ast_mod.AST) !std.StringHashMapUnmanaged(void) {
    var heads: std.StringHashMapUnmanaged(void) = .empty;
    errdefer heads.deinit(alloc);

    const Ctx = struct {
        heads: *std.StringHashMapUnmanaged(void),
        alloc: std.mem.Allocator,

        fn mark(c: *const @This(), name: []const u8) !void {
            if (name.len == 0) return;
            if (std.mem.eql(u8, name, "_")) return;
            try c.heads.put(c.alloc, name, {});
        }

        fn walk(c: *@This(), node: ast_mod.AST) anyerror!void {
            switch (node.parsed) {
                .SExpr => |children| {
                    if (children.len > 0 and children[0].parsed == .Symbol) {
                        try c.mark(children[0].parsed.Symbol);
                    }
                    for (children) |ch| try c.walk(ch);
                },
                .Tuple => |children| for (children) |ch| try c.walk(ch),
                .Array => |children| for (children) |ch| try c.walk(ch),
                .Table => |table| for (table.rows) |pair| {
                    try c.walk(pair.left);
                    try c.walk(pair.right);
                },
                .Inputs => |rows| for (rows) |pair| {
                    try c.walk(pair.left);
                    try c.walk(pair.right);
                },
                .Lambda => |children| for (children) |ch| try c.walk(ch),
                .Lazy => |children| for (children) |ch| try c.walk(ch),
                .Body => |elems| for (elems) |elem| switch (elem) {
                    .assign => |a| try c.walk(a.value),
                    .single => |expr| try c.walk(expr.*),
                },
                else => {},
            }
        }
    };
    var ctx = Ctx{ .heads = &heads, .alloc = alloc };
    for (asts) |ast| try ctx.walk(ast);
    return heads;
}

/// checkTopLevelLocals diagnoses every non-exported top-level definition
/// that no reference names: a module body's locals must each be used at
/// least once (exports are exempt). `def_order` carries each definition's
/// name and range from the collect pass; `asts` are the package's files.
fn checkTopLevelLocals(self: *Self, diags: *Diagnostics, ast_index: *const AstIndex, exported: *const std.StringHashMapUnmanaged(void), def_order: *const std.ArrayList(DefName), asts: []const ast_mod.AST) !void {
    _ = ast_index;
    var used = try collectUsedNames(self.allocator, asts);
    defer used.deinit(self.allocator);
    for (def_order.items) |d| {
        if (exported.contains(d.name)) continue;
        if (std.mem.startsWith(u8, d.name, "test/")) continue;
        if (used.contains(d.name)) continue;
        const msg = try std.fmt.allocPrint(self.allocator, "local variable '{s}' is never used", .{d.name});
        defer self.allocator.free(msg);
        try diags.append(msg, d.beg, d.end);
    }
}

/// collectPreambleMacros records every `X = (#macro ...)` assignment of
/// the preamble as X -> define, so preamble macros (e.g. the `Maybe` type
/// constructor) are available globally before any package file is
/// compiled. `body` is the preamble's top-level Body. The returned
/// definitions reference the preamble AST directly, so the preamble AST
/// must outlive the returned table. The map's keys are slices into the
/// embedded preamble and are not owned.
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
        try table.put(ast_mod.AST.labelName(assign.label), try macroDefn(assign.value));
    }
    return table;
}

    /// collectDefName gathers one definition (from a top-level assignment)
    /// in the collect pass. The definition's name and range are recorded in
    /// `def_order` for the unused-local check.
    fn collectDefName(self: *Self, alloc: std.mem.Allocator, ast_index: *AstIndex, macro_index: *MacroIndex, def_order: *std.ArrayList(DefName), name: []const u8, value: ast_mod.AST, beg: u32, end: u32) anyerror!void {
        _ = self;
        if (ast_index.contains(name)) {
            return error.DuplicateSymbol;
        }
        try ast_index.put(alloc, name, value);
        try def_order.append(alloc, .{ .name = name, .beg = beg, .end = end });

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

    /// compileEntryExpr compiles a module's or script's entry expression as a
    /// value and returns it. A lambda becomes a Proc; any other value is stored
    /// as-is (spore.run rejects a non-Proc entrypoint at run time). A malformed
    /// expression is recorded in `diags` and reported as error.CompileFailed.
    fn compileEntryExpr(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values_index: *const ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, scope: *const FileScope, expr: ast_mod.AST, ast_index: *const AstIndex) anyerror!myc.AnyValue {
        return self.toAnyValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, expr, ast_index) catch |e| {
            if (diags.count() > 0) return error.CompileFailed;
            try errors.recordErr(diags, e, expr.beg, expr.end);
            return error.CompileFailed;
        };
    }

    /// resolveScriptMain compiles a script's last top-level expression as its
    /// entry value.
    fn resolveScriptMain(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values_index: *const ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, scope: *const FileScope, ast_index: *const AstIndex, ast: ast_mod.AST) anyerror!?myc.AnyValue {
        const expr = try scriptResultNode(ast, diags);
        return try self.compileEntryExpr(zctx, io, wo, diags, values_index, builtins, macro_index, scope, expr, ast_index);
    }

    /// resolveModuleMain finds a module's single unassigned expression, if any,
    /// and compiles it as the module's entry value. An unassigned expression is
    /// a top-level single expression that is not a directive. A module with more
    /// than one records error.AmbiguousMain, since the compiler cannot tell
    /// which one is main. `asts` and `scopes` are the package files (parallel
    /// arrays); the expression is compiled against its own file's scope.
    fn resolveModuleMain(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values_index: *const ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, asts: []const ast_mod.AST, scopes: []const FileScope, ast_index: *const AstIndex) anyerror!?myc.AnyValue {
        var found: ?ast_mod.AST = null;
        var found_file: usize = 0;
        for (asts, 0..) |ast, i| {
            for (ast.parsed.Body) |elem| {
                const node = switch (elem) {
                    .assign => continue,
                    .single => |n| n.*,
                };
                switch (node.parsed) {
                    .Newline, .Comment => continue,
                    else => {},
                }
                if (isDirective(node)) continue;
                if (found != null) {
                    try errors.recordErr(diags, error.AmbiguousMain, node.beg, node.end);
                    return error.CompileFailed;
                }
                found = node;
                found_file = i;
            }
        }
        const expr = found orelse return null;
        return try self.compileEntryExpr(zctx, io, wo, diags, values_index, builtins, macro_index, &scopes[found_file], expr, ast_index);
    }

    // dumpModule unmarshals `mod`'s namespace and aliases every symbol into
    // `scope` as `{sym}.{symbol}` -> value, where `sym` is the binding symbol
    // of the import assignment. A type alias crosses the boundary as a value
    // whose dynamic type is an AnyType (see addDef), so it is dumped here like
    // any other symbol; resolveTypeSym unwraps it back into a type.
    fn dumpModule(self: *Self, io: std.Io, ro: stores.RO, scope: *FileScope, sym: []const u8, mod: Module) !void {
        if (mod.ns.len == 0) return;
        const entries = try zmyc.unmarshal([]NSEntry, self.allocator, io, ro, mod.ns);
        defer self.allocator.free(entries);
        for (entries) |e| {
            const orig = try zmyc.unmarshal([]u8, self.allocator, io, ro, e.key);
            defer self.allocator.free(orig);
            // The empty key carries the module's main entrypoint, which is
            // not a symbol importable under the binding symbol.
            if (orig.len == 0) continue;
            const full = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ sym, orig });
            defer self.allocator.free(full);
            try scope.put(full, e.value);
        }
    }

    // toAnyValue converts a definition's value node into a mycelium value. A
    // bare symbol is resolved as a reference (imported alias, a locally
    // defined value, or a builtin); a Lambda compiles to a Proc (a top-level
    // lambda has no enclosing scope, so it never captures); any other node is
    // treated as a structural literal.
    fn toAnyValue(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values_index: *const ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, scope: *const FileScope, node: ast_mod.AST, asts: *const AstIndex) anyerror!myc.AnyValue {
        // A bare or qualified symbol is a reference: an imported alias, a
        // locally defined value, or a builtin. `_` is never readable, and a
        // `.sym` read (an export-namespace read) has no valid form: exports
        // are reachable as plain names.
        if (node.parsed == .Symbol or node.parsed == .QSymbol) {
            if (node.parsed == .Symbol and std.mem.eql(u8, node.parsed.Symbol, "_")) {
                return error.ReadUnderscore;
            }
            if (node.parsed == .QSymbol and ast_mod.AST.isExportDotPair(node.parsed.QSymbol)) {
                return error.ReadExport;
            }
            var buf: [ast_mod.AST.symbol_name_buf_len]u8 = undefined;
            const s = node.symbolName(&buf) orelse return error.UndefinedSymbol;
            if (scope.get(s)) |v| return v;
            if (values_index.get(s)) |v| return v;
            if (builtins.get(s)) |v| return v;
            diags.setDetail(error.UndefinedSymbol, "undefined symbol '{s}'", .{s});
            return error.UndefinedSymbol;
        }
        return switch (node.parsed) {
            .Symbol => |s| blk: {
                if (scope.get(s)) |v| break :blk v;
                if (values_index.get(s)) |v| break :blk v;
                if (builtins.get(s)) |v| break :blk v;
                diags.setDetail(error.UndefinedSymbol, "undefined symbol '{s}'", .{s});
                return error.UndefinedSymbol;
            },
            .Lambda => |lambda| try codegen.compileLambda(self.ro, zctx, io, wo, self.allocator, diags, lambda, values_index, builtins, scope, macro_index, asts, .auto, null, &self.analyzer),
            else => blk: {
                // An SExpr whose head is a defined macro is expanded one level
                // and the result encoded (recursing), so `(def X (Maybe B8))`
                // resolves the macro at compile time and drops it from output.
                if (node.parsed == .SExpr) {
                    if (try expandMacro(self.allocator, macro_index, node)) |expanded| {
                        defer freeAST(self.allocator, expanded);
                        break :blk try self.toAnyValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, expanded, asts);
                    }
                    // A `(T v)` value materializes the constant `v` carrying T's
                    // descriptor, so an assignment like `(B256 @...)` exports a
                    // properly typed constant (usable in task tables).
                    const c = node.parsed.SExpr;
                    if (c.len == 2) {
                        // A bare `#Product`/`#Sum` head is a zero-argument
                        // type constructor, not a type application.
                        const bare_ctor = c[0].parsed == .Prim and switch (primFromName(c[0].parsed.Prim) orelse .apply) {
                            .Product, .Sum => true,
                            else => false,
                        };
                        if (!bare_ctor) {
                            const ty = resolveType(std.heap.page_allocator, io, wo, self.ro, scope, asts, c[0]) catch |e| switch (e) {
                                error.InvalidTypeExpr => null,
                                else => return e,
                            };
                            if (ty) |t| break :blk try self.typedConst(zctx, io, wo, t, c[1]);
                        }
                    }
                }
                break :blk try self.encodeLiteral(zctx, io, wo, node);
            },
        };
    }

    // typedConst materializes a `(T v)` constant: T is a static type and v is a
    // literal whose natural encoding is re-tagged (or rebuilt) with T's
    // descriptor. Supported literal forms: a String (any string type), a CID
    // (a B256 hash: the 256 bits are the cid's bytes), an Array of Strings (a
    // List[String]), and a Number (packed into a bit-string type at its
    // width).
    fn typedConst(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, ty: myc.DynType, v_node: ast_mod.AST) anyerror!myc.AnyValue {
        switch (v_node.parsed) {
            .String => {
                // The natural String value's descriptor is the string type;
                // the annotation is already carried by the value itself.
                return self.encodeLiteral(zctx, io, wo, v_node);
            },
            .CID => |cid| {
                // A 256-bit constant: the value's blob is the cid's bytes.
                const c = std.mem.bytesToValue(stores.CID, cid.cid[0..]);
                // REFS-POSSIBLE: when the constant is typed as a Ref (the
                // non-B256 branch below), these 32 bytes ARE the Ref's
                // value, so the blob contains a Ref and the 0 salt is not
                // provably correct; the Array[Bit,256] branch is ref-less.
                const blob_cid = try wo.post(io, 0, std.mem.asBytes(&c));
                const at = try anyTypeFor(io, wo, ty);
                return myc.AnyValue{ .ref = .{ .cid = blob_cid }, ._type = at };
            },
            .Number => |s| {
                // A numeric constant packed into its bit-string type (e.g.
                // B8, B32, B256) at the type's width.
                const at = try anyTypeFor(io, wo, ty);
                var ht = myc.ManagedType.init(io, self.allocator, self.ro, at) catch return error.UnsupportedConst;
                defer ht.deinit();
                const size = ht.x.sizeOf(io, self.allocator, self.ro) catch return error.UnsupportedConst;
                if (size == 0 or size > 64) return error.UnsupportedConst;
                const v = std.fmt.parseInt(u64, s, 0) catch return error.UnsupportedConst;
                const nbytes = (size + 7) / 8;
                const buf = try std.heap.page_allocator.alloc(u8, nbytes);
                defer std.heap.page_allocator.free(buf);
                @memset(buf, 0);
                var tmp: [8]u8 = undefined;
                std.mem.writeInt(u64, &tmp, v, .little);
                codegen.writeBitsConcat(buf, 0, size, tmp[0..]);
                const blob_cid = try wo.post(io, 0, buf);
                return myc.AnyValue{ .ref = .{ .cid = blob_cid }, ._type = at };
            },
            .Array => |items| {
                // A list literal: strings give a List[String] (e.g. the
                // mirrors' url table); tuples of strings give a list of the
                // declared element type (e.g. ((#List Platform) rows), with
                // Platform a product of strings).
                const lt = switch (ty) {
                    .list => |l| l,
                    else => return error.UnsupportedConst,
                };
                return try self.typedConstList(io, wo, lt.elem, items);
            },
            else => return error.UnsupportedConst,
        }
    }

    /// typedConstList materializes a `(List T) [items]` constant: every item
    /// encodes against the element type (constElemBits), the element bits
    /// pack at the element type's stride, and the value is the List
    /// {ref, len} over the packed blob, tagged with the list's descriptor.
    /// `stride` and the field offsets are in BITS; the encoded buffers are
    /// byte-sized allocations holding the value's low bits.
    fn typedConstList(self: *Self, io: std.Io, wo: stores.WO, elem_at: myc.AnyType, items: []const ast_mod.AST) anyerror!myc.AnyValue {
        if (items.len == 0 or items.len > std.math.maxInt(u32)) return error.UnsupportedConst;
        var elem_ty = myc.ManagedType.init(io, self.allocator, self.ro, elem_at) catch return error.UnsupportedConst;
        defer elem_ty.deinit();
        const stride: usize = @intCast(elem_ty.x.sizeOf(io, self.allocator, self.ro) catch return error.UnsupportedConst);
        if (stride == 0) return error.UnsupportedConst;

        const page = std.heap.page_allocator;
        const buf = try page.alloc(u8, (stride * items.len + 7) / 8);
        defer page.free(buf);
        @memset(buf, 0);
        for (items, 0..) |item, i| {
            const bits = try self.constElemBits(io, wo, elem_ty.x, item);
            defer page.free(bits);
            if (bits.len * 8 != stride) return error.UnsupportedConst;
            codegen.writeBitsConcat(buf, @intCast(i * stride), @intCast(stride), bits);
        }

        // The data blob is a Run(elem) of packed elements, keyed by the Run
        // type's cid when the elements carry refs, else 0 (myc.List's salt
        // rule, matching List.init and dyn.syncList).
        const run_ty: myc.DynType = .{ .run = .{ .elem = elem_at } };
        const sk: stores.CID = if (try run_ty.containsRefs(io, self.allocator, self.ro))
            (try run_ty.toAnyType(io, wo)).ref.cid
        else
            0;
        const data_cid = try wo.post(io, sk, buf);
        // The value is the List {ref, len} over that blob, tagged with the
        // list's descriptor (the same shape AnyValue.init posts for a
        // concrete List(T)).
        const lv = myc.List(myc.Opaque){ .ref = .{ .cid = data_cid }, .len = @intCast(items.len) };
        const list_at = try myc.AnyType.init(myc.ListType, io, wo, .{ .elem = elem_at });
        const ref = try myc.post(myc.List(myc.Opaque), io, wo, lv);
        return .{ .ref = .{ .cid = ref.cid }, ._type = list_at };
    }

    /// constElemBits encodes one literal against a compile-time element
    /// type, returning the value's bits packed into a byte buffer (the
    /// buffer holds exactly the value's bit count, rounded up to bytes). A
    /// string literal encodes a string-typed element (a list of bytes); a
    /// tuple encodes a product element field-by-field.
    fn constElemBits(self: *Self, io: std.Io, wo: stores.WO, elem_ty: myc.DynType, item: ast_mod.AST) anyerror![]u8 {
        const page = std.heap.page_allocator;
        switch (elem_ty) {
            .list => |l| {
                // A string-typed element (the element type is a list whose
                // element is a Byte): the item must be a string literal.
                const is_bytes = switch (l.elem.type2.code) {
                    .ARRAY => blk: {
                        var arr = try myc.ManagedType.init(io, self.allocator, self.ro, l.elem);
                        defer arr.deinit();
                        break :blk arr.x.array.len == 8 and arr.x.array.elem.type2.code == .BIT;
                    },
                    else => false,
                };
                if (!is_bytes) return error.UnsupportedConst;
                if (item.parsed != .String) return error.UnsupportedConst;
                const s = try myc.String.init(io, wo, item.parsed.String);
                const out = try page.alloc(u8, (myc.LIST_BITS + 7) / 8);
                errdefer page.free(out);
                @memcpy(out, std.mem.asBytes(&s)[0..out.len]);
                return out;
            },
            .product => |fields| {
                // A product element: the item must be a tuple with one
                // literal per field; the fields concatenate in declaration
                // order at their declared bit widths.
                const kids = switch (item.parsed) {
                    .Tuple => |k| k,
                    else => return error.UnsupportedConst,
                };
                if (kids.len != fields.len) return error.UnsupportedConst;
                var parts: std.ArrayList([]u8) = .empty;
                defer parts.deinit(page);
                defer for (parts.items) |p| page.free(p);
                var widths: std.ArrayList(usize) = .empty;
                defer widths.deinit(page);
                var total_bits: usize = 0;
                for (fields, kids) |f, kid| {
                    var f_ty = myc.ManagedType.init(io, self.allocator, self.ro, f) catch return error.UnsupportedConst;
                    defer f_ty.deinit();
                    const f_bits: usize = @intCast(f_ty.x.sizeOf(io, self.allocator, self.ro) catch return error.UnsupportedConst);
                    const bits = try self.constElemBits(io, wo, f_ty.x, kid);
                    if (bits.len * 8 < f_bits) return error.UnsupportedConst;
                    try parts.append(page, bits);
                    try widths.append(page, f_bits);
                    total_bits += f_bits;
                }
                const out = try page.alloc(u8, (total_bits + 7) / 8);
                errdefer page.free(out);
                @memset(out, 0);
                var off: usize = 0;
                for (parts.items, widths.items) |p, w| {
                    codegen.writeBitsConcat(out, @intCast(off), @intCast(w), p);
                    off += w;
                }
                return out;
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
            // A Body encodes flat like a Table: each statement's value in
            // order (macro templates arrive here as bodies).
            .Body => |elems| blk: {
                var items: std.ArrayList(myc.AnyValue) = .empty;
                defer items.deinit(self.allocator);
                for (elems) |elem| switch (elem) {
                    .assign => |a| try items.append(self.allocator, try self.encodeLiteral(zctx, io, wo, a.value)),
                    .single => |expr| try items.append(self.allocator, try self.encodeLiteral(zctx, io, wo, expr.*)),
                };
                break :blk zmyc.makeAnyValueCtx(zctx, []myc.AnyValue, io, items.items);
            },
            .Comment, .Newline => zmyc.makeAnyValueCtx(zctx, []const u8, io, ""),
            .CID => |cid| blk: {
                const c = std.mem.bytesToValue(stores.CID, cid.cid[0..]);
                break :blk zmyc.makeAnyValueCtx(zctx, myc.Ref(myc.Opaque), io, myc.Ref(myc.Opaque){ .cid = c });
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
// buildNS marshals the compiled symbols into a marshallable NS, sorted by
// key. Only a body's exports (`.name = value` labels, plus every `test/`
// entry and the resolved main under the empty key "") are namespace
// symbols: plain locals stay module-internal. Each symbol key is posted to
// `wo`; values are already mycelium values.
fn buildNS(io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, values_index: *const ValueIndex, main_av: ?myc.AnyValue, exported: *const std.StringHashMapUnmanaged(void)) !NS {
    var pairs: std.ArrayList(Pair) = .empty;
    defer pairs.deinit(alloc);
    if (main_av) |mv| {
        try pairs.append(alloc, .{ .name = "", .value = mv });
    }
    var it = values_index.iterator();
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv.key_ptr.*, "test/") or exported.contains(kv.key_ptr.*)) {
            try pairs.append(alloc, .{ .name = kv.key_ptr.*, .value = kv.value_ptr.* });
        }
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
