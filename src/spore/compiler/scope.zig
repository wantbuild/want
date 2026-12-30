pub const std = @import("std");
pub const ast_mod = @import("../ast.zig");
pub const astx = @import("astx.zig");
pub const myc = @import("mycelium");
pub const stores = @import("stores");
pub const zmyc = @import("zigcelium");
pub const myccanon = @import("myccanon");
pub const cg = @import("codegen.zig");
pub const astvalue = @import("astvalue.zig");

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

pub const Tree = astx.Tree;
pub const ElementIterator = astx.ElementIterator;

pub const Symbol = []const u8;

/// AstDef is one top-level definition: its AST value and the file scope it
/// was declared in. A named type's AST is resolved against its declaring
/// file's scope (and thus that file's import bindings), not against whichever
/// file later follows the alias: every file that resolves the name must build
/// the same descriptor.
pub const AstDef = struct {
    node: ast_mod.Node,
    scope: *const FileScope,
};

// AstIndex and ValueIndex hold the in-memory compile state. They are not the
// marshalled form; the marshallable NS is built from ValueIndex by compile.
pub const AstIndex = std.HashMapUnmanaged(
    Symbol,
    AstDef,
    std.hash_map.StringContext,
    std.hash_map.default_max_load_percentage,
);

pub const ValueIndex = std.HashMapUnmanaged(
    Symbol,
    myc.AnyValue,
    std.hash_map.StringContext,
    std.hash_map.default_max_load_percentage,
);

/// EmbedTable maps an `#embedFile` path exactly as spelled in the source to
/// the file's bytes. The Session loads each path (the compiler cannot read
/// files) and the compiler lowers the bytes to a String constant. A path
/// absent from the table is error.EmbedFileNotFound.
///
/// An `#embedFiles` directory shares the same table: its key is the directory
/// path prefixed with EMBED_FILES_TAG (a NUL-delimited sentinel no real path
/// can carry) and its contents are the directory's encoded entries (see
/// encodeEmbedFiles). That keeps one wire form for both forms, so the
/// CompileTask needs no extra field.
pub const EmbedTable = struct {
    entries: []const Entry = &.{},

    pub const Entry = struct {
        path: []const u8,
        contents: []const u8,
    };

    /// get returns the contents for `path`, or null when the table does not
    /// hold it. A null result means the Session never loaded (or could not
    /// load) the file, which the compiler reports as a diagnostic.
    pub fn get(self: EmbedTable, path: []const u8) ?[]const u8 {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.path, path)) return e.contents;
        }
        return null;
    }

    /// getFilesBlob returns the encoded directory blob an `#embedFiles`
    /// directory loaded under `dir`, or null when the table does not hold it.
    /// It is `get` on the sentinel-tagged key, so the two forms cannot
    /// collide: a real file path never contains a NUL byte.
    pub fn getFilesBlob(self: EmbedTable, dir: []const u8) ?[]const u8 {
        for (self.entries) |e| {
            if (!std.mem.startsWith(u8, e.path, EMBED_FILES_TAG)) continue;
            if (std.mem.eql(u8, e.path[EMBED_FILES_TAG.len..], dir)) return e.contents;
        }
        return null;
    }
};

/// EMBED_FILES_TAG prefixes an EmbedTable key that names an `#embedFiles`
/// directory rather than an `#embedFile` file. The NUL bytes keep it out of
/// the space of real paths (a path is a NUL-free byte string), so a tagged key
/// can never shadow or be shadowed by a file.
pub const EMBED_FILES_TAG = "\x00embedfiles\x00";

/// EmbedFile is one file of an `#embedFiles` directory: its path relative to
/// the embedded directory (no leading slash) and its bytes.
pub const EmbedFile = struct {
    path: []const u8,
    contents: []const u8,
};

/// encodeEmbedFiles packs a directory's files into one blob so they travel in
/// an EmbedTable entry's `contents` (and so through the CompileTask wire form)
/// without a second wire field. The layout is a u32 count followed, per entry,
/// by a u32 path length, the path bytes, a u32 contents length and the
/// contents bytes; all integers are little-endian. The result is owned by
/// `alloc`.
pub fn encodeEmbedFiles(alloc: std.mem.Allocator, files: []const EmbedFile) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendU32(alloc, &out, @intCast(files.len));
    for (files) |f| {
        try appendU32(alloc, &out, @intCast(f.path.len));
        try out.appendSlice(alloc, f.path);
        try appendU32(alloc, &out, @intCast(f.contents.len));
        try out.appendSlice(alloc, f.contents);
    }
    return out.toOwnedSlice(alloc);
}

fn appendU32(alloc: std.mem.Allocator, out: *std.ArrayList(u8), v: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .little);
    try out.appendSlice(alloc, &buf);
}

/// decodeEmbedFiles reads back encodeEmbedFiles' blob. The returned slice is
/// owned by `alloc`; each path and contents is a slice into `blob`, so `blob`
/// must outlive the result. A truncated or inconsistent blob is
/// error.InvalidEmbedFiles.
pub fn decodeEmbedFiles(alloc: std.mem.Allocator, blob: []const u8) ![]EmbedFile {
    var off: usize = 0;
    const count = try readU32(blob, &off);
    const out = try alloc.alloc(EmbedFile, count);
    errdefer alloc.free(out);
    for (out) |*entry| {
        const path_len = try readU32(blob, &off);
        if (off + path_len > blob.len) return error.InvalidEmbedFiles;
        const path = blob[off .. off + path_len];
        off += path_len;
        const contents_len = try readU32(blob, &off);
        if (off + contents_len > blob.len) return error.InvalidEmbedFiles;
        const contents = blob[off .. off + contents_len];
        off += contents_len;
        entry.* = .{ .path = path, .contents = contents };
    }
    if (off != blob.len) return error.InvalidEmbedFiles;
    return out;
}

fn readU32(blob: []const u8, off: *usize) !u32 {
    if (off.* + 4 > blob.len) return error.InvalidEmbedFiles;
    const v = std.mem.readInt(u32, blob[off.*..][0..4], .little);
    off.* += 4;
    return v;
}

/// FnrDef is a find-and-replace macro: a tuple of parameter symbols whose
/// occurrences in `body` are replaced by the call's argument forms.
pub const FnrDef = struct {
    params: []const ast_mod.Node,
    body: ast_mod.Node,
};

/// FuncDef is a function macro: a function whose parameters are all #AST and
/// whose result is #AST. A call evaluates the function at compile time (each
/// argument form is passed as its AST) and compiles the AST it returns.
pub const FuncDef = struct {
    /// fn_node is the function expression: a `\...` lambda node, or a symbol
    /// (or dotted name) naming a lambda def.
    fn_node: ast_mod.Node,
    /// scope is the file scope the definition appeared in, so the function
    /// body resolves that file's import aliases.
    scope: *const FileScope,
};

/// MacroDef is one compile-time macro. Macros have no runtime
/// representation, so their definitions are dropped from package output.
pub const MacroDef = union(enum) {
    fnr: FnrDef,
    func: FuncDef,
};

/// MacroIndex maps a macro name to its definition. The keys are copied and
/// owned by the index: a macro name taken from source text is a slice into
/// the Builder's buffer, which later parses grow (reallocating it), yet a
/// macro is expanded long after it is collected. A `FnrDef`'s parameters are
/// likewise copied (see fnrDefn).
pub const MacroIndex = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMap(MacroDef),

    pub fn init(allocator: std.mem.Allocator) MacroIndex {
        return .{ .allocator = allocator, .map = std.StringHashMap(MacroDef).init(allocator) };
    }

    pub fn deinit(self: *MacroIndex) void {
        var it = self.map.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.map.deinit();
    }

    pub fn put(self: *MacroIndex, key: []const u8, def: MacroDef) !void {
        const gop = try self.map.getOrPut(key);
        if (gop.found_existing) {
            gop.value_ptr.* = def;
            return;
        }
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        gop.key_ptr.* = owned;
        gop.value_ptr.* = def;
    }

    pub fn get(self: *const MacroIndex, key: []const u8) ?MacroDef {
        return self.map.get(key);
    }
};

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
    brace,
    unwrap,
    anyValue,
    anyType,
    import,
    /// embedFile takes a String path and evaluates to a String holding the
    /// referenced file's bytes. The bytes are loaded by the Session (the
    /// compiler cannot read files) and supplied through an EmbedTable.
    embedFile,
    /// embedFiles takes a String directory path and evaluates to a
    /// `(#List (#Product String String))` (core:spore's Files): one
    /// (relative path, contents) pair per regular file under the directory,
    /// sorted by path. The files are read by the Session and supplied through
    /// an EmbedTable entry keyed with EMBED_FILES_TAG.
    embedFiles,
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
    check,
    listslot,
    list,
    loop,
    map,
    filter,
    flatten,
    zip,
    pipe,
    /// modify overrides fields of a #Struct value from a namespace.
    modify,

    /// cast retypes a value to a type of the same width; the value's bits are
    /// unchanged. Refs cannot be retyped: a Ref keeps its bit offset and its
    /// element type must itself be cast-compatible, except that an element
    /// may become Opaque (never the reverse).
    cast,
    /// listlen returns the number of elements of a List as B32.
    listlen,
    /// base returns the base value of a Distinct value.
    base,
    /// Base returns the base type of a Distinct type.
    Base,
    which,

    /// compileAST takes a compile-time AST value and compiles the AST it
    /// holds at the call site.
    compileAST,
    /// TypeOf returns an AnyType holding the static type of its operand.
    TypeOf,
    /// TypeOfEval returns an AnyType holding the type a compile-time AST
    /// would evaluate to.
    TypeOfEval,

    Array,
    Sum,
    Product,
    List,
    Distinct,
    Struct,
    TaggedUnion,
    Enum,
    Bit,
    AST,
    Lazy,
    Proc,
    Port,
    Ref,
    /// Run is a list's backing storage: only meaningful as a Ref's element,
    /// as in `(#Ref (#Run T))`, the canonical List[T] cell's ref.
    Run,
    /// Tree is the explicit recursive-type binder; #Self inside it refers to
    /// the enclosing Tree descriptor.
    Tree,
    /// Self is the explicit recursive-type self-reference inside #Tree.
    Self,
    Closure,

    lazy,
    /// fnr is the find-and-replace macro definition: `(#fnr (params) body)`.
    fnr,
    /// macro is the function macro definition: `(#macro fn)` where fn is a
    /// function of #AST values returning #AST.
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
        .{ "brace", Prim.brace },
        .{ "unwrap", Prim.unwrap },
        .{ "anyValue", Prim.anyValue },
        .{ "anyType", Prim.anyType },
        .{ "import", Prim.import },
        .{ "embedFile", Prim.embedFile },
        .{ "embedFiles", Prim.embedFiles },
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
        .{ "check", Prim.check },
        .{ "listslot", Prim.listslot },
        .{ "list", Prim.list },
        .{ "loop", Prim.loop },
        .{ "map", Prim.map },
        .{ "filter", Prim.filter },
        .{ "flatten", Prim.flatten },
        .{ "zip", Prim.zip },
        .{ "=>", Prim.pipe },
        .{ "modify", Prim.modify },
        .{ "cast", Prim.cast },
        .{ "listlen", Prim.listlen },
        .{ "base", Prim.base },
        .{ "Base", Prim.Base },
        .{ "which", Prim.which },
        .{ "compileAST", Prim.compileAST },
        .{ "TypeOf", Prim.TypeOf },
        .{ "TypeOfEval", Prim.TypeOfEval },
        .{ "Array", Prim.Array },
        .{ "Sum", Prim.Sum },
        .{ "Product", Prim.Product },
        .{ "List", Prim.List },
        .{ "Distinct", Prim.Distinct },
        .{ "Struct", Prim.Struct },
        .{ "TaggedUnion", Prim.TaggedUnion },
        .{ "Enum", Prim.Enum },
        .{ "Bit", Prim.Bit },
        .{ "AST", Prim.AST },
        .{ "Lazy", Prim.Lazy },
        .{ "Proc", Prim.Proc },
        .{ "Port", Prim.Port },
        .{ "Ref", Prim.Ref },
        .{ "Run", Prim.Run },
        .{ "Tree", Prim.Tree },
        .{ "Self", Prim.Self },
        .{ "Closure", Prim.Closure },
        .{ "lazy", Prim.lazy },
        .{ "fnr", Prim.fnr },
        .{ "macro", Prim.macro },
    };
    inline for (prims) |p| {
        if (std.mem.eql(u8, name, p[0])) return p[1];
    }
    return null;
}

// FileScope maps the aliases visible in a single file's namespace to values.
// An import binding `sym = (#import "path")` dumps the package's symbols here
// as `{sym}.{symbol}` entries and records `sym` in `packages`. A type alias is
// exported as a value whose dynamic type is an AnyType — "a value that is a
// type" — so resolveTypeSym recovers it by unwrapping that value. Keys are
// duplicated and owned by the scope, freed on deinit.
pub const FileScope = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMap(myc.AnyValue),
    /// packages is the set of package symbols bound in this file's namespace by
    /// import assignments. It is per-file (each file has its own imports), so
    /// it tracks bindings independently of the `{sym}.{symbol}` entries.
    packages: std.StringHashMap(void),
    /// embeds holds the package's `#embedFile` bytes, loaded by the Session
    /// and lowered by codegen. It is the same table for every file scope of a
    /// compile; the default empty table means no embedded files.
    embeds: EmbedTable = .{},

    pub fn init(allocator: std.mem.Allocator) FileScope {
        return .{
            .allocator = allocator,
            .map = std.StringHashMap(myc.AnyValue).init(allocator),
            .packages = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *FileScope) void {
        var it = self.map.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.map.deinit();
        var mit = self.packages.keyIterator();
        while (mit.next()) |key| self.allocator.free(key.*);
        self.packages.deinit();
    }

    pub fn get(self: *const FileScope, key: []const u8) ?myc.AnyValue {
        return self.map.get(key);
    }

    pub fn put(self: *FileScope, key: []const u8, value: myc.AnyValue) !void {
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        try self.map.put(owned, value);
    }

    /// hasPackage reports whether `sym` is bound to a package in this file.
    pub fn hasPackage(self: *const FileScope, sym: []const u8) bool {
        return self.packages.contains(sym);
    }

    /// addPackage records `sym` as a package binding. The key is duplicated and
    /// owned by the scope, freed on deinit.
    pub fn addPackage(self: *FileScope, sym: []const u8) !void {
        const owned = try self.allocator.dupe(u8, sym);
        errdefer self.allocator.free(owned);
        try self.packages.put(owned, {});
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
    tree: Tree,
    parent: *Scope,
    bound: std.StringHashMap(void),
    captures: std.ArrayList(Capture),

    fn init(alloc: std.mem.Allocator, tree: Tree, parent: *Scope) CaptureWalker {
        return .{
            .alloc = alloc,
            .tree = tree,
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

    fn walkNode(self: *CaptureWalker, node: ast_mod.Node) anyerror!void {
        switch (self.tree.asUnion(node)) {
            .Symbol => |s| try self.walkSymbol(s),
            .SExpr => |children| try self.walkSExpr(children),
            .Tuple => |children| for (children) |c| try self.walkNode(c),
            .Array => |children| for (children) |c| try self.walkNode(c),
            .Spore => |body| {
                // Assignment labels bind for the remainder of the body, so
                // they are not captures; the binding values are walked first,
                // then the label is marked bound.
                var added: [MaxParams][]const u8 = undefined;
                var n_added: usize = 0;
                var it = ElementIterator{ .tree = self.tree, .spore = body };
                while (it.next()) |elem| switch (elem) {
                    .bind => |b| {
                        try self.walkNode(b.value);
                        const nm = self.tree.labelName(b.label);
                        if (!self.bound.contains(nm) and n_added < added.len) {
                            try self.bound.put(nm, {});
                            added[n_added] = nm;
                            n_added += 1;
                        }
                    },
                    .loose => |expr| try self.walkNode(expr),
                };
                for (added[0..n_added]) |nm| {
                    _ = self.bound.remove(nm);
                }
            },
            .ColonPair => |pair| {
                try self.walkNode(pair[0]);
                try self.walkNode(pair[1]);
            },
            .LUT => |cases| for (cases) |case| try self.walkNode(case[1]),
            .Inputs => |rows| for (rows) |pair| try self.walkNode(pair[1]),
            // A nested lambda is compiled against the enclosing scope when it
            // is reached, so the variables it closes over must be captured by
            // every lambda between their binding and the nested lambda. Walk
            // its body with its own parameters shadowed; locals are handled by
            // the Spore case. Without this, an intermediate lambda that itself
            // references nothing would compile as a flat proc and the nested
            // lambda's free variables would be undefined.
            .Lambda => |lam| {
                const params = self.tree.inputs(lam.input);
                var added: [MaxParams][]const u8 = undefined;
                var n_added: usize = 0;
                for (params) |pair| switch (pair[0].asUnion(self.tree.buf, self.tree.nodes)) {
                    .Symbol => |s| {
                        if (!self.bound.contains(s) and n_added < added.len) {
                            try self.bound.put(s, {});
                            added[n_added] = s;
                            n_added += 1;
                        }
                    },
                    else => {},
                };
                try self.walkNode(lam.body);
                for (added[0..n_added]) |nm| {
                    _ = self.bound.remove(nm);
                }
            },
            else => {},
        }
    }

    fn walkSymbol(self: *CaptureWalker, s: []const u8) anyerror!void {
        if (self.bound.contains(s)) return;
        if (self.hasCapture(s)) return;
        const b = self.parent.get(s) orelse return;
        try self.captures.append(self.alloc, .{ .name = s, .code = b });
    }

    fn walkSExpr(self: *CaptureWalker, children: []const ast_mod.Node) anyerror!void {
        if (children.len == 0) return;
        // The head of an application resolves at compile time (a package-level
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
pub fn collectCaptures(alloc: std.mem.Allocator, tree: Tree, lambda_node: ast_mod.Node, parent: ?*Scope) ![]Capture {
    const p = parent orelse return try alloc.alloc(Capture, 0);
    var w = CaptureWalker.init(alloc, tree, p);
    defer w.deinit();

    // The lambda's own parameters shadow enclosing names.
    const lambda = tree.lambda(lambda_node);
    const inputs = tree.inputs(lambda.input);
    for (inputs) |pair| {
        switch (pair[0].asUnion(tree.buf, tree.nodes)) {
            .Symbol => |s| try w.bound.put(s, {}),
            else => {},
        }
    }
    try w.walkNode(lambda.body);

    return w.captures.toOwnedSlice(alloc);
}

/// InvalidTypeExpr is raised when a type expression cannot be resolved to a
/// mycelium type at compile time.
pub const InvalidTypeExpr = error.InvalidTypeExpr;

/// TypeName is the head of a type application SExpr: `(Product ...)`,
/// `(Sum ...)`, `(List T)`, `(Array T n)`, `(Port M S)`, `(Proc I O)`,
/// `(Struct {name: T, ...})`, `(TaggedUnion {name: T, ...})`,
/// `(#Enum <nbits> {variants})`, `(#Base D)`, `(#Run T)`.
pub const TypeName = union(enum) {
    product,
    sum,
    list,
    array,
    port,
    proc,
    ref,
    run,
    @"struct",
    @"union",
    @"enum",
    closure,
    base,
    tree,
};

/// buildTypeInfo marshals a layout's field names (in declaration order,
/// paired with their base Product/Sum indices) into the myccanon TypeInfo
/// used as the mark of a Struct or TaggedUnion Distinct type. The returned
/// slice is page-allocated; free `info.fields` after annotatedType has
/// marshalled it.
fn buildTypeInfo(alloc: std.mem.Allocator, fields: []const StructLayoutField) anyerror!myccanon.TypeInfo {
    const infos = try alloc.alloc(myccanon.FieldInfo, fields.len);
    errdefer alloc.free(infos);
    for (fields, 0..) |f, i| {
        infos[i] = .{ .name = f.name, .index = @intCast(i) };
    }
    return .{ .fields = infos };
}

/// TypeRes is the result of resolving a type expression. A Self reference
/// (#Self inside #Tree, or a recursive alias back-edge) is kept symbolic
/// until it is converted to a Self sentinel AnyType in a child position.
const TypeRes = union(enum) {
    ty: myc.DynType,
    self_ref: void,
};

const AliasKey = struct {
    node: ast_mod.Node,
    scope: *const FileScope,
};

const AliasFrame = struct {
    key: AliasKey,
    recursive: bool = false,
};

const TypeResolveState = struct {
    stack: std.ArrayListUnmanaged(AliasFrame) = .empty,
    tree_depth: u32 = 0,

    fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.stack.deinit(allocator);
    }

    fn find(self: *@This(), key: AliasKey) ?usize {
        for (self.stack.items, 0..) |f, i| {
            if (f.key.node == key.node and f.key.scope == key.scope) return i;
        }
        return null;
    }
};

fn resAnyType(io: std.Io, wo: stores.WO, r: TypeRes) !myc.AnyType {
    return switch (r) {
        .ty => |t| anyTypeFor(io, wo, t),
        .self_ref => myc.Self(),
    };
}

fn requireType(r: TypeRes) !myc.DynType {
    return switch (r) {
        .ty => |t| t,
        .self_ref => error.InvalidTypeExpr,
    };
}

/// resolveType resolves a spore type expression (a `def` value) to a mycelium
/// dyn.Type. It understands the built-in type constructors (spelled either
/// bare or as `#name` intrinsics) and the prelude aliases; named types are
/// resolved by re-evaluating their `def` AST from `ast_index`, or, for a
/// compound `{pkg}.{symbol}` name, from the imported package's type alias
/// dumped into `file_scope`. Recursive type definitions are closed by an
/// implicit `Tree` binder; `#Tree`/`#Self` provide the explicit form.
pub fn resolveType(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, node: ast_mod.Node) anyerror!myc.DynType {
    var state: TypeResolveState = .{};
    defer state.deinit(allocator);
    return requireType(try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, node, 0, &state));
}

fn resolveTypeRes(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, node: ast_mod.Node, depth: usize, state: *TypeResolveState) anyerror!TypeRes {
    if (depth > max_type_alias_depth) return error.InvalidTypeExpr;
    return switch (tree.asUnion(node)) {
        .Symbol => |s| try resolveTypeSymRes(allocator, io, wo, ro, file_scope, ast_index, tree, s, depth, state),
        .DotPair => blk: {
            var buf: [astx.symbol_name_buf_len]u8 = undefined;
            if (tree.symbolName(node, &buf)) |name| {
                const resolved = resolveTypeSymRes(allocator, io, wo, ro, file_scope, ast_index, tree, name, depth, state) catch |e| switch (e) {
                    error.InvalidTypeExpr => null,
                    else => return e,
                };
                if (resolved) |t| break :blk t;
            }
            break :blk try resolveTypeMemberRes(allocator, io, wo, ro, file_scope, ast_index, tree, node, depth, state);
        },
        // A bare `#Bit` (or the zero-argument `#Product`/`#Sum`) in a type
        // position.
        .Prim => |p| switch (primFromName(p) orelse return error.InvalidTypeExpr) {
            .Bit => .{ .ty = .{ .bit = .{} } },
            .Product => .{ .ty = .{ .product = &.{} } },
            .Sum => .{ .ty = .{ .sum = &.{} } },
            .Self => if (state.tree_depth > 0) .{ .self_ref = {} } else error.InvalidTypeExpr,
            // `#AST` is the type of a quoted node: the value a quote
            // evaluates to.
            .AST => .{ .ty = try typeFromAnyType(allocator, io, ro, try astvalue.anyType(io, wo)) },
            else => error.InvalidTypeExpr,
        },
        .SExpr => |children| try resolveTypeSExprRes(allocator, io, wo, ro, file_scope, ast_index, tree, children, depth, state),
        else => error.InvalidTypeExpr,
    };
}

pub fn resolveTypeSym(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, s: []const u8) anyerror!myc.DynType {
    var state: TypeResolveState = .{};
    defer state.deinit(allocator);
    return requireType(try resolveTypeSymRes(allocator, io, wo, ro, file_scope, ast_index, tree, s, 0, &state));
}

fn resolveTypeSymRes(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, s: []const u8, depth: usize, state: *TypeResolveState) anyerror!TypeRes {
    if (depth > max_type_alias_depth) return error.InvalidTypeExpr;
    if (std.mem.eql(u8, s, "AnyValue")) return .{ .ty = .{ .any_value = .{} } };
    if (std.mem.eql(u8, s, "AnyType")) return .{ .ty = .{ .any_type = .{} } };
    if (std.mem.eql(u8, s, "AnyLazy")) return .{ .ty = .{ .any_lazy = .{} } };
    if (std.mem.eql(u8, s, "Bit")) return .{ .ty = .{ .bit = .{} } };
    if (std.mem.eql(u8, s, "Unit")) return .{ .ty = .{ .product = &.{} } };
    if (std.mem.eql(u8, s, "Empty")) return .{ .ty = .{ .sum = &.{} } };
    if (std.mem.eql(u8, s, "Opaque")) return .{ .ty = .{ .opaque_ = .{} } };
    if (std.mem.eql(u8, s, "Byte")) return .{ .ty = try byteType(io, wo) };
    if (std.mem.eql(u8, s, "String")) return .{ .ty = .{ .list = .{ .elem = try anyTypeFor(io, wo, try byteType(io, wo)) } } };
    if (s.len >= 2 and s[0] == 'B' and isAllDigits(s[1..])) {
        const n = std.fmt.parseInt(u16, s[1..], 10) catch return error.InvalidTypeExpr;
        return .{ .ty = try bitWidthTy(io, wo, n) };
    }
    // A defined type alias: re-evaluate its `def` value as a type expression
    // in the scope of the file that declared it, so a file that follows the
    // alias builds the same descriptor its declaring file built. A recursive
    // back-edge emits a Self reference and marks the target frame to be
    // closed in a Tree descriptor.
    if (ast_index.get(s)) |def| {
        const key = AliasKey{ .node = def.node, .scope = def.scope };
        if (state.find(key)) |idx| {
            state.stack.items[idx].recursive = true;
            return .{ .self_ref = {} };
        }
        try state.stack.append(allocator, .{ .key = key });
        const frame_idx = state.stack.items.len - 1;
        const child = try resolveTypeRes(allocator, io, wo, ro, def.scope, ast_index, tree, def.node, depth + 1, state);
        const recursive = state.stack.items[frame_idx].recursive;
        _ = state.stack.pop();
        if (recursive) {
            const child_ty = try requireType(child);
            // An explicit #Tree already introduced the binder for this cycle.
            if (child_ty == .tree) return .{ .ty = child_ty };
            const node_at = try anyTypeFor(io, wo, child_ty);
            return .{ .ty = .{ .tree = .{ .node = node_at } } };
        }
        return child;
    }
    // A cross-package type alias (`{pkg}.{symbol}`, dumped by dumpPackage): the
    // imported package exports it as a value whose dynamic type is an AnyType,
    // wrapping the resolved descriptor. Unwrap that value to recover the type.
    if (file_scope.get(s)) |v| {
        if (v._type.type2 == myc.Type2.AnyType) {
            var buf: [anyTypeBytes]u8 = undefined;
            const n = try ro.get(io, v.ref.cid, &buf);
            if (n == anyTypeBytes) {
                var at: myc.AnyType = undefined;
                @memcpy(std.mem.asBytes(&at)[0..anyTypeBytes], &buf);
                return .{ .ty = try typeFromAnyType(allocator, io, ro, at) };
            }
        }
    }
    return error.InvalidTypeExpr;
}

/// appendEnumPair appends one explicit `name: value` Enum variant, as read
/// from a ColonPair inside the variant list.
fn appendEnumPair(allocator: std.mem.Allocator, tree: Tree, pair: ast_mod.ColonPair, values: *std.ArrayList(EnumValueLayout)) !void {
    const nm = switch (pair[0].asUnion(tree.buf, tree.nodes)) {
        .Symbol => |s| s,
        else => return error.InvalidTypeExpr,
    };
    const value: u32 = switch (pair[1].asUnion(tree.buf, tree.nodes)) {
        .Number => |s| astx.parseInt(u32, s, 0) catch return error.InvalidTypeExpr,
        else => return error.InvalidTypeExpr,
    };
    try values.append(allocator, .{ .name = nm, .value = value });
}

/// resolveTypeMemberRes resolves a dotted type member access such as
/// `S.field` or `pkg.Type.case`: the longest prefix of the dotted name that
/// resolves to a Struct or TaggedUnion type selects the type, and the
/// remaining segments project through its fields/cases in order. Enum
/// members are values, not types, so they are rejected here.
fn resolveTypeMemberRes(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, node: ast_mod.Node, depth: usize, state: *TypeResolveState) anyerror!TypeRes {
    if (depth > max_type_alias_depth) return error.InvalidTypeExpr;
    var segs: std.ArrayList(ast_mod.Node) = .empty;
    defer segs.deinit(allocator);
    try collectDotSegs(allocator, tree, node, &segs);
    if (segs.items.len < 2) return error.InvalidTypeExpr;

    var prefix_end: usize = segs.items.len - 1;
    while (prefix_end >= 1) : (prefix_end -= 1) {
        var name_buf: [astx.symbol_name_buf_len]u8 = undefined;
        var len: usize = 0;
        var ok = true;
        for (segs.items[0..prefix_end], 0..) |seg, i| {
            const text = tree.symbolText(seg) orelse {
                ok = false;
                break;
            };
            if (i != 0) {
                if (len == name_buf.len) {
                    ok = false;
                    break;
                }
                name_buf[len] = '.';
                len += 1;
            }
            if (text.len > name_buf.len - len) {
                ok = false;
                break;
            }
            @memcpy(name_buf[len..][0..text.len], text);
            len += text.len;
        }
        if (!ok) continue;
        const prefix = resolveTypeSymRes(allocator, io, wo, ro, file_scope, ast_index, tree, name_buf[0..len], depth, state) catch |e| switch (e) {
            error.InvalidTypeExpr => continue,
            else => return e,
        };
        return .{ .ty = try projectTypeMembers(allocator, io, ro, try requireType(prefix), segs.items[prefix_end..], tree, null) };
    }
    return error.InvalidTypeExpr;
}

fn loadTypeAnyCtx(allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, at: myc.AnyType, binder: ?myc.AnyType) anyerror!myc.DynType {
    const ht = try myc.ManagedType.initCtx(io, allocator, ro, at, binder);
    return ht.x;
}

/// projectTypeMembers walks `segs` as field/case names on the Struct or
/// TaggedUnion type `ty`, returning the last member's type.
fn projectTypeMembers(allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, ty: myc.DynType, segs: []const ast_mod.Node, tree: Tree, binder_in: ?myc.AnyType) anyerror!myc.DynType {
    var cur = ty;
    var binder = binder_in;
    for (segs) |seg| {
        if (cur == .tree) {
            const root = try myc.DynType.treeRoot(io, cur.tree);
            cur = try loadTypeAnyCtx(allocator, io, ro, cur.tree.node, root);
            binder = root;
        }
        if (cur != .distinct) return error.InvalidTypeExpr;
        const d = cur.distinct;
        if (try myccanon.isEnum(io, allocator, ro, d)) return error.InvalidTypeExpr;
        const name = tree.symbolText(seg) orelse return error.InvalidTypeExpr;
        const base = try loadTypeAnyCtx(allocator, io, ro, d.base, binder);
        const fields: []align(1) const myc.AnyType = switch (base) {
            .product => |fs| fs,
            .sum => |cs| cs,
            else => return error.InvalidTypeExpr,
        };
        const info = myccanon.getTypeInfo(io, allocator, ro, d) catch return error.InvalidTypeExpr;
        defer myccanon.freeTypeInfo(allocator, info);
        var idx: ?usize = null;
        for (info.fields) |f| {
            if (std.mem.eql(u8, f.name, name)) idx = f.index;
        }
        const i = idx orelse return error.InvalidTypeExpr;
        if (i >= fields.len) return error.InvalidTypeExpr;
        cur = try loadTypeAnyCtx(allocator, io, ro, fields[i], binder);
    }
    return cur;
}

/// collectDotSegs flattens a (left-folded) DotPair into its symbol segments
/// in source order: `a.b.c` becomes [a, b, c].
fn collectDotSegs(allocator: std.mem.Allocator, tree: Tree, node: ast_mod.Node, out: *std.ArrayList(ast_mod.Node)) !void {
    switch (tree.asUnion(node)) {
        .DotPair => |pair| {
            try collectDotSegs(allocator, tree, pair[0], out);
            try collectDotSegs(allocator, tree, pair[1], out);
        },
        .Symbol => try out.append(allocator, node),
        else => return error.InvalidTypeExpr,
    }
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
pub fn resolveStructLayout(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, node: ast_mod.Node) anyerror!?StructLayout {
    var state: TypeResolveState = .{};
    defer state.deinit(allocator);
    return resolveStructLayoutDepth(allocator, io, wo, ro, file_scope, ast_index, tree, node, 0, &state);
}

/// typeFieldsFromBody extracts a Struct or TaggedUnion declaration's fields
/// from its value: a Spore whose exported symbols name the fields in order
/// (`(#Struct {.a = String .b = String})`). Locals and bare statements have
/// no meaning in a type declaration, and the removed `{name = Type}` form is
/// rejected, both with InvalidTypeExpr.
fn typeFieldsFromBody(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, body: ast_mod.Spore, depth: usize, state: *TypeResolveState) anyerror![]StructLayoutField {
    var fields: std.ArrayList(StructLayoutField) = .empty;
    errdefer fields.deinit(allocator);
    var it = ElementIterator{ .tree = tree, .spore = body };
    while (it.next()) |elem| switch (elem) {
        .bind => |b| {
            if (tree.labelKind(b.label) != .@"export") return error.InvalidTypeExpr;
            try fields.append(allocator, .{
                .name = tree.labelName(b.label),
                .ty = try requireType(try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, b.value, depth, state)),
            });
        },
        .loose => |node| if (!ast_mod.isLayout(node)) return error.InvalidTypeExpr,
    };
    return fields.toOwnedSlice(allocator);
}

pub fn resolveStructLayoutDepth(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, node: ast_mod.Node, depth: usize, state: *TypeResolveState) anyerror!?StructLayout {
    if (depth >= max_type_alias_depth) return null;
    switch (tree.asUnion(node)) {
        // A Symbol is a defined type: follow its `def` value, resolved in the
        // declaring file's scope.
        .Symbol => |s| {
            if (ast_index.get(s)) |def| {
                return resolveStructLayoutDepth(allocator, io, wo, ro, def.scope, ast_index, tree, def.node, depth + 1, state);
            }
            // A symbol imported from a package this compile did not compile:
            // rebuild the layout from the imported type's posted descriptor.
            return structLayoutFromScope(allocator, io, ro, file_scope, s);
        },
        .DotPair => {
            var buf: [astx.symbol_name_buf_len]u8 = undefined;
            if (tree.symbolName(node, &buf)) |s| {
                if (try structLayoutFromScope(allocator, io, ro, file_scope, s)) |layout| return layout;
            }
            // A member access on a type (`S.inner`): resolve the projected
            // type and rebuild its layout when it is a Struct.
            const ty = requireType(resolveTypeMemberRes(allocator, io, wo, ro, file_scope, ast_index, tree, node, depth, state) catch return null) catch return null;
            if (ty != .distinct) return null;
            if (!try myccanon.isStruct(ty.distinct)) return null;
            return layoutFromDistinct(StructLayout, .product, allocator, io, ro, ty.distinct);
        },
        .SExpr => |children| {
            if (children.len != 2) return null;
            const head = switch (children[0].asUnion(tree.buf, tree.nodes)) {
                .Prim => |p| primFromName(p) == .Struct,
                else => false,
            };
            if (!head) return null;
            const fields = switch (children[1].asUnion(tree.buf, tree.nodes)) {
                .Spore => |body| try typeFieldsFromBody(allocator, io, wo, ro, file_scope, ast_index, tree, body, depth, state),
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
pub fn buildStructType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, layout: StructLayout) anyerror!struct { d: myc.DistinctType, at: myc.AnyType } {
    var fields = try alloc.allocWithOptions(myc.AnyType, layout.fields.len, std.mem.Alignment.@"1", null);
    defer alloc.free(fields);
    for (layout.fields, 0..) |f, i| fields[i] = try anyTypeFor(io, wo, f.ty);
    const base = try structAnyType(alloc, io, wo, .product, fields);
    const info = try buildTypeInfo(alloc, layout.fields);
    defer alloc.free(info.fields);
    const d = try myccanon.annotatedType(io, wo, alloc, info, base);
    return .{ .d = d, .at = try distinctAnyType(alloc, io, wo, d) };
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
pub fn resolveUnionLayout(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, node: ast_mod.Node) anyerror!?UnionLayout {
    var state: TypeResolveState = .{};
    defer state.deinit(allocator);
    return resolveUnionLayoutDepth(allocator, io, wo, ro, file_scope, ast_index, tree, node, 0, &state);
}

pub fn resolveUnionLayoutDepth(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, node: ast_mod.Node, depth: usize, state: *TypeResolveState) anyerror!?UnionLayout {
    if (depth >= max_type_alias_depth) return null;
    switch (tree.asUnion(node)) {
        // A Symbol is a defined type: follow its `def` value, resolved in the
        // declaring file's scope.
        .Symbol => |s| {
            if (ast_index.get(s)) |def| {
                return resolveUnionLayoutDepth(allocator, io, wo, ro, def.scope, ast_index, tree, def.node, depth + 1, state);
            }
            // A symbol imported from a package this compile did not compile:
            // rebuild the layout from the imported type's posted descriptor.
            return unionLayoutFromScope(allocator, io, ro, file_scope, s);
        },
        .DotPair => {
            var buf: [astx.symbol_name_buf_len]u8 = undefined;
            if (tree.symbolName(node, &buf)) |s| {
                if (try unionLayoutFromScope(allocator, io, ro, file_scope, s)) |layout| return layout;
            }
            // A member access on a type (`U.nested`): resolve the projected
            // type and rebuild its layout when it is a TaggedUnion.
            const ty = requireType(resolveTypeMemberRes(allocator, io, wo, ro, file_scope, ast_index, tree, node, depth, state) catch return null) catch return null;
            if (ty != .distinct) return null;
            if (!try myccanon.isTaggedUnion(ty.distinct)) return null;
            return layoutFromDistinct(UnionLayout, .sum, allocator, io, ro, ty.distinct);
        },
        .SExpr => |children| {
            if (children.len != 2) return null;
            const head = switch (children[0].asUnion(tree.buf, tree.nodes)) {
                .Prim => |p| primFromName(p) == .TaggedUnion,
                else => false,
            };
            if (!head) return null;
            const fields = switch (children[1].asUnion(tree.buf, tree.nodes)) {
                .Spore => |body| try typeFieldsFromBody(allocator, io, wo, ro, file_scope, ast_index, tree, body, depth, state),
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
pub fn buildUnionType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, layout: UnionLayout) anyerror!struct { d: myc.DistinctType, at: myc.AnyType } {
    var fields = try alloc.allocWithOptions(myc.AnyType, layout.fields.len, std.mem.Alignment.@"1", null);
    defer alloc.free(fields);
    for (layout.fields, 0..) |f, i| fields[i] = try anyTypeFor(io, wo, f.ty);
    const base = try structAnyType(alloc, io, wo, .sum, fields);
    const info = try buildTypeInfo(alloc, layout.fields);
    defer alloc.free(info.fields);
    const d = try myccanon.annotatedType(io, wo, alloc, info, base);
    return .{ .d = d, .at = try distinctAnyType(alloc, io, wo, d) };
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
pub fn buildClosureType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, in_at: myc.AnyType, out_at: myc.AnyType, ctx_at: myc.AnyType) !ClosureParts {
    const proc_at = try myc.AnyType.init(myc.ProcType, io, wo, .{
        .in = try structAnyType(alloc, io, wo, .product, &.{ ctx_at, in_at }),
        .out = out_at,
    });
    const fields = try alloc.allocWithOptions(myc.AnyType, 2, std.mem.Alignment.@"1", null);
    defer alloc.free(fields);
    fields[0] = ctx_at;
    fields[1] = proc_at;
    const base = try structAnyType(alloc, io, wo, .product, fields);
    const d = try myccanon.annotatedClosureType(io, wo, base);
    return .{ .d = d, .at = try distinctAnyType(alloc, io, wo, d) };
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
/// n]`, matching myccanon.EnumBase. A one-bit enum is an Array too, distinct
/// from the leaf Bit (a lone bit, e.g. bool).
pub fn enumBaseType(io: std.Io, wo: stores.WO, n: u32) !myc.DynType {
    return cg.bitWidthTy(io, wo, n);
}

/// buildEnumType resolves an Enum layout into its Distinct value: base is
/// `Array[Bit, nbits]` and mark is the myccanon EnumInfo. The returned AnyType
/// is the posted Distinct descriptor.
pub fn buildEnumType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, nbits: u32, layout: EnumLayout) anyerror!BuiltEnum {
    inline for (0..myccanon.enum_max_width + 1) |k| {
        if (nbits == k) return buildEnumTypeN(alloc, k, io, wo, layout);
    }
    return error.InvalidTypeExpr;
}

fn buildEnumTypeN(alloc: std.mem.Allocator, comptime n: comptime_int, io: std.Io, wo: stores.WO, layout: EnumLayout) anyerror!BuiltEnum {
    const Base = myccanon.EnumBase(n);
    const base = try anyTypeFor(io, wo, try enumBaseType(io, wo, n));
    const infos = try alloc.alloc(myccanon.EnumValue(Base), layout.values.len);
    defer alloc.free(infos);
    for (layout.values, 0..) |v, i| {
        infos[i] = .{ .name = v.name, .value = @intCast(v.value) };
    }
    const info = myccanon.EnumInfo(Base){ .values = infos };
    const d = try myccanon.annotatedEnumType(Base, io, wo, info, base);
    return .{ .d = d, .at = try distinctAnyType(alloc, io, wo, d) };
}

/// fileScopeAnyType resolves `s` in the file scope and unwraps a value whose
/// dynamic type is an AnyType into the AnyType it carries (the same unwrap
/// resolveTypeSym applies to cross-package type aliases). Returns null when
/// `s` is absent or not an AnyType-carrying value.
fn fileScopeAnyType(io: std.Io, ro: stores.RO, file_scope: *const FileScope, s: []const u8) !?myc.AnyType {
    const v = file_scope.get(s) orelse return null;
    if (v._type.type2 != myc.Type2.AnyType) return null;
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
/// resolved in the file scope (a symbol imported from a package this compile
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

pub fn resolveTypeSExpr(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, children: []const ast_mod.Node) anyerror!myc.DynType {
    var state: TypeResolveState = .{};
    defer state.deinit(allocator);
    return requireType(try resolveTypeSExprRes(allocator, io, wo, ro, file_scope, ast_index, tree, children, 0, &state));
}

fn resolveTypeSExprRes(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, children: []const ast_mod.Node, depth: usize, state: *TypeResolveState) anyerror!TypeRes {
    if (depth > max_type_alias_depth) return error.InvalidTypeExpr;
    if (children.len == 0) return error.InvalidTypeExpr;
    const tn: ?TypeName = switch (children[0].asUnion(tree.buf, tree.nodes)) {
        // The type constructor spelled as a `#name` intrinsic.
        .Prim => |p| switch (primFromName(p) orelse return error.InvalidTypeExpr) {
            .Product => .product,
            .Sum => .sum,
            .List => .list,
            .Array => .array,
            .Port => .port,
            .Ref => .ref,
            .Run => .run,
            .Proc => .proc,
            .Struct => .@"struct",
            .TaggedUnion => .@"union",
            .Enum => .@"enum",
            .Closure => .closure,
            .Base => .base,
            .Tree => .tree,
            else => null,
        },
        else => null,
    };
    const kind = tn orelse return error.InvalidTypeExpr;

    switch (kind) {
        .product => {
            var fields: std.ArrayList(myc.AnyType) = .empty;
            defer fields.deinit(allocator);
            try collectFieldsRes(allocator, io, wo, ro, file_scope, ast_index, tree, children, &fields, depth, state);
            const slice = try allocator.allocWithOptions(myc.AnyType, fields.items.len, std.mem.Alignment.@"1", null);
            @memcpy(slice, fields.items);
            return .{ .ty = .{ .product = slice } };
        },
        .sum => {
            var fields: std.ArrayList(myc.AnyType) = .empty;
            defer fields.deinit(allocator);
            try collectFieldsRes(allocator, io, wo, ro, file_scope, ast_index, tree, children, &fields, depth, state);
            const slice = try allocator.allocWithOptions(myc.AnyType, fields.items.len, std.mem.Alignment.@"1", null);
            @memcpy(slice, fields.items);
            return .{ .ty = .{ .sum = slice } };
        },
        .list => {
            if (children.len != 2) return error.InvalidTypeExpr;
            const elem = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[1], depth, state);
            return .{ .ty = .{ .list = .{ .elem = try resAnyType(io, wo, elem) } } };
        },
        .array => {
            if (children.len != 3) return error.InvalidTypeExpr;
            const elem = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[1], depth, state);
            const len: u32 = switch (children[2].asUnion(tree.buf, tree.nodes)) {
                .Number => |s| astx.parseInt(u32, s, 0) catch return error.InvalidTypeExpr,
                else => return error.InvalidTypeExpr,
            };
            return .{ .ty = .{ .array = .{ .elem = try resAnyType(io, wo, elem), .len = len } } };
        },
        .port => {
            if (children.len != 3) return error.InvalidTypeExpr;
            const motor = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[1], depth, state);
            const sensor = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[2], depth, state);
            return .{ .ty = .{ .port = .{
                .motor = try resAnyType(io, wo, motor),
                .sensor = try resAnyType(io, wo, sensor),
            } } };
        },
        .ref => {
            if (children.len != 2) return error.InvalidTypeExpr;
            const elem = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[1], depth, state);
            return .{ .ty = .{ .ref = .{ .elem = try resAnyType(io, wo, elem) } } };
        },
        .run => {
            if (children.len != 2) return error.InvalidTypeExpr;
            const elem = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[1], depth, state);
            return .{ .ty = .{ .run = .{ .elem = try resAnyType(io, wo, elem) } } };
        },
        .@"struct" => {
            if (children.len != 2) return error.InvalidTypeExpr;
            const fields = try typeFieldsFromBody(allocator, io, wo, ro, file_scope, ast_index, tree, switch (children[1].asUnion(tree.buf, tree.nodes)) {
                .Spore => |body| body,
                else => return error.InvalidTypeExpr,
            }, depth, state);
            defer allocator.free(fields);
            const built = try buildStructType(allocator, io, wo, .{ .fields = fields });
            return .{ .ty = .{ .distinct = built.d } };
        },
        .@"union" => {
            if (children.len != 2) return error.InvalidTypeExpr;
            const fields = try typeFieldsFromBody(allocator, io, wo, ro, file_scope, ast_index, tree, switch (children[1].asUnion(tree.buf, tree.nodes)) {
                .Spore => |body| body,
                else => return error.InvalidTypeExpr,
            }, depth, state);
            defer allocator.free(fields);
            const built = try buildUnionType(allocator, io, wo, .{ .fields = fields });
            return .{ .ty = .{ .distinct = built.d } };
        },
        .@"enum" => {
            if (children.len != 3) return error.InvalidTypeExpr;
            const nbits: u32 = switch (children[1].asUnion(tree.buf, tree.nodes)) {
                .Number => |s| astx.parseInt(u32, s, 0) catch return error.InvalidTypeExpr,
                else => return error.InvalidTypeExpr,
            };
            if (nbits > myccanon.enum_max_width) return error.InvalidTypeExpr;

            var values: std.ArrayList(EnumValueLayout) = .empty;
            defer values.deinit(allocator);
            switch (children[2].asUnion(tree.buf, tree.nodes)) {
                .Tuple => |items| {
                    var i: u32 = 0;
                    for (items) |item| {
                        switch (item.asUnion(tree.buf, tree.nodes)) {
                            .Newline, .Comment => continue,
                            .Symbol => |s| try values.append(allocator, .{ .name = s, .value = i }),
                            .ColonPair => |pair| try appendEnumPair(allocator, tree, pair, &values),
                            else => return error.InvalidTypeExpr,
                        }
                        i += 1;
                    }
                },
                .Spore => |body| {
                    var i: u32 = 0;
                    var it = ElementIterator{ .tree = tree, .spore = body };
                    while (it.next()) |elem| {
                        switch (elem) {
                            .loose => |item| switch (item.asUnion(tree.buf, tree.nodes)) {
                                .Newline, .Comment => continue,
                                .Symbol => |s| try values.append(allocator, .{ .name = s, .value = i }),
                                .ColonPair => |pair| try appendEnumPair(allocator, tree, pair, &values),
                                else => return error.InvalidTypeExpr,
                            },
                            .bind => return error.InvalidTypeExpr,
                        }
                        i += 1;
                    }
                },
                else => return error.InvalidTypeExpr,
            }
            if (nbits < 32) {
                const limit = @as(u32, 1) << @intCast(nbits);
                for (values.items) |v| {
                    if (v.value >= limit) return error.InvalidTypeExpr;
                }
            }
            const built = try buildEnumType(allocator, io, wo, nbits, .{ .values = values.items });
            return .{ .ty = .{ .distinct = built.d } };
        },
        .proc => {
            if (children.len != 3) return error.InvalidTypeExpr;
            const in = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[1], depth, state);
            const out = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[2], depth, state);
            return .{ .ty = .{ .proc = .{ .in = try resAnyType(io, wo, in), .out = try resAnyType(io, wo, out) } } };
        },
        .closure => {
            if (children.len != 4) return error.InvalidTypeExpr;
            const in_ty = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[1], depth, state);
            const out_ty = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[2], depth, state);
            const ctx_ty = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[3], depth, state);
            const built = try buildClosureType(allocator, io, wo, try resAnyType(io, wo, in_ty), try resAnyType(io, wo, out_ty), try resAnyType(io, wo, ctx_ty));
            return .{ .ty = .{ .distinct = built.d } };
        },
        .base => {
            if (children.len != 2) return error.InvalidTypeExpr;
            const t = try requireType(try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[1], depth, state));
            if (t != .distinct) return error.InvalidTypeExpr;
            return .{ .ty = try typeFromAnyType(allocator, io, ro, t.distinct.base) };
        },
        .tree => {
            if (children.len != 2) return error.InvalidTypeExpr;
            state.tree_depth += 1;
            defer state.tree_depth -= 1;
            const node_res = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, children[1], depth, state);
            const node_ty = try requireType(node_res);
            const node_at = try anyTypeFor(io, wo, node_ty);
            return .{ .ty = .{ .tree = .{ .node = node_at } } };
        },
    }
}

/// collectFields resolves each positional field type in a `(Product T ...)` or
/// `(Sum T ...)` and appends its serialized AnyType. Products and Sums are
/// structural: their type expressions are positional, never name-keyed
/// (named fields belong to `#Struct`/`#TaggedUnion`).
pub fn collectFields(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, children: []const ast_mod.Node, out: *std.ArrayList(myc.AnyType)) anyerror!void {
    var state: TypeResolveState = .{};
    defer state.deinit(allocator);
    return collectFieldsRes(allocator, io, wo, ro, file_scope, ast_index, tree, children, out, 0, &state);
}

fn collectFieldsRes(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, children: []const ast_mod.Node, out: *std.ArrayList(myc.AnyType), depth: usize, state: *TypeResolveState) anyerror!void {
    if (depth > max_type_alias_depth) return error.InvalidTypeExpr;
    if (children.len == 1) return; // empty (Product)/(Sum)
    for (children[1..]) |c| {
        const ft = try resolveTypeRes(allocator, io, wo, ro, file_scope, ast_index, tree, c, depth, state);
        try out.append(allocator, try resAnyType(io, wo, ft));
    }
}

/// resolveRetType extends retExpected: an SExpr return type (e.g.
/// `(Maybe AnyValue)`, `(Product ...)`, `(Sum B8 B16)`) that retExpected leaves
/// unresolved is expanded (macro heads) and resolved to its full mycelium
/// type. This gives a recursion a concrete return shape to normalize against.
/// The special return symbols (AnyValue/Unit/B<n>) keep retExpected's exact
/// behavior; a named type alias (e.g. a def'd `Mount`) resolves to its full
/// type, so a lambda-valued def's Proc carries a real return descriptor.
pub fn resolveRetType(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, ab: *astx.Builder, macros: *const MacroIndex, ret: ast_mod.Node) anyerror!?myc.DynType {
    const tree = ab.tree();
    // A qualified name (`ns.NS`) is always a named type: resolve it directly.
    if (ret.tag == .DotPair) {
        return resolveType(alloc, io, wo, ro, file_scope, ast_index, tree, ret) catch null;
    }
    if (ret.tag == .Symbol) {
        const s = tree.symbolText(ret) orelse return null;
        if (std.mem.eql(u8, s, "AnyValue")) return null;
        if (std.mem.eql(u8, s, "Unit")) return null;
        // A `B<n>` symbol constrains the body to a bit string of that width;
        // resolveTypeSym expands it to Bit (n == 1) or Array[Bit, n].
        return resolveType(alloc, io, wo, ro, file_scope, ast_index, tree, ret) catch null;
    }
    // A bare type primitive (`#Bit`, `#AST`, `#Product`, ...) resolves like a
    // named type.
    if (ret.tag == .Prim) {
        return resolveType(alloc, io, wo, ro, file_scope, ast_index, tree, ret) catch null;
    }
    if (ret.tag != .SExpr) return null;
    const expanded: ?ast_mod.Node = try expandMacroSyntax(ab, macros, ret);
    const ty_node = expanded orelse ret;
    const ty_tree = ab.tree();
    const tag = ty_node.tag;
    if (tag != .SExpr and tag != .Symbol and tag != .DotPair) return null;
    return resolveType(alloc, io, wo, ro, file_scope, ast_index, ty_tree, ty_node) catch null;
}

/// retExpected derives an expected mycelium type from a lambda's return-type
/// expression. The symbols `AnyValue` and `Unit` mean "no constraint"; a
/// `B<n>` symbol constrains the body to a bit string of that width. Unknown
/// or unsupported widths yield null (no constraint), falling back to the
/// normal translation rules.
pub fn retExpected(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, ro: stores.RO, file_scope: *const FileScope, ast_index: *const AstIndex, tree: Tree, ret: ast_mod.Node) !?myc.DynType {
    // A `(Port M S)` return type resolves to the structural Port type with
    // M/S as the motor/sensor descriptors.
    if (ret.tag == .SExpr) {
        const children = tree.asUnion(ret).SExpr;
        if (children.len > 0) {
            const head = switch (children[0].asUnion(tree.buf, tree.nodes)) {
                .Prim => |p| primFromName(p) == .Port,
                else => false,
            };
            if (head) {
                return resolveType(alloc, io, wo, ro, file_scope, ast_index, tree, ret) catch null;
            }
        }
        return null;
    }
    const s = switch (tree.asUnion(ret)) {
        .Symbol => |s| s,
        else => return null,
    };
    if (std.mem.eql(u8, s, "AnyValue")) return .{ .any_value = .{} };
    if (std.mem.eql(u8, s, "AnyLazy")) return .{ .any_lazy = .{} };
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
pub fn paramWidth(tree: Tree, annot: ast_mod.Node) ?u16 {
    const s = switch (tree.asUnion(annot)) {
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
        // The entry now exists with an undefined value: roll it back if owning
        // the key fails, so no later lookup or walk reads undefined.
        const owned = self.allocator.dupe(u8, key) catch |err| {
            _ = self.map.remove(key);
            return err;
        };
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
pub const LabelKind = astx.LabelKind;

pub fn classifyLabel(tree: Tree, label: ast_mod.Node) LabelKind {
    return tree.labelKind(label);
}

/// resolveHeadPrim returns the primitive an SExpr's head denotes. A primitive
/// is only ever spelled as a `#name` token at the head of an SExpr — bare
/// symbols never resolve to primitives, so any other head (a plain symbol or
/// a literal) returns null and the caller falls back to macro expansion or
/// function application. A `#name` head naming an unknown primitive returns
/// null too, so the caller reports the semantic error.
pub fn resolveHeadPrim(tree: Tree, children: []const ast_mod.Node) ?Prim {
    if (children.len == 0) return null;
    return switch (children[0].asUnion(tree.buf, tree.nodes)) {
        .Prim => |p| primFromName(p),
        else => null,
    };
}

pub fn isImport(tree: Tree, children: []const ast_mod.Node) bool {
    if (children.len == 0) return false;
    const p = resolveHeadPrim(tree, children) orelse return false;
    return p == .import;
}

/// importPath extracts the package path from an import SExpr's arguments
/// (`(#import "path")`). Comments and newlines are ignored. It requires
/// exactly one String argument, returning ImportArity when the count is wrong
/// and ImportPath when the argument is not a String. The returned path is the
/// literal's decoded value, owned by `alloc`.
pub fn importPath(alloc: std.mem.Allocator, tree: Tree, children: []const ast_mod.Node) anyerror![]u8 {
    var path: ?ast_mod.Node = null;
    var count: usize = 0;
    for (children[1..]) |c| switch (c.asUnion(tree.buf, tree.nodes)) {
        .Comment, .Newline => {},
        .String => {
            count += 1;
            path = c;
        },
        else => return error.ImportPath,
    };
    if (count != 1) return error.ImportArity;
    return tree.stringValue(alloc, path.?);
}

/// MacroCall is a detected macro call: the definition its head resolves to
/// and the argument forms.
pub const MacroCall = struct {
    def: MacroDef,
    args: []const ast_mod.Node,
};

/// macroCall reports the macro `node` calls, or null when it is not a macro
/// call. A macro call is an SExpr whose head is a Symbol naming a macro.
pub fn macroCall(tree: Tree, macros: *const MacroIndex, node: ast_mod.Node) ?MacroCall {
    const children = switch (tree.asUnion(node)) {
        .SExpr => |c| c,
        else => return null,
    };
    if (children.len == 0) return null;
    const head = switch (children[0].asUnion(tree.buf, tree.nodes)) {
        .Symbol => |s| s,
        else => return null,
    };
    const def = macros.get(head) orelse return null;
    return .{ .def = def, .args = children[1..] };
}

/// fnrDefn validates a `(#fnr (params) body)` value and returns the extracted
/// definition. The head must already resolve to the `#fnr` primitive. `#fnr`
/// requires exactly two arguments; the first must be an SExpr list of
/// symbols, the second is the (unexpanded) template body.
pub fn fnrDefn(alloc: std.mem.Allocator, tree: Tree, value: ast_mod.Node) anyerror!FnrDef {
    const children = tree.asUnion(value).SExpr;
    if (children.len != 3) return error.FnrArity;
    const params = switch (children[1].asUnion(tree.buf, tree.nodes)) {
        .SExpr => |p| p,
        else => return error.ExpectedMacroParams,
    };
    for (params) |p| {
        if (p.tag != .Symbol) return error.ExpectedMacroParams;
    }
    // Copy the parameter Nodes: `params` is a slice into the Builder's node
    // array, which later parses and macro expansions reallocate, yet a macro
    // definition is expanded long after it is collected. The parameters are
    // Symbol leaves, whose Nodes index the append-only buffer, so copying the
    // Nodes preserves them. The page allocator owns the copy for the life of
    // the compiler process, matching the other long-lived compile-time data.
    const stable = try alloc.dupe(ast_mod.Node, params);
    return .{ .params = stable, .body = children[2] };
}

/// expandFnr substitutes a find-and-replace macro call's arguments into its
/// template body and returns the expanded node.
pub fn expandFnr(ab: *astx.Builder, def: FnrDef, args: []const ast_mod.Node) !ast_mod.Node {
    if (args.len != def.params.len) return error.MacroArity;
    return astx.substitute(ab, def.params, args, def.body);
}

/// expandMacroSyntax expands a macro call with only the syntactic form
/// available: a `#fnr` template is substituted, while a function macro is
/// rejected with MacroNotSupportedHere (its evaluation needs the compiler's
/// MVM, which return-type annotations do not carry yet). null means `node`
/// is not a macro call.
pub fn expandMacroSyntax(ab: *astx.Builder, macros: *const MacroIndex, node: ast_mod.Node) !?ast_mod.Node {
    const call = macroCall(ab.tree(), macros, node) orelse return null;
    return switch (call.def) {
        .fnr => |d| @as(?ast_mod.Node, try expandFnr(ab, d, call.args)),
        .func => error.MacroNotSupportedHere,
    };
}

/// macroLambda resolves a function macro's function expression to its lambda
/// node: a lambda literal resolves to itself, and a symbol or dotted name
/// resolves through the AstIndex when it names a def'd lambda. Returns null
/// when the expression is neither (e.g. a forward reference to a def that has
/// not been collected, or something that is not a function at all).
pub fn macroLambda(ast_index: *const AstIndex, tree: Tree, fn_node: ast_mod.Node) ?ast_mod.Node {
    switch (tree.asUnion(fn_node)) {
        .Lambda => return fn_node,
        .Symbol => |s| {
            const def = ast_index.get(s) orelse return null;
            return if (def.node.tag == .Lambda) def.node else null;
        },
        .DotPair => {
            var buf: [astx.symbol_name_buf_len]u8 = undefined;
            const s = tree.symbolName(fn_node, &buf) orelse return null;
            const def = ast_index.get(s) orelse return null;
            return if (def.node.tag == .Lambda) def.node else null;
        },
        else => return null,
    }
}

/// validateMacroFn checks that a function macro's lambda takes only #AST
/// parameters and returns #AST, returning the parameter count. A lambda that
/// cannot be resolved, or an annotation that is not #AST, is an error.
pub fn validateMacroFn(
    allocator: std.mem.Allocator,
    io: std.Io,
    wo: stores.WO,
    ro: stores.RO,
    file_scope: *const FileScope,
    ast_index: *const AstIndex,
    tree: Tree,
    lambda: ast_mod.Node,
) anyerror!usize {
    const lam = tree.lambda(lambda);
    const inputs = tree.inputs(lam.input);
    const ast_ty = try astvalue.anyType(io, wo);
    for (inputs) |pair| {
        const t = resolveType(allocator, io, wo, ro, file_scope, ast_index, tree, pair[1]) catch return error.MacroParamNotAST;
        const at = anyTypeFor(io, wo, t) catch return error.MacroParamNotAST;
        if (at.type2 != ast_ty.type2 or at.ref.cid != ast_ty.ref.cid) return error.MacroParamNotAST;
    }
    const ret = resolveType(allocator, io, wo, ro, file_scope, ast_index, tree, lam.out_type) catch return error.MacroReturnNotAST;
    const ret_at = anyTypeFor(io, wo, ret) catch return error.MacroReturnNotAST;
    if (ret_at.type2 != ast_ty.type2 or ret_at.ref.cid != ast_ty.ref.cid) return error.MacroReturnNotAST;
    return inputs.len;
}

/// macroFnDefn validates a `(#macro fn)` value: the head must resolve to the
/// new `#macro` primitive, and exactly one function expression must follow.
/// A lambda literal (or a resolvable named lambda) is checked immediately;
/// a forward reference to a def'd lambda is checked at its first expansion,
/// when the AstIndex is complete.
pub fn macroFnDefn(
    allocator: std.mem.Allocator,
    io: std.Io,
    wo: stores.WO,
    ro: stores.RO,
    tree: Tree,
    file_scope: *const FileScope,
    ast_index: *const AstIndex,
    value: ast_mod.Node,
) anyerror!FuncDef {
    const children = tree.asUnion(value).SExpr;
    if (children.len != 2) return error.MacroFnArity;
    const fn_node = children[1];
    if (macroLambda(ast_index, tree, fn_node)) |lambda| {
        _ = try validateMacroFn(allocator, io, wo, ro, file_scope, ast_index, tree, lambda);
    } else switch (tree.asUnion(fn_node)) {
        .Lambda, .Symbol, .DotPair => {},
        else => return error.ExpectedMacroFn,
    }
    return .{ .fn_node = fn_node, .scope = file_scope };
}
