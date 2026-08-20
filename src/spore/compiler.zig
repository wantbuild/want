const std = @import("std");
const ast_mod = @import("ast.zig");
const Parser = @import("parser.zig").Parser;
const vm = @import("mvm");
const myc = @import("mycelium");
const stores = @import("stores");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");

pub const preamble = @embedFile("preamble.sp");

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
    /// directive. When present it is always a Proc value: either the named
    /// Proc itself (checked to be Proc[NS, AnyValue]) or, for a non-Procc
    /// compile-time constant, a synthesized Proc[NS, AnyValue] that returns
    /// the constant via a single DATA node.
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

// ImportMap holds the Modules a single file imports from, keyed by package
// path. Imports only pollute the namespace of the file that declares them.
const ImportMap = std.StringHashMap(Module);

// FileScope maps the aliases visible in a single file's namespace to values.
// Imported modules dump `{path}.{symbol}` entries here. Keys are duplicated and
// owned by the scope, freed on deinit.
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

pub const Compiler = struct {
    const Self = @This();
    allocator: std.mem.Allocator,
    parser: Parser,
    preamble: []const u8,
    import_source: ModuleImporter,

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
    // and temporary state uses the Compiler's allocator.
    pub fn compile(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, package: FileSlice) !Module {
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
        var ctx: CompileCtx = .{};
        defer ctx.deinit(self.allocator);
        // proc_in records the request (input) type of each codegen'd Proc,
        // keyed by symbol, so `(main ...)` can reject Procs of the wrong type
        // at compile time.
        var proc_in: std.StringHashMap(ProcIn) = .init(self.allocator);
        defer {
            var it = proc_in.keyIterator();
            while (it.next()) |key| self.allocator.free(key.*);
            proc_in.deinit();
        }
        var main_node: ?ast_mod.AST = null;

        for (package) |file| {
            const ast = try self.parser.parseStr(file.contents);
            try ctx._asts.append(self.allocator, ast);
            const nodes = ctx._asts.items[ctx._asts.items.len - 1].parsed.SExpr;

            // Each file has its own import namespace, plus a scope holding the
            // aliases dumped into it (e.g. `bits.B8` -> bits module's B8).
            var imports: ImportMap = .init(self.allocator);
            defer imports.deinit();
            var scope = FileScope.init(self.allocator);
            defer scope.deinit();

            for (nodes) |node| {
                switch (node.parsed) {
                    .Newline, .Comment => continue,
                    .SExpr => |children| {
                        if (isImport(children)) {
                            try self.resolveImports(io, wo, ro, &imports, &scope, children);
                            continue;
                        }
                        if (children.len < 2) return error.InvalidDirective;
                        if (isDef(children)) {
                            try self.addDef(io, wo, self.allocator, &ast_index, &values_index, &scope, children);
                        } else if (isDefn(children)) {
                            try self.addDefn(io, wo, &ctx, self.allocator, &ast_index, &values_index, &proc_in, children);
                        } else if (isMain(children)) {
                            if (main_node != null) return error.DuplicateMain;
                            main_node = children[1];
                        } else {
                            return error.UnknownDirective;
                        }
                    },
                    else => return error.ExpectedDirective,
                }
            }
        }

        return .{
            .ns = try buildNS(io, wo, self.allocator, &values_index),
            .src = src,
            .init = try self.resolveMain(io, wo, &values_index, &proc_in, main_node),
        };
    }

    // scanImports returns the unique package paths imported by `package`, in
    // no particular order. The returned strings and slice are owned by `alloc`.
    pub fn scanImports(self: *Self, alloc: std.mem.Allocator, package: FileSlice) ![][]const u8 {
        var seen = std.StringHashMap(void).init(alloc);
        defer seen.deinit();
        var out: std.ArrayList([]const u8) = .empty;
        defer out.deinit(alloc);

        for (package) |file| {
            const ast = try self.parser.parseStr(file.contents);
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

    pub fn compileSnippet(self: *Self, io: std.Io, wo: stores.WO, ro: stores.RO, source: []const u8) !Module {
        const pkg = [_]File{.{ .name = "", .contents = source }};
        return self.compile(io, wo, ro, pkg[0..]);
    }

    fn addDef(self: *Self, io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, ast_index: *AstIndex, values_index: *ValueIndex, scope: *const FileScope, nodes: []const ast_mod.AST) !void {
        const name = switch (nodes[1].parsed) {
            .Symbol => |s| s,
            else => return error.ExpectedSymbol,
        };
        if (nodes.len < 3) return error.InvalidDirective;
        const value = nodes[2];
        if (ast_index.contains(name)) {
            return error.DuplicateSymbol;
        }
        try ast_index.put(alloc, name, value);

        const any_val = try self.toAnyValue(io, wo, values_index, scope, value);
        try values_index.put(alloc, name, any_val);
    }

    fn addDefn(self: *Self, io: std.Io, wo: stores.WO, ctx: *CompileCtx, alloc: std.mem.Allocator, ast_index: *AstIndex, values_index: *ValueIndex, proc_in: *std.StringHashMap(ProcIn), nodes: []const ast_mod.AST) !void {
        const name_node = nodes[1];
        const name = switch (name_node.parsed) {
            .Symbol => |s| s,
            else => return error.ExpectedSymbol,
        };
        if (nodes.len < 4) return error.InvalidDirective;
        if (ast_index.contains(name)) {
            return error.DuplicateSymbol;
        }

        // nodes[2] is the (possibly empty) parameter list; nodes[3..] is the
        // body. v1 only supports a constant-returning body.
        const params = nodes[2];
        const body = nodes[3..];
        const in_type: ProcIn = if (params.parsed == .SExpr and params.parsed.SExpr.len == 0)
            .ns
        else
            .product;

        const proc_value = try self.compileProc(io, wo, alloc, body);

        // Record the symbol so `(main ...)` can reject Procs of the wrong
        // input type at compile time.
        const key = try alloc.dupe(u8, name);
        errdefer alloc.free(key);
        try proc_in.put(key, in_type);

        try ctx._asts.append(self.allocator, name_node);
        try ast_index.put(alloc, name, name_node);
        try values_index.put(alloc, name, proc_value);
    }

    // compileProc lower a defn body to a runnable Proc. v1 supports a single
    // integer-literal body that returns that value's bit pattern as `Array
    // (Bit, n)`; the program is a single DATA node. The Proc is Proc[NS,
    // AnyValue] only when the defn takes no parameters (see ProcIn).
    fn compileProc(self: *Self, io: std.Io, wo: stores.WO, alloc: std.mem.Allocator, body: []const ast_mod.AST) !myc.AnyValue {
        _ = self;
        if (body.len != 1) return error.UnsupportedBody;
        const n = switch (body[0].parsed) {
            .Number => |s| try std.fmt.parseInt(u8, s, 0),
            else => return error.UnsupportedBody,
        };
        const value = try zmyc.makeAnyValue(u8, io, wo, n);

        var pb = myc.ProgBuilder.init(alloc);
        defer pb.deinit();
        const data_node = try pb.data();
        _ = data_node;
        const anyprog = try pb.flush(io, wo, value);

        const proc = myc.Proc(anyopaque, anyopaque){ .prog = anyprog };
        return zmyc.makeAnyValue(myc.Proc(anyopaque, anyopaque), io, wo, proc);
    }

    // resolveMain resolves the `(main ...)` argument (if any) and turns it
    // into the module's entrypoint Proc: an already-Proc value of the right
    // input type is used as-is, any other compile-time value is wrapped in a
    // Proc[NS, AnyValue] whose single DATA node returns it.
    fn resolveMain(self: *Self, io: std.Io, wo: stores.WO, values_index: *const ValueIndex, proc_in: *const std.StringHashMap(ProcIn), main_node: ?ast_mod.AST) !?myc.AnyValue {
        const node = main_node orelse return null;
        const name: ?[]const u8 = switch (node.parsed) {
            .Symbol => |s| s,
            else => null,
        };
        const value = if (name) |s|
            values_index.get(s) orelse return error.UndefinedMain
        else
            try self.encodeLiteral(io, wo, node);

        if (value._type.type2.code != .PROC) {
            return try self.constantInit(io, wo, value);
        }
        // Already a Proc: it is only a valid entrypoint if its input type is
        // the namespace (e.g. a zero-parameter defn).
        const in_type = proc_in.get(name.?) orelse return error.WrongMainType;
        if (in_type != .ns) return error.WrongMainType;
        return value;
    }

    // constantInit wraps a non-Procc compile-time value in a Proc[NS,
    // AnyValue] that returns it via a single DATA node.
    fn constantInit(self: *Self, io: std.Io, wo: stores.WO, value: myc.AnyValue) !myc.AnyValue {
        var pb = myc.ProgBuilder.init(self.allocator);
        defer pb.deinit();
        const data_node = try pb.data();
        _ = data_node;
        const anyprog = try pb.flush(io, wo, value);
        const proc = myc.Proc(anyopaque, anyopaque){ .prog = anyprog };
        return zmyc.makeAnyValue(myc.Proc(anyopaque, anyopaque), io, wo, proc);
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
    // path element of the package path.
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
    // defined value); any other node is treated as a structural literal.
    fn toAnyValue(self: *Self, io: std.Io, wo: stores.WO, values_index: *const ValueIndex, scope: *const FileScope, node: ast_mod.AST) !myc.AnyValue {
        return switch (node.parsed) {
            .Symbol => |s| blk: {
                if (scope.get(s)) |v| break :blk v;
                if (values_index.get(s)) |v| break :blk v;
                return error.UndefinedSymbol;
            },
            else => try self.encodeLiteral(io, wo, node),
        };
    }

    // encodeLiteral structurally encodes an expression node as a mycelium
    // value: atoms become strings, and SExpr/Array/Product become lists. An
    // explicit error set is needed because encodeList is mutually recursive.
    fn encodeLiteral(self: *Self, io: std.Io, wo: stores.WO, node: ast_mod.AST) anyerror!myc.AnyValue {
        return switch (node.parsed) {
            .String => |s| zmyc.makeAnyValue([]const u8, io, wo, s),
            .Number => |s| zmyc.makeAnyValue([]const u8, io, wo, s),
            .Symbol => |s| zmyc.makeAnyValue([]const u8, io, wo, s),
            .SExpr => |children| try self.encodeList(io, wo, children),
            .Array => |children| try self.encodeList(io, wo, children),
            .Product => |children| try self.encodeList(io, wo, children),
            .Comment, .Newline => zmyc.makeAnyValue([]const u8, io, wo, ""),
            else => error.UnsupportedExpr,
        };
    }

    fn encodeList(self: *Self, io: std.Io, wo: stores.WO, nodes: []const ast_mod.AST) anyerror!myc.AnyValue {
        var items: std.ArrayList(myc.AnyValue) = .empty;
        defer items.deinit(self.allocator);
        for (nodes) |n| try items.append(self.allocator, try self.encodeLiteral(io, wo, n));
        return zmyc.makeAnyValue([]myc.AnyValue, io, wo, items.items);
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

fn isDef(nodes: []const ast_mod.AST) bool {
    const first = nodes[0];
    if (first.parsed == .Prim and first.parsed.Prim == ._const) return true;
    if (first.parsed == .Symbol and std.mem.eql(u8, first.parsed.Symbol, "def")) return true;
    return false;
}

fn isDefn(nodes: []const ast_mod.AST) bool {
    return nodes.len >= 1 and nodes[0].parsed == .Symbol and std.mem.eql(u8, nodes[0].parsed.Symbol, "defn");
}

fn isImport(nodes: []const ast_mod.AST) bool {
    return nodes.len >= 1 and nodes[0].parsed == .Symbol and std.mem.eql(u8, nodes[0].parsed.Symbol, "import");
}

fn isMain(nodes: []const ast_mod.AST) bool {
    return nodes.len == 2 and nodes[0].parsed == .Symbol and std.mem.eql(u8, nodes[0].parsed.Symbol, "main");
}

/// ProcIn records the input (request) type of a codegen'd Proc, used by
/// `(main ...)` to reject Procs of the wrong type at compile time.
const ProcIn = enum {
    /// `.ns` means the Proc's input is the namespace (a zero-parameter
    /// defn), the only kind valid as a module entrypoint.
    ns,
    /// `.product` means the Proc takes parameters (a Product input), so it
    /// cannot be a module entrypoint.
    product,
};
