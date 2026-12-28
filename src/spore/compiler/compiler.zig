const std = @import("std");
const ast_mod = @import("../ast.zig");
const astx = @import("astx.zig");
const astvalue = @import("astvalue.zig");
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
const MacroDef = sc.MacroDef;
const Prim = sc.Prim;
const primFromName = sc.primFromName;
const resolveHeadPrim = sc.resolveHeadPrim;
const isImport = sc.isImport;
const importPath = sc.importPath;
const fnrDefn = sc.fnrDefn;
const macroFnDefn = sc.macroFnDefn;
const resolveType = sc.resolveType;

const anyTypeFor = codegen.anyTypeFor;

const spore = @import("../root.zig");
const Package = spore.Package;
const NS = myccanon.NS;
pub const NSEntry = myccanon.NSEntry;

pub const File = struct {
    name: []const u8,
    contents: []const u8,
};

pub const FileSlice = []const File;

/// ImportMap is the string-keyed map of already-compiled packages a compile
/// resolves its imports against. Keys are package paths exactly as spelled in
/// the importing source; the Builder populates it (using scanImports to find
/// the required keys), and a missing entry is error.ImportNotFound.
pub const ImportMap = std.StringHashMap(Package);

/// EmbedTable is the compiler's type for the package's `#embedFile` contents;
/// see scope.EmbedTable. The Session owns the table and its bytes for the
/// compile's duration.
pub const EmbedTable = sc.EmbedTable;

/// EMBED_FILES_TAG prefixes an EmbedTable key naming an `#embedFiles`
/// directory; EmbedFile/encodeEmbedFiles/decodeEmbedFiles are that entry's
/// contents format. The Session builds the entry, codegen decodes it.
pub const EMBED_FILES_TAG = sc.EMBED_FILES_TAG;
pub const EmbedFile = sc.EmbedFile;
pub const encodeEmbedFiles = sc.encodeEmbedFiles;
pub const decodeEmbedFiles = sc.decodeEmbedFiles;

/// Tests are exported in the package namespace as `test/<description>`: each
/// `(test ...)` directive registers its Proc under that name, so a runner
/// finds every test by scanning ns for the `test/` prefix.
/// Phase selects which half of a two-pass package compile a directive runs
/// in. The collect pass gathers every `def`'s name and AST (so cross-file
/// type and macro references resolve regardless of file order) and resolves
/// import bindings; the compile pass lowers each `def`'s value into the package
/// namespace.
const Phase = enum { collect, compile };

const CompileCtx = struct {
    _asts: std.ArrayListUnmanaged(ast_mod.Node) = .empty,

    fn deinit(self: *CompileCtx, allocator: std.mem.Allocator) void {
        // The nodes are owned by the Compiler's Builder; only the root list
        // is freed here.
        self._asts.deinit(allocator);
    }
};

/// isDirective reports whether a top-level node is a directive the compiler
/// processes (tests) rather than an expression. A real import is a file-scope
/// assignment whose value is `(#import "path")`; the bare `(#import ...)`
/// directive form is still recognized here so it is rejected as an unknown
/// directive instead of being silently compiled as a data value or main.
/// Non-directive expressions are candidates for a script's result or a
/// package's main.
fn isDirective(tree: astx.Tree, node: ast_mod.Node) bool {
    const children = switch (tree.asUnion(node)) {
        .SExpr => |c| c,
        else => return false,
    };
    const p = resolveHeadPrim(tree, children) orelse return false;
    return switch (p) {
        .import, .main, ._test => true,
        else => false,
    };
}

/// importChildren returns the child nodes of `value` when it is an import
/// expression `(#import ...)`, or null otherwise. An import is now the value
/// of a file-scope assignment (`sym = (#import "path")`).
fn importChildren(tree: astx.Tree, value: ast_mod.Node) ?[]const ast_mod.Node {
    const children = switch (tree.asUnion(value)) {
        .SExpr => |c| c,
        else => return null,
    };
    if (!isImport(tree, children)) return null;
    return children;
}

/// collectElements copies a Spore's decoded elements into an owned slice, so
/// callers can index them freely while macro expansion appends to the
/// Builder (which may reallocate the node array).
fn collectElements(alloc: std.mem.Allocator, tree: astx.Tree, root: ast_mod.Node) ![]ast_mod.Spore.Element {
    const body = tree.spore(root);
    var out: std.ArrayList(ast_mod.Spore.Element) = .empty;
    errdefer out.deinit(alloc);
    var it = astx.ElementIterator{ .tree = tree, .spore = body };
    while (it.next()) |elem| try out.append(alloc, elem);
    return out.toOwnedSlice(alloc);
}

/// Binding is one compile-time name a caller seeds into a script's scope, as
/// if it were imported from a package: a name and the mycelium value it
/// resolves to. A type alias is an AnyValue whose dynamic type is an AnyType
/// (the same shape a `(T ...)` definition produces), so `resolveTypeSym`
/// unwraps it back into a type.
pub const Binding = struct {
    name: []const u8,
    value: myc.AnyValue,
};

/// Expected maps an exported symbol name to the type its value must have.
/// The empty name constrains the package's single unassigned expression. A
/// name absent from the map is unconstrained; constrained symbols must be
/// exported (or be the main), and a value that does not conform is a compile
/// error.
pub const Expected = struct {
    entries: []const Entry = &.{},

    pub const Entry = struct {
        name: []const u8,
        ty: myc.AnyType,
    };

    pub fn get(self: Expected, name: []const u8) ?myc.AnyType {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.name, name)) return e.ty;
        }
        return null;
    }
};

/// MVM is the compiler's interface to a Mycelium VM: the one operation
/// constant folding and macro expansion need. The type lives in codegen (a
/// Gen holds one so macro expansion can evaluate a macro function mid
/// compile); this alias keeps the compiler's public name. The compiler never
/// imports mvm; a Session supplies a LocalEval that drives the VM in-process,
/// and the spore executor a RemoteEval that routes each eval through a
/// cacheable mvm.eval job.
pub const MVM = codegen.MVM;

pub const Compiler = struct {
    const Self = @This();
    /// allocator backs the compiler's own long-lived state; the arena backs
    /// the type descriptors and other data that must outlive the compile call
    /// (Gen and file-scope allocations). The arena is heap-allocated so its
    /// allocator stays valid however this struct is moved; both are released
    /// by deinit.
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    builder: astx.Builder,
    preamble: []const u8,
    /// mvm is the VM the compiler constant-folds against. It is borrowed from
    /// the caller and must outlive the Compiler.
    mvm: MVM,
    /// imports maps raw import paths to the packages already compiled for them.
    /// The map (and its backing storage) is owned by the caller and must
    /// outlive the Compiler.
    imports: ImportMap,
    /// bindings are compile-time names seeded into every file scope before
    /// its passes run. They are borrowed from the caller, which owns them for
    /// the compile's duration.
    bindings: []const Binding = &.{},
    /// embeds are the package's `#embedFile` contents, loaded by the caller
    /// (the Session) and carried into every file scope so codegen can lower
    /// `#embedFile` to a String constant. Borrowed for the compile's
    /// duration.
    embeds: EmbedTable = .{},
    /// expected constrains exported symbols (and the main, under the empty
    /// name) to the given types. Borrowed from the caller for the compile's
    /// duration.
    expected: Expected = .{},
    /// preamble_scope is the (empty) file scope a function macro declared in
    /// the preamble resolves against: the preamble has no imports, and its
    /// defs resolve as builtins.
    preamble_scope: FileScope,
    /// ro is the current compilation's read side of the store; Gen uses it
    /// to size craft exemplars. Set at the start of compile/compileSnippet.
    ro: stores.RO = undefined,
    /// analyzer is the compilation's program-analysis cache: every emitted
    /// program is validated through it, so a program compiled more than once
    /// (e.g. an imported package) is analyzed only once.
    analyzer: myc.Analyzer,

    pub fn init(allocator: std.mem.Allocator, preamble_text: []const u8, imports: ImportMap, mvm: MVM) !Self {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        return .{
            .allocator = allocator,
            .arena = arena,
            .builder = astx.Builder.init(allocator),
            .preamble = preamble_text,
            .imports = imports,
            .mvm = mvm,
            .analyzer = myc.Analyzer.init(allocator),
            .preamble_scope = FileScope.init(arena.allocator()),
        };
    }

    pub fn deinit(self: *Self) void {
        self.builder.deinit();
        self.analyzer.deinit();
        self.preamble_scope.deinit();
        self.arena.deinit();
        self.allocator.destroy(self.arena);
    }

    fn treeView(self: *const Self) astx.Tree {
        return self.builder.tree();
    }

    /// parseInto parses `name`'s `source` into the Builder's unified tree and
    /// moves the parser's diagnostics into the caller's Diagnostics.
    fn parseInto(self: *Self, name: []const u8, source: []const u8, diags: *Diagnostics) !ast_mod.Node {
        var list: std.ArrayList(Diagnostic) = .empty;
        defer list.deinit(self.allocator);
        const root = try self.builder.addSource(name, source, &list);
        for (list.items) |d| try diags.append(d.msg, d.beg, d.end);
        return root;
    }

    // Compile parses the package files and produces a marshallable Package
    // whose NS maps each symbol to its value. Package data is written to `wo`
    // and temporary state uses the Compiler's allocator. Errors are collected
    // into `diags`; a failed definition or directive is recorded and the rest
    // of the package still compiles. `expected` constrains exported symbols
    // (and, under the empty name, the package's single unassigned expression).
    // A one-file package is a script: its entrypoint is that file's single
    // unassigned expression.
    pub fn compile(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, files: FileSlice, expected: Expected, diags: *Diagnostics) !Package {
        self.ro = ro;
        self.expected = expected;
        const diag_start = diags.count();
        defer self.resolveDiags(diags, diag_start) catch {};
        // The preamble has no imports, but a macro defined there may expand
        // to an `#embedFile`, so it carries the package's embed table too.
        self.preamble_scope.embeds = self.embeds;
        // The package files must be sorted by name and each name must be a single
        // path element (no slashes), so the source Segment stays flat.
        for (files, 0..) |file, i| {
            if (std.mem.indexOfScalar(u8, file.name, '/') != null) {
                return error.NestedFileName;
            }
            if (i > 0 and std.mem.order(u8, files[i - 1].name, file.name) != .lt) {
                return error.UnsortedFileSlice;
            }
        }

        // Build a source tree of the files passed to compile.
        var src_writer = try wantfs.Writer.init(self.allocator, wo);
        defer src_writer.deinit();
        for (files) |file| {
            try src_writer.putFile(io, file.name, 0o100664, file.contents);
        }

        var ast_index: AstIndex = .{};
        defer ast_index.deinit(self.allocator);
        var values_index: ValueIndex = .{};
        defer values_index.deinit(self.allocator);
        // builtins are functions available to bodies but not exported in the
        // package's namespace.
        var builtins: ValueIndex = .{};
        defer builtins.deinit(self.allocator);
        var ctx: CompileCtx = .{};
        defer ctx.deinit(self.allocator);
        // test_names accumulates the prefixed names of the package's
        // `(test ...)` directives, in declaration order. Each name also keys
        // the test's Proc in values_index, so buildNS emits it into the
        // package namespace and a runner can look it up by name.
        var test_names: std.ArrayList([]const u8) = .empty;
        defer test_names.deinit(self.allocator);
        // exported is the set of symbols a body wrote with `.name = value`
        // labels (plus every `test/` entry): only these land in the package's
        // namespace.
        var exported: std.StringHashMapUnmanaged(void) = .empty;
        defer exported.deinit(self.allocator);
        // def_order records each top-level definition's name and source
        // range, in declaration order, for the unused-local check.
        var def_order: std.ArrayList(DefName) = .empty;
        defer def_order.deinit(self.allocator);

        // Parse the preamble once; its nodes stay in the Builder for the whole
        // compile, so preamble macros (whose definitions reference the
        // preamble's nodes directly) stay valid.
        var preamble_diags = Diagnostics.init(std.heap.ArenaAllocator.init(self.allocator));
        defer preamble_diags.deinit();
        const preamble_root = try self.parseInto("<preamble>", self.preamble, &preamble_diags);
        try ctx._asts.append(self.allocator, preamble_root);

        // macro_index resolves Symbols to compile-time macros. It is seeded
        // from the preamble's `X = (#fnr ...)` / `X = (#macro ...)` declarations, so preamble
        // macros are available globally, then extended by package files. Keys
        // are slices into the embedded preamble or package source, so they are
        // not owned.
        var macro_index = try self.collectPreambleMacros(io, wo, ro, self.allocator, preamble_root);
        defer macro_index.deinit();

        // zctx caches runtime-derived mycelium type descriptors for this
        // compile's store, so each distinct type (e.g. each Proc arity) has
        // its descriptor closure derived and posted once.
        var zctx = zmyc.Ctx.init(self.allocator, wo);
        defer zctx.deinit();

        // Parse every file first, keeping each file's root and scope alive
        // across both passes. The collect pass gathers def names and resolves
        // import bindings; the compile pass lowers def values. Splitting the
        // passes lets a file reference a type or macro defined in a later file
        // of the same package.
        var file_scopes: std.ArrayList(FileScope) = .empty;
        defer {
            for (file_scopes.items) |*s| s.deinit();
            file_scopes.deinit(self.allocator);
        }

        for (files) |file| {
            // Parse errors are recovered and collected into `diags`; the
            // (partial) tree is still compiled so later definitions survive.
            const root = try self.parseInto(file.name, file.contents, diags);
            try ctx._asts.append(self.allocator, root);

            // Each file has its own scope holding the aliases dumped into it
            // by its import bindings (e.g. `bits.B8` -> bits package's B8) and
            // the caller's bindings (e.g. the WANT preamble's Ctx/FS/LATEST).
            var scope = FileScope.init(self.allocator);
            scope.embeds = self.embeds;
            for (self.bindings) |b| try scope.put(b.name, b.value);
            try file_scopes.append(self.allocator, scope);
        }

        // Every parsed LUT is validated before lowering, so duplicate keys
        // and misplaced catch-alls are diagnosed even in unused defs, macro
        // templates, and nested case lists.
        for (ctx._asts.items) |root| {
            try checkLUTs(diags, self.treeView(), root);
        }

        // Pass 1 (collect): gather every def's name/AST and resolve import
        // bindings, so cross-file references resolve regardless of file order.
        for (ctx._asts.items[1..], 0..) |root, i| {
            try self.applyPass(io, wo, ro, &zctx, diags, &file_scopes.items[i], &ast_index, &values_index, &builtins, &macro_index, &exported, &def_order, &test_names, .collect, root);
        }

        // Pass 2 (compile): lower each def's value into the package namespace
        // in dependency order, so a def may read another def defined later in
        // the same file or in a later file (e.g. build.sp calling job.sp's
        // spawn/await, or a constant aliasing one declared below it). Types
        // and macros are already order-independent from pass 1. Then the
        // non-def statements — test directives and discarded expressions —
        // run against the fully lowered values.
        try self.lowerDefs(io, wo, ro, &zctx, diags, file_scopes.items, ctx._asts.items[1..], &ast_index, &values_index, &builtins, &macro_index, &exported, &def_order);
        for (ctx._asts.items[1..], 0..) |root, i| {
            try self.applyNonDefPass(io, wo, &zctx, diags, &file_scopes.items[i], &ast_index, &values_index, &builtins, &macro_index, &test_names, root);
        }

        // A top-level local must be read at least once. Uses are collected
        // syntactically (every Symbol reference and every import qualifier
        // in the package's sources), then each non-exported definition that
        // no reference names is diagnosed. test/ entries are exempt.
        try self.checkTopLevelLocals(diags, &ast_index, &exported, &def_order, ctx._asts.items[1..]);

        // The entrypoint is stored in the namespace under the empty key "",
        // from where Package.main loads it. It is the package's single
        // unassigned top-level expression: a constant becomes its own value,
        // and an SExpr becomes a Lazy (so the consumer decides when to run
        // it).
        const main_av = try self.resolveMain(&zctx, io, wo, diags, &values_index, &builtins, &macro_index, ctx._asts.items[1..], file_scopes.items, &ast_index);

        // files records the compiled package's source files and their newline
        // offsets. The metadata is allocated in the compiler's arena; callers
        // that outlive the Compiler (the Compilation service) clone it.
        const package_arena = self.arena.allocator();
        const src_files = try package_arena.alloc(Package.File, files.len);
        for (files, 0..) |file, i| {
            var count: usize = 0;
            for (file.contents) |ch| {
                if (ch == '\n') count += 1;
            }
            const newlines = try package_arena.alloc(u32, count);
            var n: usize = 0;
            for (file.contents, 0..) |ch, off| {
                if (ch == '\n') {
                    newlines[n] = @intCast(off);
                    n += 1;
                }
            }
            src_files[i] = .{
                .name = try package_arena.dupe(u8, file.name),
                .newlines = newlines,
                .contents = try package_arena.dupe(u8, file.contents),
            };
        }

        const pkg = Package{
            .ns = try buildNS(io, wo, self.allocator, &values_index, main_av, &exported),
            .files = src_files,
        };
        // The test names are owned by test_names (values_index borrows them as
        // keys, but frees only the key array, not the strings).
        for (test_names.items) |name| self.allocator.free(name);
        return pkg;
    }

    /// resolveDiags turns the raw unified-buffer offsets of diagnostics added
    /// during this compile into source-table indices and line/column ranges.
    fn resolveDiags(self: *Self, diags: *Diagnostics, start: usize) !void {
        var i = start;
        while (i < diags.items.items.len) : (i += 1) {
            const d = &diags.items.items[i];
            const loc = self.builder.locate(d.beg, d.end);
            const file_idx = try diags.addFile(loc.name, loc.contents);
            d.file = file_idx;
            d.line_beg = loc.line_beg;
            d.col_beg = loc.col_beg;
            d.line_end = loc.line_end;
            d.col_end = loc.col_end;
        }
    }

    /// applyPass runs the collect or compile half over one file's top-level
    /// elements.
    fn applyPass(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, zctx: *zmyc.Ctx, diags: *Diagnostics, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, builtins: *ValueIndex, macro_index: *MacroIndex, exported: *std.StringHashMapUnmanaged(void), def_order: *std.ArrayList(DefName), test_names: *std.ArrayList([]const u8), phase: Phase, root: ast_mod.Node) !void {
        const elems = try collectElements(self.allocator, self.treeView(), root);
        defer self.allocator.free(elems);
        for (elems) |elem| switch (elem) {
            .loose => |node| {
                if (isDirective(self.treeView(), node)) {
                    try self.applyDirective(io, wo, zctx, diags, scope, ast_index, values_index, builtins, macro_index, test_names, phase, node);
                }
            },
            .bind => |b| {
                const spans = self.treeView().diagBindSpan(b.label, b.value);
                self.applyAssign(io, wo, ro, zctx, diags, scope, ast_index, values_index, builtins, macro_index, exported, def_order, phase, b) catch |e| try errors.recordErr(diags, e, spans[0], spans[1]);
            },
        };
    }

    /// lowerDefs lowers every top-level definition of the package in
    /// dependency order: a def whose value reads another def is lowered after
    /// it, regardless of source or file order. Types and macros are already
    /// order-independent from the collect pass, but a def's *value* — a
    /// constant, a Proc, a type-alias descriptor — must exist in the values
    /// index before another def's value can read it. Declaration order breaks
    /// ties, so a package with no value dependencies keeps its order. On a
    /// dependency cycle the remaining defs are lowered in declaration order
    /// (their forward references then fail as undefined, as before).
    fn lowerDefs(
        self: *Self,
        io: std.Io,
        wo: stores.WO,
        ro: stores.RO,
        zctx: *zmyc.Ctx,
        diags: *Diagnostics,
        file_scopes: []FileScope,
        roots: []const ast_mod.Node,
        ast_index: *AstIndex,
        values_index: *ValueIndex,
        builtins: *ValueIndex,
        macro_index: *MacroIndex,
        exported: *std.StringHashMapUnmanaged(void),
        def_order: *std.ArrayList(DefName),
    ) !void {
        const alloc = self.allocator;
        const tree = self.treeView();

        // Gather the package's defs in declaration order: file order, then
        // source order within each file. Imports and discards are not defs.
        const DefEntry = struct { file: usize, bind: ast_mod.Bind };
        var entries: std.ArrayListUnmanaged(DefEntry) = .empty;
        defer entries.deinit(alloc);
        for (roots, 0..) |root, fi| {
            const elems = try collectElements(alloc, tree, root);
            defer alloc.free(elems);
            for (elems) |elem| switch (elem) {
                .bind => |b| {
                    if (importChildren(tree, b.value) != null) continue;
                    switch (tree.labelKind(b.label)) {
                        .local, .@"export" => try entries.append(alloc, .{ .file = fi, .bind = b }),
                        else => {},
                    }
                },
                .loose => {},
            };
        }

        // name -> entry, for the dependency edges below.
        var index: std.StringHashMapUnmanaged(usize) = .empty;
        defer index.deinit(alloc);
        for (entries.items, 0..) |e, i| try index.put(alloc, tree.labelName(e.bind.label), i);

        // rev[j] lists the entries whose value reads def j: the in-degrees to
        // decrement when j is lowered. indeg[i] is how many defs entry i must
        // follow.
        var rev: std.ArrayListUnmanaged(std.ArrayListUnmanaged(usize)) = .empty;
        defer {
            for (rev.items) |*r| r.deinit(alloc);
            rev.deinit(alloc);
        }
        for (0..entries.items.len) |_| try rev.append(alloc, .empty);
        const indeg = try alloc.alloc(usize, entries.items.len);
        defer alloc.free(indeg);
        @memset(indeg, 0);
        for (entries.items, 0..) |e, i| {
            var refs = try collectDefRefNames(alloc, tree, e.bind.value);
            defer refs.deinit(alloc);
            var it = refs.keyIterator();
            while (it.next()) |name| {
                const j = index.get(name.*) orelse continue;
                if (j == i) continue;
                try rev.items[j].append(alloc, i);
                indeg[i] += 1;
            }
        }

        // Stable topological order: repeatedly lower the lowest-numbered
        // entry whose dependencies are all lowered.
        const emitted = try alloc.alloc(bool, entries.items.len);
        defer alloc.free(emitted);
        @memset(emitted, false);
        var remaining: usize = entries.items.len;
        while (remaining > 0) {
            var pick: ?usize = null;
            for (0..entries.items.len) |i| {
                if (!emitted[i] and indeg[i] == 0) {
                    pick = i;
                    break;
                }
            }
            if (pick == null) {
                // A cycle: lower the rest in declaration order.
                for (0..entries.items.len) |i| {
                    if (emitted[i]) continue;
                    emitted[i] = true;
                    remaining -= 1;
                    try self.lowerOneDef(io, wo, ro, zctx, diags, &file_scopes[entries.items[i].file], ast_index, values_index, builtins, macro_index, exported, def_order, entries.items[i].bind);
                }
                break;
            }
            const k = pick.?;
            emitted[k] = true;
            remaining -= 1;
            try self.lowerOneDef(io, wo, ro, zctx, diags, &file_scopes[entries.items[k].file], ast_index, values_index, builtins, macro_index, exported, def_order, entries.items[k].bind);
            for (rev.items[k].items) |dependent| indeg[dependent] -= 1;
        }
    }

    /// lowerOneDef lowers one top-level definition with its own file's scope,
    /// recording a failure at the bind's source range.
    fn lowerOneDef(
        self: *Self,
        io: std.Io,
        wo: stores.WO,
        ro: stores.RO,
        zctx: *zmyc.Ctx,
        diags: *Diagnostics,
        scope: *FileScope,
        ast_index: *AstIndex,
        values_index: *ValueIndex,
        builtins: *ValueIndex,
        macro_index: *MacroIndex,
        exported: *std.StringHashMapUnmanaged(void),
        def_order: *std.ArrayList(DefName),
        b: ast_mod.Bind,
    ) !void {
        const spans = self.treeView().diagBindSpan(b.label, b.value);
        const before = diags.count();
        self.applyAssign(io, wo, ro, zctx, diags, scope, ast_index, values_index, builtins, macro_index, exported, def_order, .compile, b) catch |e| {
            // The failed value may already have recorded a diagnostic at the
            // failing node; only record the generic error when it did not.
            if (diags.count() > before) return;
            try errors.recordErr(diags, e, spans[0], spans[1]);
        };
    }

    /// applyNonDefPass runs the compile-phase statements that are not defs:
    /// directives (tests) and discarded expressions. Definitions were lowered
    /// separately in dependency order (see lowerDefs); import bindings and type
    /// defs have no runtime statement, and a file's unassigned expression is
    /// the entrypoint, resolved after this pass.
    fn applyNonDefPass(self: *Self, io: std.Io, wo: stores.WO, zctx: *zmyc.Ctx, diags: *Diagnostics, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, builtins: *ValueIndex, macro_index: *MacroIndex, test_names: *std.ArrayList([]const u8), root: ast_mod.Node) !void {
        const elems = try collectElements(self.allocator, self.treeView(), root);
        defer self.allocator.free(elems);
        for (elems) |elem| switch (elem) {
            .loose => |node| {
                if (isDirective(self.treeView(), node)) {
                    try self.applyDirective(io, wo, zctx, diags, scope, ast_index, values_index, builtins, macro_index, test_names, .compile, node);
                }
            },
            .bind => |b| {
                if (self.treeView().labelKind(b.label) != .discard) continue;
                const spans = self.treeView().diagSpan(b.value);
                _ = self.toAnyValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, b.value, ast_index) catch |e| {
                    try errors.recordErr(diags, e, spans[0], spans[1]);
                };
            },
        };
    }

    /// applyDirective runs a single top-level directive. A failed directive is
    /// recorded in `diags` and does not abort the compile, so the rest of the
    /// file still compiles; only fatal errors (OOM) propagate.
    fn applyDirective(self: *Self, io: std.Io, wo: stores.WO, zctx: *zmyc.Ctx, diags: *Diagnostics, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, builtins: *ValueIndex, macro_index: *MacroIndex, test_names: *std.ArrayList([]const u8), phase: Phase, node: ast_mod.Node) !void {
        const spans = self.treeView().diagSpan(node);
        self.runDirective(io, wo, zctx, diags, scope, ast_index, values_index, builtins, macro_index, test_names, phase, node) catch |e| {
            try errors.recordErr(diags, e, spans[0], spans[1]);
        };
    }

    /// applyAssign runs a top-level assignment statement. The label's kind
    /// selects the behavior: an import binding requires a plain local
    /// label (imports bind a read-only qualifier); `_` compiles the value
    /// and discards it; `.sym` defines an exported symbol; a plain symbol
    /// defines a local (resolvable package-wide, but filtered from the
    /// final namespace). Any other qualified label is an error. A failure
    /// is recorded in `diags` at the value's range.
    fn applyAssign(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, zctx: *zmyc.Ctx, diags: *Diagnostics, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, builtins: *const ValueIndex, macro_index: *MacroIndex, exported: ?*std.StringHashMapUnmanaged(void), def_order: ?*std.ArrayList(DefName), phase: Phase, b: ast_mod.Bind) !void {
        const tree = self.treeView();
        if (importChildren(tree, b.value)) |children| {
            if (phase != .collect) return;
            // Only a plain local symbol can name an import binding.
            switch (tree.asUnion(b.label)) {
                .Symbol => |sym| try self.applyImport(io, wo, ro, scope, ast_index, sym, children),
                else => return error.ImportNotExportable,
            }
            return;
        }
        switch (tree.labelKind(b.label)) {
            .qualifier_error => return error.ExportQualifier,
            .discard => {
                // `_` compiles the value for its effects and binds nothing:
                // it names no package symbol.
                if (phase != .compile) return;
                const spans = tree.diagSpan(b.value);
                _ = self.toAnyValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, b.value, ast_index) catch |e| {
                    try errors.recordErr(diags, e, spans[0], spans[1]);
                };
            },
            .local, .@"export" => {
                const name = tree.labelName(b.label);
                if (tree.labelKind(b.label) == .@"export" and phase == .collect) {
                    if (exported) |ex| try ex.put(self.allocator, name, {});
                }
                switch (phase) {
                    .collect => {
                        // A def may not share a name with a package binding in
                        // this file; the import was collected earlier in
                        // source order.
                        if (scope.hasPackage(name)) return error.DuplicateSymbol;
                        const spans = tree.diagBindSpan(b.label, b.value);
                        try self.collectDefName(io, wo, ro, self.allocator, ast_index, macro_index, def_order.?, scope, name, b.value, spans[0], spans[1]);
                    },
                    .compile => try self.compileDefName(zctx, io, wo, self.allocator, diags, ast_index, values_index, builtins, macro_index, scope, name, b.value),
                }
            },
        }
    }

    /// applyImport resolves one `sym = (#import "path")` binding: `sym` must
    /// not already name a package in this file or a def in the package, then
    /// the package is fetched and its exported symbols are dumped into the file
    /// scope as `{sym}.{symbol}`.
    fn applyImport(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, scope: *FileScope, ast_index: *AstIndex, sym: []const u8, children: []const ast_mod.Node) !void {
        // The label is always a regular Symbol by grammar: assignments are
        // only formed when a Symbol is followed by `=`.
        if (scope.hasPackage(sym) or ast_index.contains(sym)) return error.DuplicateSymbol;
        _ = wo;
        const pkgpath = try importPath(self.allocator, self.treeView(), children);
        defer self.allocator.free(pkgpath);
        const pkg = self.imports.get(pkgpath) orelse return error.ImportNotFound;
        try scope.addPackage(sym);
        try self.dumpPackage(io, ro, scope, sym, pkg);
    }

    fn runDirective(self: *Self, io: std.Io, wo: stores.WO, zctx: *zmyc.Ctx, diags: *Diagnostics, scope: *FileScope, ast_index: *AstIndex, values_index: *ValueIndex, builtins: *ValueIndex, macro_index: *MacroIndex, test_names: *std.ArrayList([]const u8), phase: Phase, node: ast_mod.Node) anyerror!void {
        switch (self.treeView().asUnion(node)) {
            .Newline, .Comment => return,
            .SExpr => |children| {
                // A directive is a primitive at the head of an SExpr; any
                // other head is not a directive.
                const prim = resolveHeadPrim(self.treeView(), children) orelse {
                    // A `#name` head that resolves to no primitive names an
                    // unknown primitive: a semantic error, not a directive
                    // error. Any other unrecognized head is not a directive.
                    // The compile pass only lowers defs; these errors were
                    // already reported in the collect pass.
                    if (phase == .compile) return;
                    if (children.len > 0 and children[0].tag == .Prim) return error.UnknownPrim;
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
        _ = self;
        var seen = std.StringHashMap(void).init(alloc);
        defer seen.deinit();
        var out: std.ArrayList([]const u8) = .empty;
        defer out.deinit(alloc);

        var builder = astx.Builder.init(alloc);
        defer builder.deinit();
        var parse_diags: std.ArrayList(Diagnostic) = .empty;
        defer parse_diags.deinit(alloc);

        for (package) |file| {
            const root = try builder.addSource(file.name, file.contents, &parse_diags);
            const tree = builder.tree();
            const elems = try collectElements(alloc, tree, root);
            defer alloc.free(elems);
            for (elems) |elem| {
                const value = switch (elem) {
                    .loose => continue,
                    .bind => |b| b.value,
                };
                const children = importChildren(tree, value) orelse continue;
                // A malformed import is reported by the compile pass; skip it
                // here so the dependency scan does not fail spuriously.
                const pkgpath = importPath(alloc, tree, children) catch continue;
                if (seen.contains(pkgpath)) {
                    alloc.free(pkgpath);
                    continue;
                }
                errdefer alloc.free(pkgpath);
                try seen.put(pkgpath, {});
                try out.append(alloc, pkgpath);
            }
        }
        return out.toOwnedSlice(alloc);
    }

    // scanEmbeds returns the unique raw paths named by `(#embedFile "path")`
    // and `(#embedFiles "dir")` forms anywhere in `package`, in no particular
    // order. Unlike an import (a file-scope assignment), an embed is an
    // ordinary expression that may appear in any value position, so the whole
    // AST is walked. Only well-formed forms contribute a path; a malformed one
    // is reported by the compile pass. An `#embedFiles` directory is returned
    // prefixed with EMBED_FILES_TAG, so the Session knows to read a directory
    // instead of a file (and the two kinds cannot collide). The returned
    // strings and slice are owned by `alloc`.
    pub fn scanEmbeds(self: *Self, alloc: std.mem.Allocator, package: FileSlice) ![][]const u8 {
        _ = self;
        var seen = std.StringHashMap(void).init(alloc);
        defer seen.deinit();
        var out: std.ArrayList([]const u8) = .empty;
        defer out.deinit(alloc);

        var builder = astx.Builder.init(alloc);
        defer builder.deinit();
        var parse_diags: std.ArrayList(Diagnostic) = .empty;
        defer parse_diags.deinit(alloc);

        const Ctx = struct {
            alloc: std.mem.Allocator,
            tree: astx.Tree,
            seen: *std.StringHashMap(void),
            out: *std.ArrayList([]const u8),

            fn walk(c: *@This(), node: ast_mod.Node) anyerror!void {
                switch (c.tree.asUnion(node)) {
                    .SExpr => |children| {
                        if (resolveHeadPrim(c.tree, children)) |p| {
                            if ((p == .embedFile or p == .embedFiles) and children.len == 2 and children[1].tag == .String) {
                                const raw = try c.tree.stringValue(c.alloc, children[1]);
                                defer c.alloc.free(raw);
                                const path = if (p == .embedFiles)
                                    try std.mem.concat(c.alloc, u8, &.{ EMBED_FILES_TAG, raw })
                                else
                                    try c.alloc.dupe(u8, raw);
                                if (c.seen.contains(path)) {
                                    c.alloc.free(path);
                                } else {
                                    try c.seen.put(path, {});
                                    try c.out.append(c.alloc, path);
                                }
                            }
                        }
                        for (children) |ch| try c.walk(ch);
                    },
                    .Tuple => |children| for (children) |ch| try c.walk(ch),
                    .Array => |children| for (children) |ch| try c.walk(ch),
                    .ColonPair => |pair| {
                        try c.walk(pair[0]);
                        try c.walk(pair[1]);
                    },
                    .LUT => |cases| for (cases) |case| {
                        try c.walk(case[0]);
                        try c.walk(case[1]);
                    },
                    .Inputs => |rows| for (rows) |pair| {
                        try c.walk(pair[0]);
                        try c.walk(pair[1]);
                    },
                    .Lambda => |lambda| {
                        try c.walk(lambda.input);
                        try c.walk(lambda.out_type);
                        try c.walk(lambda.body);
                    },
                    .Lazy => |lazy| {
                        try c.walk(lazy.out_type);
                        try c.walk(lazy.body);
                    },
                    .Quote => |quote| try c.walk(quote.body),
                    .Spore => |body| {
                        var it = astx.ElementIterator{ .tree = c.tree, .spore = body };
                        while (it.next()) |elem| switch (elem) {
                            .bind => |b| try c.walk(b.value),
                            .loose => |expr| try c.walk(expr),
                        };
                    },
                    else => {},
                }
            }
        };
        var ctx = Ctx{ .alloc = alloc, .tree = builder.tree(), .seen = &seen, .out = &out };
        for (package) |file| {
            const root = try builder.addSource(file.name, file.contents, &parse_diags);
            // Re-take the tree: addSource may reallocate the node array.
            ctx.tree = builder.tree();
            try ctx.walk(root);
        }
        return out.toOwnedSlice(alloc);
    }

    pub fn compileSnippet(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, source: []const u8, diags: *Diagnostics) !Package {
        const pkg = [_]File{.{ .name = "", .contents = source }};
        return self.compile(io, wo, ro, pkg[0..], .{}, diags);
    }

    /// DefName is one top-level definition's name and source range, recorded in
    /// the collect pass for the unused-local check.
    const DefName = struct {
        name: []const u8,
        beg: u32,
        end: u32,
    };

    /// checkTopLevelLocals diagnoses every non-exported top-level definition
    /// that no reference names: a package body's locals must each be used at
    /// least once (exports are exempt). `def_order` carries each definition's
    /// name and range from the collect pass; `roots` are the package's files.
    fn checkTopLevelLocals(self: *Self, diags: *Diagnostics, ast_index: *const AstIndex, exported: *const std.StringHashMapUnmanaged(void), def_order: *const std.ArrayList(DefName), roots: []const ast_mod.Node) !void {
        _ = ast_index;
        var used = try collectUsedNames(self.allocator, self.treeView(), roots);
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

    /// collectPreambleMacros records every `X = (#fnr ...)` or `X = (#macro ...)` assignment of
    /// the preamble as X -> define, so preamble macros (e.g. the `Maybe` type
    /// constructor) are available globally before any package file is
    /// compiled. The returned definitions reference the preamble's nodes
    /// directly, and the Builder keeps them alive.
    fn collectPreambleMacros(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, alloc: std.mem.Allocator, root: ast_mod.Node) !MacroIndex {
        var table: MacroIndex = .init(alloc);

        const tree = self.treeView();
        const elems = try collectElements(alloc, tree, root);
        defer alloc.free(elems);
        // The preamble's defs are not in the package AstIndex (they resolve as
        // builtins), so a function macro there can only use a lambda literal.
        var empty_index: AstIndex = .{};
        for (elems) |elem| {
            const b = switch (elem) {
                .bind => |b| b,
                .loose => continue,
            };
            // Only `#fnr`/`#macro` values are macro definitions.
            const prim: Prim = switch (tree.asUnion(b.value)) {
                .SExpr => |c| if (c.len > 0) (resolveHeadPrim(tree, c) orelse continue) else continue,
                else => continue,
            };
            const md: MacroDef = switch (prim) {
                .fnr => .{ .fnr = try fnrDefn(self.arena.allocator(), tree, b.value) },
                .macro => .{ .func = try macroFnDefn(alloc, io, wo, ro, tree, &self.preamble_scope, &empty_index, b.value) },
                else => continue,
            };
            try table.put(tree.labelName(b.label), md);
        }
        return table;
    }

    /// collectDefName gathers one definition (from a top-level assignment)
    /// in the collect pass. The definition's name and range are recorded in
    /// `def_order` for the unused-local check, and `scope` — the declaring
    /// file's scope — rides along so the definition's AST resolves against
    /// the imports its own file bound.
    fn collectDefName(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, alloc: std.mem.Allocator, ast_index: *AstIndex, macro_index: *MacroIndex, def_order: *std.ArrayList(DefName), scope: *const FileScope, name: []const u8, value: ast_mod.Node, beg: u32, end: u32) anyerror!void {
        if (ast_index.contains(name)) {
            return error.DuplicateSymbol;
        }
        // A definition whose value is a syntactic macro call (e.g. a type
        // alias `.M = (Maybe B32)`) is stored expanded. resolveTypeSym
        // rebuilds a type alias by re-evaluating its def AST, and that path
        // has no macro index, so an unexpanded macro there would fail and the
        // alias would silently fall back to AnyValue at every use site.
        // Macro *definitions* (`#fnr`/`#macro`) are left untouched.
        const treeBefore = self.treeView();
        const prim: ?Prim = switch (treeBefore.asUnion(value)) {
            .SExpr => |c| resolveHeadPrim(treeBefore, c),
            else => null,
        };
        const is_macro_def = if (prim) |p| (p == .fnr or p == .macro) else false;
        var stored = value;
        if (!is_macro_def) {
            const expanded = sc.expandMacroSyntax(&self.builder, macro_index, value) catch |e| switch (e) {
                // Expansion failure (a function macro needing the compiler
                // MVM, a wrong-arity call that the compile phase diagnoses, a
                // non-AST macro parameter, ...) leaves the node unexpanded;
                // the normal path reports it. OOM is fatal.
                error.OutOfMemory => return e,
                else => null,
            };
            if (expanded) |e| stored = e;
        }
        try ast_index.put(alloc, name, .{ .node = stored, .scope = scope });
        try def_order.append(alloc, .{ .name = name, .beg = beg, .end = end });

        // A value whose SExpr head resolves to `#fnr` or `#macro` defines a
        // compile-time macro: it is validated, stored in the macro table, and
        // dropped from the runtime namespace (a macro has no runtime
        // representation).
        const tree = self.treeView();
        const md: MacroDef = switch (prim orelse return) {
            .fnr => .{ .fnr = try fnrDefn(self.arena.allocator(), tree, value) },
            .macro => .{ .func = try macroFnDefn(alloc, io, wo, ro, tree, scope, ast_index, value) },
            else => return,
        };
        try macro_index.put(name, md);
    }

    /// compileDefName lowers one definition (from a top-level assignment) into
    /// the package namespace.
    fn compileDefName(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, diags: *Diagnostics, ast_index: *AstIndex, values_index: *ValueIndex, builtins: *const ValueIndex, macro_index: *MacroIndex, scope: *const FileScope, name: []const u8, value: ast_mod.Node) anyerror!void {
        // A macro has no runtime representation; it was collected in the
        // first pass and is skipped here.
        const tree = self.treeView();
        const is_macro = switch (tree.asUnion(value)) {
            .SExpr => |c| blk: {
                const p = resolveHeadPrim(tree, c) orelse break :blk false;
                break :blk p == .fnr or p == .macro;
            },
            else => false,
        };
        if (is_macro) return;

        const expected_at = self.expected.get(name);
        // Resolve through the definition's symbol so implicit recursive type
        // aliases are closed with a Tree binder rooted at this definition.
        const resolved = sc.resolveTypeSym(self.arena.allocator(), io, wo, self.ro, scope, ast_index, tree, name);
        const any_val = if (resolved) |ty| blk: {
            // A type alias: export the symbol as a value whose dynamic type is an
            // AnyType wrapping the resolved descriptor, so a package that imports
            // this one can reference `{pkg}.{name}` in a type position (see
            // resolveTypeSym). The descriptor is resolved from the page allocator:
            // only the posted descriptor kept inside the value survives.
            const at = try anyTypeFor(io, wo, ty);
            break :blk try zmyc.makeAnyValueCtx(zctx, myc.AnyType, io, at);
        } else |_| try self.compileValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, value, ast_index, expected_at);
        try values_index.put(alloc, name, any_val);
    }

    /// addTest registers a `(test ...)` directive. The directive takes exactly
    /// two arguments: a compile-time String description and a test body that
    /// evaluates to a Proc (its precise Proc[testing.T, Unit] shape is
    /// validated by the runner, not the compiler). The body's Proc is entered
    /// into the package namespace under the prefixed name `test/<description>`.
    /// The name is tracked in `test_names` so the (owned) key can be freed once
    /// the namespace is marshalled.
    fn addTest(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values: *ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, scope: *const FileScope, asts: *const AstIndex, test_names: *std.ArrayList([]const u8), nodes: []const ast_mod.Node) anyerror!void {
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
    fn resolveConstString(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values: *const ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, scope: *const FileScope, asts: *const AstIndex, node: ast_mod.Node) anyerror!?[]const u8 {
        const value = self.toAnyValue(zctx, io, wo, diags, values, builtins, macro_index, scope, node, asts) catch return null;
        return zmyc.unwrapAnyValue([]const u8, io, self.allocator, self.ro, value) catch null;
    }

    /// evalLazyAny evaluates a compiled Lazy program and returns the value it
    /// produced: an AnyValue carrying the result's own descriptor. The lazy's
    /// output descriptor rides along in the value's type, so the eval goes
    /// through the compiler's MVM interface.
    fn evalLazyAny(self: *Self, io: std.Io, wo: stores.WO, lazy_av: myc.AnyValue) anyerror!myc.AnyValue {
        const prog = try myc.load(myc.AnyProg, io, self.ro, lazy_av.ref.cast(myc.AnyProg));
        const desc = try myc.load(myc.LazyType, io, self.ro, lazy_av._type.ref.cast(myc.LazyType));
        return self.mvm.eval(io, self.allocator, self.ro, wo, .{ .prog = prog, .out = desc.out });
    }

    /// compileValue compiles one value node and returns it as a concrete
    /// AnyValue. With an expected type the value is compiled against it
    /// (coercion is allowed) and the returned AnyValue carries exactly that
    /// descriptor; without one the value takes its natural (inferred) type.
    /// The value is evaluated now, so the result is a constant in the store.
    fn compileValue(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values_index: *const ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, scope: *const FileScope, node: ast_mod.Node, asts: *const AstIndex, expected_at: ?myc.AnyType) anyerror!myc.AnyValue {
        // A Lazy is already a concrete (delayed) value: its body compiles to
        // a zero-input program wrapped as a runtime Lazy carrying the
        // annotated output type. The consumer decides when to force it.
        switch (self.treeView().asUnion(node)) {
            .Lazy => return self.compileLazyValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, node, asts),
            else => {},
        }
        // A lambda, a lookup table compiled to a proc, or a value reference
        // is already a concrete value: compile it directly so its exact
        // descriptor survives (notably a Proc's type2.data calling-convention
        // flag, which a rebuilt descriptor would drop).
        if (expected_at == null) {
            switch (self.treeView().asUnion(node)) {
                .Lambda, .Symbol, .DotPair, .LUT => return self.toAnyValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, node, asts),
                else => {},
            }
        }
        const spans = self.treeView().diagSpan(node);
        const lazy_av = try codegen.compileScriptProgramAt(self.ro, zctx, io, wo, self.arena.allocator(), diags, &self.builder, node, spans[0], spans[1], values_index, builtins, scope, macro_index, asts, expected_at, &self.analyzer, true, self.mvm);
        const got = try self.evalLazyAny(io, wo, lazy_av);
        const at = expected_at orelse return got;
        if (got._type.type2 == at.type2 and got._type.ref.cid == at.ref.cid) return got;
        // The compiler's conformance model is coarser than the AnyValue
        // descriptor equality (e.g. a Proc whose body has its own result type
        // compiled into a permissive Proc position, or Bit vs Array[Bit,1]);
        // the bits are layout-compatible, so re-tag the value with the exact
        // descriptor the caller expects.
        return .{ .ref = got.ref, ._type = at };
    }

    /// compileLazyValue compiles a parsed Lazy node (`\T { ... }`) into a
    /// runtime Lazy value. Its body becomes a zero-input program and its
    /// annotation fixes the Lazy's output descriptor, unlike compileLazy
    /// (which compiles an SExpr entry against the package's expected type).
    fn compileLazyValue(
        self: *Self,
        zctx: *zmyc.Ctx,
        io: std.Io,
        wo: stores.WO,
        diags: *Diagnostics,
        values_index: *const ValueIndex,
        builtins: *const ValueIndex,
        macro_index: *const MacroIndex,
        scope: *const FileScope,
        node: ast_mod.Node,
        asts: *const AstIndex,
    ) anyerror!myc.AnyValue {
        const lazy = self.treeView().asUnion(node).Lazy;
        const ty: ?myc.DynType = resolveType(self.arena.allocator(), io, wo, self.ro, scope, asts, self.treeView(), lazy.out_type) catch |e| switch (e) {
            error.InvalidTypeExpr => null,
            else => return e,
        };
        const expected_at: ?myc.AnyType = if (ty) |t| try anyTypeFor(io, wo, t) else null;
        const spans = self.treeView().diagSpan(node);
        return codegen.compileScriptProgramAt(self.ro, zctx, io, wo, self.arena.allocator(), diags, &self.builder, lazy.body, spans[0], spans[1], values_index, builtins, scope, macro_index, asts, expected_at, &self.analyzer, expected_at == null, self.mvm);
    }

    /// compileLazy compiles one expression node into a Lazy value. With an
    /// expected type the Lazy's output descriptor is exactly that type;
    /// without one the value is compiled by inference and erased to AnyValue
    /// (an un-inferable expression is an error).
    fn compileLazy(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values_index: *const ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, scope: *const FileScope, node: ast_mod.Node, asts: *const AstIndex, expected_at: ?myc.AnyType) anyerror!myc.AnyValue {
        const spans = self.treeView().diagSpan(node);
        return codegen.compileScriptProgramAt(self.ro, zctx, io, wo, self.arena.allocator(), diags, &self.builder, node, spans[0], spans[1], values_index, builtins, scope, macro_index, asts, expected_at, &self.analyzer, expected_at == null, self.mvm);
    }

    /// resolveMain finds the package's single unassigned top-level
    /// expression, if any, and compiles it as the package entrypoint under the
    /// empty name. A constant becomes its own value; an SExpr becomes a Lazy.
    /// A package with more than one unassigned expression records
    /// error.AmbiguousMain. `roots` and `scopes` are the package files
    /// (parallel arrays); the expression is compiled against its own file's
    /// scope.
    fn resolveMain(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values_index: *const ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, roots: []const ast_mod.Node, scopes: []const FileScope, ast_index: *const AstIndex) anyerror!?myc.AnyValue {
        var found: ?ast_mod.Node = null;
        var found_file: usize = 0;
        for (roots, 0..) |root, i| {
            const tree = self.treeView();
            const elems = try collectElements(self.allocator, tree, root);
            defer self.allocator.free(elems);
            for (elems) |elem| {
                const node = switch (elem) {
                    .bind => continue,
                    .loose => |n| n,
                };
                switch (tree.asUnion(node)) {
                    .Newline, .Comment => continue,
                    else => {},
                }
                if (isDirective(tree, node)) continue;
                if (found != null) {
                    const spans = tree.diagSpan(node);
                    try errors.recordErr(diags, error.AmbiguousMain, spans[0], spans[1]);
                    return error.CompileFailed;
                }
                found = node;
                found_file = i;
            }
        }
        const expr = found orelse return null;
        const scope = &scopes[found_file];
        const expected_at = self.expected.get("");
        const spans = self.treeView().diagSpan(expr);
        const before = diags.count();
        if (expr.tag == .SExpr) {
            return self.compileLazy(zctx, io, wo, diags, values_index, builtins, macro_index, scope, expr, ast_index, expected_at) catch |e| {
                if (diags.count() > before) return error.CompileFailed;
                try errors.recordErr(diags, e, spans[0], spans[1]);
                return error.CompileFailed;
            };
        }
        return self.compileValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, expr, ast_index, expected_at) catch |e| {
            if (diags.count() > before) return error.CompileFailed;
            try errors.recordErr(diags, e, spans[0], spans[1]);
            return error.CompileFailed;
        };
    }

    // dumpPackage unmarshals `pkg`'s namespace and aliases every symbol into
    // `scope` as `{sym}.{symbol}` -> value, where `sym` is the binding symbol
    // of the import assignment. A type alias crosses the boundary as a value
    // whose dynamic type is an AnyType (see addDef), so it is dumped here like
    // any other symbol; resolveTypeSym unwraps it back into a type.
    fn dumpPackage(self: *Self, io: std.Io, ro: stores.RO, scope: *FileScope, sym: []const u8, pkg: Package) !void {
        if (pkg.ns.len == 0) return;
        const entries = try zmyc.unmarshal([]NSEntry, self.allocator, io, ro, pkg.ns);
        defer self.allocator.free(entries);
        for (entries) |e| {
            const orig = try zmyc.unmarshal([]u8, self.allocator, io, ro, e.key);
            defer self.allocator.free(orig);
            // The empty key carries the package's main entrypoint, which is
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
    // lambda has no enclosing scope, so it never captures); a LUT compiles to
    // a Proc with both sides inferred; any other node is treated as a
    // structural literal.
    fn toAnyValue(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, diags: *Diagnostics, values_index: *const ValueIndex, builtins: *const ValueIndex, macro_index: *const MacroIndex, scope: *const FileScope, node: ast_mod.Node, asts: *const AstIndex) anyerror!myc.AnyValue {
        const tree = self.treeView();
        // A bare or qualified symbol is a reference: an imported alias, a
        // locally defined value, or a builtin. `_` is never readable, and a
        // `.sym` read (an export-namespace read) has no valid form: exports
        // are reachable as plain names.
        if (node.tag == .Symbol or node.tag == .DotPair) {
            if (node.tag == .Symbol and std.mem.eql(u8, tree.asUnion(node).Symbol, "_")) {
                return error.ReadUnderscore;
            }
            if (node.tag == .DotPair and tree.isExportDotPair(tree.asUnion(node).DotPair)) {
                return error.ReadExport;
            }
            var buf: [astx.symbol_name_buf_len]u8 = undefined;
            const s = tree.symbolName(node, &buf) orelse return error.UndefinedSymbol;
            if (scope.get(s)) |v| return v;
            if (values_index.get(s)) |v| return v;
            if (builtins.get(s)) |v| return v;
            diags.setDetail(error.UndefinedSymbol, "undefined symbol '{s}'", .{s});
            return error.UndefinedSymbol;
        }
        return switch (tree.asUnion(node)) {
            .Symbol => |s| blk: {
                if (scope.get(s)) |v| break :blk v;
                if (values_index.get(s)) |v| break :blk v;
                if (builtins.get(s)) |v| break :blk v;
                diags.setDetail(error.UndefinedSymbol, "undefined symbol '{s}'", .{s});
                return error.UndefinedSymbol;
            },
            .Lambda => try codegen.compileLambda(self.ro, zctx, io, wo, self.arena.allocator(), diags, &self.builder, node, values_index, builtins, scope, macro_index, asts, .auto, null, &self.analyzer, self.mvm),
            .LUT => try codegen.compileLut(self.ro, zctx, io, wo, self.arena.allocator(), diags, &self.builder, node, values_index, builtins, scope, macro_index, asts, &self.analyzer, null, null, self.mvm),
            else => blk: {
                // An SExpr whose head is a defined macro is expanded one level
                // and the result encoded (recursing), so `(def X (Maybe B8))`
                // resolves the macro at compile time and drops it from output.
                if (node.tag == .SExpr) {
                    if (sc.macroCall(tree, macro_index, node)) |call| {
                        const expanded: ast_mod.Node = switch (call.def) {
                            .fnr => |d| try sc.expandFnr(&self.builder, d, call.args),
                            .func => |d| try codegen.expandFuncMacro(self.ro, zctx, self.mvm, io, wo, self.allocator, diags, &self.builder, values_index, builtins, macro_index, asts, &self.analyzer, d, call.args),
                        };
                        break :blk try self.toAnyValue(zctx, io, wo, diags, values_index, builtins, macro_index, scope, expanded, asts);
                    }
                    // A `(T v)` value materializes the constant `v` carrying T's
                    // descriptor, so an assignment like `(B256 @...)` exports a
                    // properly typed constant (usable in task tables).
                    const c = tree.asUnion(node).SExpr;
                    if (c.len == 2) {
                        // A bare `#Product`/`#Sum` head is a zero-argument
                        // type constructor, not a type application.
                        const bare_ctor = c[0].tag == .Prim and switch (primFromName(tree.asUnion(c[0]).Prim) orelse .apply) {
                            .Product, .Sum => true,
                            else => false,
                        };
                        if (!bare_ctor) {
                            const ty = resolveType(self.arena.allocator(), io, wo, self.ro, scope, asts, tree, c[0]) catch |e| switch (e) {
                                error.InvalidTypeExpr => null,
                                else => return e,
                            };
                            if (ty) |t| break :blk try self.typedConst(zctx, io, wo, diags, values_index, builtins, macro_index, scope, asts, t, c[1]);
                        }
                    }
                }
                break :blk try self.encodeLiteral(zctx, io, wo, node);
            },
        };
    }

    // typedConst materializes a `(T v)` constant: T is a static type and v is
    // a literal whose natural encoding is re-tagged (or rebuilt) with T's
    // descriptor. Supported literal forms: a String (any string type), a CID
    // (a B256 hash: the 256 bits are the cid's bytes), an Array of Strings (a
    // List[String]), a Number (packed into a bit-string type at its width),
    // and a body (a Struct/TaggedUnion value, or a body ending in an
    // expression), which is compiled as a zero-input program and evaluated
    // now.
    fn typedConst(
        self: *Self,
        zctx: *zmyc.Ctx,
        io: std.Io,
        wo: stores.WO,
        diags: *Diagnostics,
        values_index: *const ValueIndex,
        builtins: *const ValueIndex,
        macro_index: *const MacroIndex,
        scope: *const FileScope,
        asts: *const AstIndex,
        ty: myc.DynType,
        v_node: ast_mod.Node,
    ) anyerror!myc.AnyValue {
        switch (self.treeView().asUnion(v_node)) {
            // A quoted node materializes as its #AST value when the expected
            // type is #AST. (The usual `x = 'foo` path goes through codegen;
            // this covers a macro-expanded typed constant.)
            .Quote => |quote| {
                const want = try astvalue.anyType(io, wo);
                const got = try anyTypeFor(io, wo, ty);
                if (want.type2 != got.type2 or want.ref.cid != got.ref.cid) return error.UnsupportedConst;
                return astvalue.makeAnyValue(self.arena.allocator(), zctx, io, wo, self.treeView(), quote.body);
            },
            .String => {
                // `(SmallString "lit")` packs the bytes into the inline
                // small-string Product (31 bytes, 5-bit length, 3 pad bits).
                // Any other string-typed target keeps the natural String
                // encoding: its descriptor is carried by the value itself.
                if (ty.eql(try myccanon.MycSmallString.mtype())) {
                    const s = try self.treeView().stringValue(self.allocator, v_node);
                    defer self.allocator.free(s);
                    const small = myccanon.SmallString.init(s) catch return error.SmallStringTooLong;
                    const at = try anyTypeFor(io, wo, ty);
                    const blob_cid = try wo.post(io, 0, std.mem.asBytes(&small));
                    return myc.AnyValue{ .ref = .{ .cid = blob_cid }, ._type = at };
                }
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
                const v = astx.parseInt(u64, s, 0) catch return error.UnsupportedConst;
                const nbytes = (size + 7) / 8;
                const buf = try self.allocator.alloc(u8, nbytes);
                defer self.allocator.free(buf);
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
            .Spore => {
                // A body literal is a constant when it can be evaluated at
                // compile time: compile it as a zero-input program against the
                // resolved type (a Struct/TaggedUnion value's exports name its
                // fields/cases), with the result erased into an AnyValue, and
                // run it now.
                const expected_at = try anyTypeFor(io, wo, ty);
                const span = self.treeView().diagSpan(v_node);
                const lazy_av = try codegen.compileScriptProgramAt(
                    self.ro,
                    zctx,
                    io,
                    wo,
                    self.arena.allocator(),
                    diags,
                    &self.builder,
                    v_node,
                    span[0],
                    span[1],
                    values_index,
                    builtins,
                    scope,
                    macro_index,
                    asts,
                    expected_at,
                    &self.analyzer,
                    true,
                    self.mvm,
                );
                return self.evalLazyAny(io, wo, lazy_av);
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
    fn typedConstList(self: *Self, io: std.Io, wo: stores.WO, elem_at: myc.AnyType, items: []const ast_mod.Node) anyerror!myc.AnyValue {
        if (items.len == 0 or items.len > std.math.maxInt(u32)) return error.UnsupportedConst;
        var elem_ty = myc.ManagedType.init(io, self.allocator, self.ro, elem_at) catch return error.UnsupportedConst;
        defer elem_ty.deinit();
        const stride: usize = @intCast(elem_ty.x.sizeOf(io, self.allocator, self.ro) catch return error.UnsupportedConst);
        if (stride == 0) return error.UnsupportedConst;

        const page = self.allocator;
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
    fn constElemBits(self: *Self, io: std.Io, wo: stores.WO, elem_ty: myc.DynType, item: ast_mod.Node) anyerror![]u8 {
        const page = self.allocator;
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
                if (item.tag != .String) return error.UnsupportedConst;
                const s = try self.treeView().stringValue(self.allocator, item);
                defer self.allocator.free(s);
                const str = try myc.String.init(io, wo, s);
                const out = try page.alloc(u8, (myc.LIST_BITS + 7) / 8);
                errdefer page.free(out);
                @memcpy(out, std.mem.asBytes(&str)[0..out.len]);
                return out;
            },
            .product => |fields| {
                // A product element: the item must be a tuple with one
                // literal per field; the fields concatenate in declaration
                // order at their declared bit widths.
                const kids = switch (self.treeView().asUnion(item)) {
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
    fn encodeLiteral(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, node: ast_mod.Node) anyerror!myc.AnyValue {
        switch (self.treeView().asUnion(node)) {
            .String => {
                const s = try self.treeView().stringValue(self.allocator, node);
                defer self.allocator.free(s);
                return zmyc.makeAnyValueCtx(zctx, []const u8, io, s);
            },
            .Number => |s| return zmyc.makeAnyValueCtx(zctx, []const u8, io, s),
            .Symbol => |s| return zmyc.makeAnyValueCtx(zctx, []const u8, io, s),
            // A qualified symbol encodes as its joined `qual.sym` name.
            .DotPair => {
                var buf: [astx.symbol_name_buf_len]u8 = undefined;
                const s = self.treeView().symbolName(node, &buf) orelse return error.UnsupportedExpr;
                return zmyc.makeAnyValueCtx(zctx, []const u8, io, s);
            },
            // A `#prim` token encodes as its name, like a symbol atom.
            .Prim => |p| return zmyc.makeAnyValueCtx(zctx, []const u8, io, p),
            .SExpr => |children| return self.encodeList(zctx, io, wo, children),
            .Array => |children| return self.encodeList(zctx, io, wo, children),
            .Tuple => |children| return self.encodeList(zctx, io, wo, children),
            // A ColonPair encodes as the list of its two sides, like a tuple.
            .ColonPair => |pair| return self.encodeList(zctx, io, wo, &.{ pair[0], pair[1] }),
            // A LUT encodes flat like a ColonPair list: the cases' keys and
            // values as one list. It has no runtime meaning of its own.
            .LUT => |cases| {
                var items: std.ArrayList(myc.AnyValue) = .empty;
                defer items.deinit(self.allocator);
                for (cases) |case| {
                    try items.append(self.allocator, try self.encodeLiteral(zctx, io, wo, case[0]));
                    try items.append(self.allocator, try self.encodeLiteral(zctx, io, wo, case[1]));
                }
                return zmyc.makeAnyValueCtx(zctx, []myc.AnyValue, io, items.items);
            },
            // A Spore encodes flat like a Table: each statement's value in
            // order (macro templates arrive here as bodies).
            .Spore => |body| {
                var items: std.ArrayList(myc.AnyValue) = .empty;
                defer items.deinit(self.allocator);
                var it = astx.ElementIterator{ .tree = self.treeView(), .spore = body };
                while (it.next()) |elem| switch (elem) {
                    .bind => |b| try items.append(self.allocator, try self.encodeLiteral(zctx, io, wo, b.value)),
                    .loose => |expr| {
                        if (ast_mod.isLayout(expr)) continue;
                        try items.append(self.allocator, try self.encodeLiteral(zctx, io, wo, expr));
                    },
                };
                return zmyc.makeAnyValueCtx(zctx, []myc.AnyValue, io, items.items);
            },
            .Comment, .Newline => return zmyc.makeAnyValueCtx(zctx, []const u8, io, ""),
            .CID => |cid| {
                const c = std.mem.bytesToValue(stores.CID, cid.cid[0..]);
                return zmyc.makeAnyValueCtx(zctx, myc.Ref(myc.Opaque), io, myc.Ref(myc.Opaque){ .cid = c });
            },
            // A quote encodes as its #AST value: macro templates and
            // macro-generated values that reach here keep the quoted node as
            // data.
            .Quote => |quote| return astvalue.makeAnyValue(self.arena.allocator(), zctx, io, wo, self.treeView(), quote.body),
            else => return error.UnsupportedExpr,
        }
    }

    fn encodeList(self: *Self, zctx: *zmyc.Ctx, io: std.Io, wo: stores.WO, nodes: []const ast_mod.Node) anyerror!myc.AnyValue {
        var items: std.ArrayList(myc.AnyValue) = .empty;
        defer items.deinit(self.allocator);
        for (nodes) |n| try items.append(self.allocator, try self.encodeLiteral(zctx, io, wo, n));
        return zmyc.makeAnyValueCtx(zctx, []myc.AnyValue, io, items.items);
    }
};

/// collectUsedNames returns every name referenced anywhere in the package's
/// trees: each bare Symbol and each DotPair's qualifier (a qualified symbol
/// names an import binding through its qualifier; the qualifier's own name
/// is the reference). Assignment labels are binder positions, not uses, and
/// are skipped. The map is owned by `alloc`.
fn collectUsedNames(alloc: std.mem.Allocator, tree: astx.Tree, roots: []const ast_mod.Node) !std.StringHashMapUnmanaged(void) {
    var used: std.StringHashMapUnmanaged(void) = .empty;
    errdefer used.deinit(alloc);

    const Ctx = struct {
        tree: astx.Tree,
        used: *std.StringHashMapUnmanaged(void),
        alloc: std.mem.Allocator,

        fn mark(c: *const @This(), name: []const u8) !void {
            if (name.len == 0) return;
            if (std.mem.eql(u8, name, "_")) return;
            try c.used.put(c.alloc, name, {});
        }

        fn walk(c: *@This(), node: ast_mod.Node) anyerror!void {
            switch (c.tree.asUnion(node)) {
                .Symbol => |s| try c.mark(s),
                .DotPair => |pair| try c.mark(firstSegment(c.tree, pair)),
                .SExpr => |children| for (children) |ch| try c.walk(ch),
                .Tuple => |children| for (children) |ch| try c.walk(ch),
                .Array => |children| for (children) |ch| try c.walk(ch),
                .ColonPair => |pair| {
                    try c.walk(pair[0]);
                    try c.walk(pair[1]);
                },
                .LUT => |cases| for (cases) |case| {
                    try c.walk(case[0]);
                    try c.walk(case[1]);
                },
                .Inputs => |rows| for (rows) |pair| {
                    try c.walk(pair[0]);
                    try c.walk(pair[1]);
                },
                .Lambda => |lambda| {
                    try c.walk(lambda.input);
                    try c.walk(lambda.out_type);
                    try c.walk(lambda.body);
                },
                .Lazy => |lazy| {
                    try c.walk(lazy.out_type);
                    try c.walk(lazy.body);
                },
                // A quote is data, but a name inside it may reach the
                // compiler through #compileAST; walking it keeps the
                // unused-local check lenient and orders such defs.
                .Quote => |quote| try c.walk(quote.body),
                .Spore => |body| {
                    var it = astx.ElementIterator{ .tree = c.tree, .spore = body };
                    while (it.next()) |elem| switch (elem) {
                        // Assignment labels are definitions, not uses; the
                        // label's value and later statements are walked.
                        .bind => |b| try c.walk(b.value),
                        .loose => |expr| try c.walk(expr),
                    };
                },
                else => {},
            }
        }
    };
    var ctx = Ctx{ .tree = tree, .used = &used, .alloc = alloc };
    for (roots) |root| try ctx.walk(root);
    return used;
}

/// firstSegment returns the leftmost Symbol of a DotPair.
fn firstSegment(tree: astx.Tree, pair: ast_mod.DotPair) []const u8 {
    return switch (pair[0].asUnion(tree.buf, tree.nodes)) {
        .Symbol => |s| s,
        .DotPair => |inner| firstSegment(tree, inner),
        else => "",
    };
}

/// collectDefRefNames returns every name a def's value reads: bare Symbols and
/// the leftmost segment of DotPairs. Unlike collectUsedNames it does not count
/// lambda parameter names (a parameter sharing a name with a def is not a read
/// of it), so the result is safe to use as dependency edges between defs (see
/// lowerDefs). Assignment labels are skipped; a bind's value is walked.
fn collectDefRefNames(alloc: std.mem.Allocator, tree: astx.Tree, root: ast_mod.Node) !std.StringHashMapUnmanaged(void) {
    var refs: std.StringHashMapUnmanaged(void) = .empty;
    errdefer refs.deinit(alloc);

    const Ctx = struct {
        tree: astx.Tree,
        refs: *std.StringHashMapUnmanaged(void),
        alloc: std.mem.Allocator,

        fn mark(c: *const @This(), name: []const u8) !void {
            if (name.len == 0) return;
            if (std.mem.eql(u8, name, "_")) return;
            try c.refs.put(c.alloc, name, {});
        }

        fn walk(c: *@This(), node: ast_mod.Node) anyerror!void {
            switch (c.tree.asUnion(node)) {
                .Symbol => |s| try c.mark(s),
                .DotPair => |pair| try c.mark(firstSegment(c.tree, pair)),
                .SExpr => |children| for (children) |ch| try c.walk(ch),
                .Tuple => |children| for (children) |ch| try c.walk(ch),
                .Array => |children| for (children) |ch| try c.walk(ch),
                .ColonPair => |pair| {
                    try c.walk(pair[0]);
                    try c.walk(pair[1]);
                },
                .LUT => |cases| for (cases) |case| {
                    try c.walk(case[0]);
                    try c.walk(case[1]);
                },
                // Parameter names are binders, not reads; their types are.
                .Inputs => |rows| for (rows) |pair| try c.walk(pair[1]),
                .Lambda => |lambda| {
                    try c.walk(lambda.input);
                    try c.walk(lambda.out_type);
                    try c.walk(lambda.body);
                },
                .Lazy => |lazy| {
                    try c.walk(lazy.out_type);
                    try c.walk(lazy.body);
                },
                // A quoted name can be compiled by #compileAST, so it orders
                // the def it names (a purely unused quoted name only adds a
                // harmless edge).
                .Quote => |quote| try c.walk(quote.body),
                .Spore => |body| {
                    var it = astx.ElementIterator{ .tree = c.tree, .spore = body };
                    while (it.next()) |elem| switch (elem) {
                        .bind => |b| try c.walk(b.value),
                        .loose => |expr| try c.walk(expr),
                    };
                },
                else => {},
            }
        }
    };
    var ctx = Ctx{ .tree = tree, .refs = &refs, .alloc = alloc };
    try ctx.walk(root);
    return refs;
}

/// checkLUTs walks a parsed root and diagnoses every lookup table
/// that names the same key twice. Keys compare structurally
/// (Tree.nodesEqual: literal contents are normalized, composites compare
/// child-wise); layout cases are skipped, and each duplicate is reported at
/// the later key's span. A `_` catch-all key must be the last case, so cases
/// after it can never match and are diagnosed. The walk continues after a
/// bad case so every occurrence in a source is reported, matching the
/// compiler's multi-error recovery.
fn checkLUTs(diags: *Diagnostics, tree: astx.Tree, root: ast_mod.Node) anyerror!void {
    const Ctx = struct {
        tree: astx.Tree,
        diags: *Diagnostics,

        fn walk(c: *@This(), node: ast_mod.Node) anyerror!void {
            switch (c.tree.asUnion(node)) {
                .LUT => |cases| {
                    try c.check(cases);
                    // Keys are compile-time data, but a key may be any AST:
                    // recurse into both members (skipping layout) so nested
                    // LUTs are checked too.
                    for (cases) |case| {
                        for (case) |member| {
                            if (!ast_mod.isLayout(member)) try c.walk(member);
                        }
                    }
                },
                .SExpr => |children| for (children) |child| try c.walk(child),
                .Tuple => |children| for (children) |child| try c.walk(child),
                .Array => |children| for (children) |child| try c.walk(child),
                .ColonPair => |pair| {
                    try c.walk(pair[0]);
                    try c.walk(pair[1]);
                },
                .Inputs => |rows| {
                    for (rows) |pair| {
                        for (pair) |member| {
                            if (!ast_mod.isLayout(member)) try c.walk(member);
                        }
                    }
                },
                .DotPair => |pair| {
                    try c.walk(pair[0]);
                    try c.walk(pair[1]);
                },
                .Lambda => |lambda| {
                    try c.walk(lambda.input);
                    try c.walk(lambda.out_type);
                    try c.walk(lambda.body);
                },
                .Lazy => |lazy| {
                    try c.walk(lazy.out_type);
                    try c.walk(lazy.body);
                },
                .Spore => |body| {
                    var it = astx.ElementIterator{ .tree = c.tree, .spore = body };
                    while (it.next()) |elem| switch (elem) {
                        .bind => |b| try c.walk(b.value),
                        .loose => |expr| try c.walk(expr),
                    };
                },
                else => {},
            }
        }

        fn check(c: *@This(), cases: []const ast_mod.Case) anyerror!void {
            // The last non-layout case; a `_` catch-all elsewhere leaves the
            // cases after it unreachable.
            var last: ?usize = null;
            for (cases, 0..) |case, i| {
                if (ast_mod.isLayout(case[0]) or ast_mod.isLayout(case[1])) continue;
                last = i;
            }
            for (cases, 0..) |case, i| {
                if (ast_mod.isLayout(case[0]) or ast_mod.isLayout(case[1])) continue;
                if (c.isCatchAll(case[0]) and last != i) {
                    const s = c.tree.diagSpan(case[0]);
                    try errors.recordErr(c.diags, error.LutCatchAllNotLast, s[0], s[1]);
                }
                for (cases[0..i]) |prev| {
                    if (ast_mod.isLayout(prev[0]) or ast_mod.isLayout(prev[1])) continue;
                    if (!c.tree.nodesEqual(prev[0], case[0])) continue;
                    const s = c.tree.diagSpan(case[0]);
                    try errors.recordErr(c.diags, error.DuplicateCaseKey, s[0], s[1]);
                    break;
                }
            }
        }

        fn isCatchAll(c: *@This(), node: ast_mod.Node) bool {
            return switch (c.tree.asUnion(node)) {
                .Symbol => |s| std.mem.eql(u8, s, "_"),
                else => false,
            };
        }
    };
    var ctx = Ctx{ .tree = tree, .diags = diags };
    try ctx.walk(root);
}

const Pair = struct {
    name: []const u8,
    value: myc.AnyValue,
};

fn lessThanPair(_: void, a: Pair, b: Pair) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

// buildNS marshals the compiled symbols into a marshallable NS, sorted by
// key. Only a body's exports (`.name = value` labels, plus every `test/`
// entry and the resolved main under the empty key "") are namespace
// symbols: plain locals stay package-internal. Each symbol key is posted to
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
