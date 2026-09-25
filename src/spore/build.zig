const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const mvm = @import("mvm");
const compiler = @import("compiler/compiler.zig");
const spore = @import("root.zig");

// StdLib is the standard library source, embedded at compile time as a
// JSONSource whose keys are package paths relative to the stdlib root. The
// Builder appends it automatically, namespaced under "core:", so imports of
// standard library packages are written "core:<path>".
const StdLib = JSONSource.init(@import("spore_stdlib").json);

// stdLibSource returns the embedded spore standard library as a Source
// namespaced under "core:". Callers that list sources explicitly use this so
// the stdlib is reachable as "core:<path>" and never as an unnamed catch-all.
pub fn stdLibSource() Source {
    var s = StdLib.source();
    s.prefix = "core:";
    return s;
}

const File = compiler.File;
const FileSlice = compiler.FileSlice;
const Module = spore.Module;
const Compiler = compiler.Compiler;

const Diagnostics = compiler.Diagnostics;
const preamble = compiler.preamble;
const ModuleImporter = compiler.ModuleImporter;

// Source resolves a package path to the source files that make it up. It is
// a vtable-erased callback; holding types keep whatever state they need.
//
// A `prefix` namespaces the paths this source owns. Standard libraries use
// "core:" and "want:"; the worktree is unnamed (prefix ""), so its paths are
// module-relative. An import may name a source explicitly with its prefix
// (e.g. "core:ns", "want:build"); without a prefix it resolves in the source
// that contains the importing file (see Builder.qualify).
pub const Source = struct {
    prefix: []const u8 = "",
    data: *anyopaque,
    func: *const fn (data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice,
    // is_file reports whether `path` names a single file (rather than a
    // directory/package) in this source. `path` is prefix-stripped before the
    // callback runs; ImportNotFound means this source has no such path.
    is_file: *const fn (data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!bool,

    // import returns ImportNotFound unless `path` starts with `prefix`; when
    // it does, it strips the prefix and dispatches the remainder to `func`.
    pub fn import(self: Source, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !FileSlice {
        if (!std.mem.startsWith(u8, path, self.prefix)) {
            return error.ImportNotFound;
        }
        return self.func(self.data, io, alloc, path[self.prefix.len..]);
    }

    // isFile reports whether `path` resolves to a file in this source.
    pub fn isFile(self: Source, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !bool {
        if (!std.mem.startsWith(u8, path, self.prefix)) {
            return error.ImportNotFound;
        }
        return self.is_file(self.data, io, alloc, path[self.prefix.len..]);
    }
};

// WantFSSource produces FileSlices from a wantfs.Segment. It is created per
// build; io and allocation are passed through the callback args.
pub const WantFSSource = struct {
    ro: stores.RO,
    segment: wantfs.Segment,

    pub fn init(ro: stores.RO, segment: wantfs.Segment) WantFSSource {
        return .{ .ro = ro, .segment = segment };
    }

    // source erases the importer into a Source callback bound to this
    // instance.
    pub fn source(self: *WantFSSource) Source {
        return .{ .data = @ptrCast(self), .func = wantfsImportFn, .is_file = wantfsIsFileFn };
    }

    // load materializes the FileSlice for `path` out of the Segment.
    fn load(self: *WantFSSource, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !FileSlice {
        const entries = try decodeEntries(alloc, io, self.ro, self.segment);
        defer freeEntries(alloc, entries);

        if (try isDir(entries, path)) {
            return collectDir(alloc, io, self.ro, entries, path);
        }

        // Only regular spore source files are imported.
        if (!std.mem.endsWith(u8, path, ".sp")) return error.ImportNotFound;

        const contents = try readFile(alloc, io, self.ro, entries, path);
        errdefer alloc.free(contents);

        const name = try alloc.dupe(u8, basename(path));
        errdefer alloc.free(name);
        const out = try alloc.alloc(File, 1);
        errdefer alloc.free(out);
        out[0] = .{ .name = name, .contents = contents };
        return out;
    }

    // isFile reports whether `path` resolves to a single spore source file.
    fn isFile(self: *WantFSSource, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !bool {
        const entries = try decodeEntries(alloc, io, self.ro, self.segment);
        defer freeEntries(alloc, entries);

        if (try isDir(entries, path)) return false;
        if (!std.mem.endsWith(u8, path, ".sp")) return error.ImportNotFound;
        return true;
    }
};

fn wantfsImportFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice {
    const wf: *WantFSSource = @ptrCast(@alignCast(data));
    return wf.load(io, alloc, path);
}

fn wantfsIsFileFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!bool {
    const wf: *WantFSSource = @ptrCast(@alignCast(data));
    return wf.isFile(io, alloc, path);
}

// JSONSource produces FileSlices from a JSON object whose keys are package
// paths and whose values are the corresponding file contents. It is backed by
// the raw `data` JSON text and, like WantFSSource, only depends on the io and
// allocator passed through the callback.
pub const JSONSource = struct {
    data: []const u8,

    pub fn init(data: []const u8) JSONSource {
        return .{ .data = data };
    }

    // source erases the importer into a Source callback bound to this
    // instance.
    pub fn source(self: *const JSONSource) Source {
        return .{ .data = @ptrCast(@constCast(self)), .func = jsonImportFn, .is_file = jsonIsFileFn };
    }

    // load materializes the FileSlice for `path` out of the JSON object.
    fn load(self: *const JSONSource, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !FileSlice {
        _ = io;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, self.data, .{});
        defer parsed.deinit();

        const entries = switch (parsed.value) {
            .object => |obj| obj,
            else => return error.NotJSONObject,
        };

        var files: std.ArrayList(File) = .empty;
        errdefer {
            for (files.items) |file| {
                alloc.free(file.contents);
                alloc.free(file.name);
            }
            files.deinit(alloc);
        }

        // A single file whose key is exactly `path`. Only spore source files are
        // imported.
        if (entries.get(path)) |v| {
            if (!std.mem.endsWith(u8, path, ".sp")) return error.ImportNotFound;
            const contents = try alloc.dupe(u8, v.string);
            errdefer alloc.free(contents);
            try files.append(alloc, .{ .name = try alloc.dupe(u8, basename(path)), .contents = contents });
            return files.toOwnedSlice(alloc);
        }

        // Otherwise select immediate children under `path` ending in `.sp`.
        const has_path = path.len > 0;
        var it = entries.iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            const content = kv.value_ptr.*;
            if (content != .string) continue;
            if (!std.mem.endsWith(u8, key, ".sp")) continue;
            const rest = if (has_path) blk: {
                const prefix = try std.fmt.allocPrint(alloc, "{s}/", .{path});
                defer alloc.free(prefix);
                if (!std.mem.startsWith(u8, key, prefix)) break :blk null;
                break :blk key[prefix.len..];
            } else key;
            if (rest == null or rest.?.len == 0) continue;
            if (std.mem.indexOfScalar(u8, rest.?, '/') != null) continue;
            try files.append(alloc, .{ .name = try alloc.dupe(u8, rest.?), .contents = try alloc.dupe(u8, content.string) });
        }
        if (files.items.len == 0) return error.ImportNotFound;
        std.mem.sort(File, files.items, {}, lessThanFile);
        return files.toOwnedSlice(alloc);
    }

    // isFile reports whether `path` is a single .sp key in the JSON object.
    fn isFile(self: *const JSONSource, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !bool {
        _ = io;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, self.data, .{});
        defer parsed.deinit();
        const entries = switch (parsed.value) {
            .object => |obj| obj,
            else => return error.NotJSONObject,
        };

        if (entries.get(path)) |v| {
            if (v != .string) return error.ImportNotFound;
            if (!std.mem.endsWith(u8, path, ".sp")) return error.ImportNotFound;
            return true;
        }

        // Otherwise it is a directory when some .sp key sits beneath it.
        var it = entries.iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            if (kv.value_ptr.* != .string) continue;
            if (!std.mem.endsWith(u8, key, ".sp")) continue;
            if (path.len == 0) return false;
            if (key.len > path.len and std.mem.startsWith(u8, key, path) and key[path.len] == '/') return false;
        }
        return error.ImportNotFound;
    }
};

fn jsonImportFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice {
    const j: *const JSONSource = @ptrCast(@alignCast(data));
    return j.load(io, alloc, path);
}

fn jsonIsFileFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!bool {
    const j: *const JSONSource = @ptrCast(@alignCast(data));
    return j.isFile(io, alloc, path);
}

// sourceName returns the namespace name a source prefix registers under: the
// part before the first ':', or the whole prefix when it has no colon. The
// unnamed worktree ("") registers under "".
fn sourceName(prefix: []const u8) []const u8 {
    return prefix[0 .. std.mem.indexOfScalar(u8, prefix, ':') orelse prefix.len];
}

// Builder builds a Module from a set of sources, recursively compiling every
// imported package. `srcs` are external importers referencing state owned by
// the caller; the spore standard library is appended automatically under the
// "core:" prefix. Compiled modules are cached in `modules`/`test_modules`,
// keyed by their canonical (prefixed) package path, and imports resolve
// against those maps via a ModuleImporter callback.
pub const Builder = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    srcs: []const Source,
    stdlib: Source,
    /// sources indexes `srcs` (plus the appended stdlib) by the part of each
    /// source's prefix before ':' — "core", "want", or "" for the unnamed
    /// worktree — so an explicit "name:path" import is a single hash lookup.
    /// Keys are slices of the sources' prefixes and so are not owned here.
    sources: std.StringHashMap(Source),
    modules: std.StringHashMap(Module),
    /// test_modules caches build_test builds (which include `_test.sp`
    /// sources) keyed by package path, kept separate so the two build modes
    /// never return each other's (differently filtered) modules.
    test_modules: std.StringHashMap(Module),
    building: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator, srcs: []const Source) !Self {
        var self = Self{
            .allocator = allocator,
            .srcs = srcs,
            .stdlib = stdLibSource(),
            .sources = std.StringHashMap(Source).init(allocator),
            .modules = std.StringHashMap(Module).init(allocator),
            .test_modules = std.StringHashMap(Module).init(allocator),
            .building = std.StringHashMap(void).init(allocator),
        };
        errdefer self.deinit();
        for (srcs) |src| {
            try self.sources.put(sourceName(src.prefix), src);
        }
        try self.sources.put(sourceName(self.stdlib.prefix), self.stdlib);
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.sources.deinit();

        var it = self.modules.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.modules.deinit();

        var tit = self.test_modules.keyIterator();
        while (tit.next()) |key| self.allocator.free(key.*);
        self.test_modules.deinit();

        var bit = self.building.keyIterator();
        while (bit.next()) |key| self.allocator.free(key.*);
        self.building.deinit();
    }

    // build compiles the package at `path` and returns its Module. Source files
    // come from the Builder's `srcs`, modules are marshalled into `wo`, and `ro`
    // is the read handle for the same store (used to resolve imported symbols).
    // When the compilation fails (diagnostics are produced), `diags` is
    // populated with the error details and error.CompileFailed is returned.
    // A `path` that resolves to a source file (rather than a directory/package)
    // is compiled in script mode: its last top-level expression is the entry.
    pub fn build(self: *Self, io: std.Io, ro: stores.RO, wo: stores.WO, path: []const u8, diags: *Diagnostics) !Module {
        if (try self.pathIsFile(io, path)) {
            return self.buildScript(io, ro, wo, path, diags);
        }
        return self.buildPath(io, ro, wo, path, diags, false);
    }

    // build_test compiles the package at `path` like build, but includes
    // `_test.sp` sources, so the returned Module carries the package's test
    // Procs (populating `tests`) ready for a test runner.
    pub fn build_test(self: *Self, io: std.Io, ro: stores.RO, wo: stores.WO, path: []const u8, diags: *Diagnostics) !Module {
        return self.buildPath(io, ro, wo, path, diags, true);
    }

    // evalScript compiles `script` as a single-file script and evaluates its
    // last top-level expression, returning the result unmarshalled into the Zig
    // type `T`. `T`'s marshaled mycelium type is passed to the compiler as the
    // expected result type, so context-typed literals (lists, tables, structs)
    // infer correctly. Imports are resolved from the Builder's sources and the
    // standard library; the script and its dependencies are compiled and run in
    // a private in-memory store, while the mycelium result (and its referenced
    // blobs) are copied into `dst` before returning.
    pub fn evalScript(self: *Self, comptime T: type, io: std.Io, alloc: std.mem.Allocator, dst: stores.WO, script: []const u8) !T {
        return self.evalScriptD(T, null, io, alloc, dst, script);
    }

    // evalScriptD is evalScript with an optional diagnostics out-param: when
    // `out` is set, compile diagnostics are recorded into it (the caller owns
    // and deinits it) so a failed script can be reported with the reason.
    pub fn evalScriptD(self: *Self, comptime T: type, out: ?*Diagnostics, io: std.Io, alloc: std.mem.Allocator, dst: stores.WO, script: []const u8) !T {
        var store = stores.Mem.init(alloc);
        defer store.deinit();
        const ro = store.ro();
        const wo = store.wo();

        var internal = Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
        defer internal.deinit();
        const diags: *Diagnostics = out orelse &internal;

        // A fresh Builder over the same sources, so every module it compiles
        // is posted into `store`. A module cached on `self` could reference
        // blobs that exist only in another store.
        var deps = try Builder.init(alloc, self.srcs);
        defer deps.deinit();

        // The script belongs to the first source (the caller's primary source),
        // so its unqualified imports resolve there.
        const current: ?Source = if (self.srcs.len > 0) self.srcs[0] else null;

        const file = File{ .name = "", .contents = script };

        var imp_ctx = ImportCtx{ .builder = &deps, .source = current };
        var comp = Compiler.init(alloc, preamble, importerFor(&imp_ctx));
        defer comp.deinit();

        // Build every imported package into `store` first, so imports resolve
        // as pure lookups during the script compile.
        const files = [_]File{file};
        const imports = try comp.scanImports(alloc, files[0..]);
        defer freeImportSlice(alloc, imports);
        for (imports) |dep| {
            const q = try deps.qualify(current, dep);
            defer alloc.free(q);
            _ = try deps.buildPath(io, ro, wo, q, diags, false);
        }

        const av = try comp.compileScript(T, io, wo, ro, file, diags);
        if (diags.count() > 0) return error.CompileFailed;

        // The compiler returns Lazy[MT], where MT is T's marshaled mycelium type
        // under the marshaller T declares (default: plain). Unwrap it, run it
        // on the mvm, sync the mycelium result into `dst` (so its referenced
        // blobs outlive this call), then unmarshal it back into a Zig T.
        const m: zmyc.Marshaller = comptime zmyc.marshallerOf(T);
        const MT = m.typeOfMarshal(T);
        const lazy = try m.unwrapAnyValue(myc.Lazy(MT), io, alloc, ro, av);
        const result = try mvm.doEval(MT, io, alloc, ro, wo, lazy);
        try m.sync(MT, io, alloc, ro, dst, result);
        return try m.unmarshal(T, alloc, io, ro, result);
    }

    // sourceFor returns the source that owns `path`: a "name:path" import
    // selects the source registered under `name`; an unqualified path selects
    // the unnamed worktree source. Returns null when nothing can own it.
    fn sourceFor(self: *Self, path: []const u8) ?Source {
        if (self.qualifiedName(path)) |name| {
            if (self.sources.get(name)) |src| return src;
        }
        return self.sources.get("");
    }

    // qualifiedName returns the source name a path selects, or null when the
    // path is unqualified. A path is qualified when it has a non-empty part
    // before its first ':' that names a registered source.
    fn qualifiedName(self: *Self, path: []const u8) ?[]const u8 {
        const i = std.mem.indexOfScalar(u8, path, ':') orelse return null;
        const name = path[0..i];
        if (name.len == 0) return null;
        if (!self.sources.contains(name)) return null;
        return name;
    }

    // qualify resolves `path` against the importing source: a path that names a
    // source explicitly ("core:...", "want:...") is kept as-is; otherwise the
    // current source's prefix is prepended (a no-op for the unnamed worktree).
    // The result is owned by the Builder's allocator.
    fn qualify(self: *Self, current: ?Source, path: []const u8) ![]u8 {
        if (self.qualifiedName(path) != null) return self.allocator.dupe(u8, path);
        const prefix = if (current) |c| c.prefix else "";
        return std.fmt.allocPrint(self.allocator, "{s}{s}", .{ prefix, path });
    }

    // pathIsFile reports whether `path` resolves to a single source file in the
    // source that owns it. A path naming a directory/package (or absent) reports
    // false, so build falls through to package compilation.
    fn pathIsFile(self: *Self, io: std.Io, path: []const u8) !bool {
        const src = self.sourceFor(path) orelse return false;
        return src.isFile(io, self.allocator, path) catch return false;
    }

    // buildScript compiles the file at `path` in script mode and returns a
    // Module whose `""` entry is the compiled value of the script's last
    // top-level expression. Imports are resolved from the Builder's sources and
    // the standard library; the imported packages are built into the same store
    // first, exactly like build. A trailing lambda therefore becomes the
    // module's main Proc, ready for spore.run.
    fn buildScript(self: *Self, io: std.Io, ro: stores.RO, wo: stores.WO, path: []const u8, diags: *Diagnostics) !Module {
        const current = self.sourceFor(path);
        const files = try self.loadRawFileSlice(io, path);
        defer freeFileSlice(self.allocator, files);
        if (files.len != 1) return error.ImportNotFound;

        var imp_ctx = ImportCtx{ .builder = self, .source = current };
        var comp = Compiler.init(self.allocator, preamble, importerFor(&imp_ctx));
        defer comp.deinit();

        // Build every imported package into the store first, so imports resolve
        // as pure lookups during the script compile.
        const imports = try comp.scanImports(self.allocator, files);
        defer freeImportSlice(self.allocator, imports);
        for (imports) |dep| {
            const q = try self.qualify(current, dep);
            defer self.allocator.free(q);
            _ = try self.buildPath(io, ro, wo, q, diags, false);
        }

        return comp.compileScriptModule(io, wo, ro, files[0].contents, diags);
    }

    // loadFileSlice resolves `path` to its source files via the source that
    // owns it. When `include_tests` is false, files whose names end in
    // `_test.sp` are filtered out of the result, so a regular build never
    // compiles tests.
    fn loadFileSlice(self: *Self, io: std.Io, path: []const u8, include_tests: bool) !FileSlice {
        const fs = try self.loadRawFileSlice(io, path);
        if (include_tests) return fs;
        defer freeFileSlice(self.allocator, fs);
        return filterTestSlices(self.allocator, fs);
    }

    fn loadRawFileSlice(self: *Self, io: std.Io, path: []const u8) !FileSlice {
        const src = self.sourceFor(path) orelse return error.ImportNotFound;
        return src.import(io, self.allocator, path);
    }

    // buildPath builds (or returns the cached) Module for `path`, recursively
    // building any imported packages first. Paths currently being built are
    // tracked in `building` so import cycles fail instead of recursing forever.
    // Diagnostic details of a failed compilation are written to `diags`.
    fn buildPath(self: *Self, io: std.Io, ro: stores.RO, wo: stores.WO, path: []const u8, diags: *Diagnostics, include_tests: bool) !Module {
        const cache = if (include_tests) &self.test_modules else &self.modules;
        if (cache.get(path)) |mod| {
            return mod;
        }
        if (self.building.contains(path)) {
            return error.ImportCycle;
        }

        const current = self.sourceFor(path);

        const file_slice = try self.loadFileSlice(io, path, include_tests);
        defer freeFileSlice(self.allocator, file_slice);

        // Mark this path as in-progress before recursing into imports.
        const key = try self.allocator.dupe(u8, path);
        self.building.put(key, {}) catch |err| {
            self.allocator.free(key);
            return err;
        };

        var imp_ctx = ImportCtx{ .builder = self, .source = current };
        var comp = Compiler.init(self.allocator, preamble, importerFor(&imp_ctx));
        defer comp.deinit();

        // Recursively build every imported package before compiling so that
        // imports resolve purely as lookups during compilation. A failing
        // import propagates its diagnostics straight up via `diags`.
        const imports = try comp.scanImports(self.allocator, file_slice);
        defer freeImportSlice(self.allocator, imports);
        for (imports) |dep| {
            const q = try self.qualify(current, dep);
            defer self.allocator.free(q);
            _ = try self.buildPath(io, ro, wo, q, diags, include_tests);
        }

        const mod = try comp.compile(io, wo, ro, file_slice, diags);
        if (diags.count() > 0) return error.CompileFailed;

        // Transfer the owned key from the in-progress set to the module cache.
        _ = self.building.remove(path);
        cache.put(key, mod) catch |err| {
            self.allocator.free(key);
            return err;
        };
        return mod;
    }
};

// ImportCtx is the per-Compiler importer context: the Builder to look modules
// up in and the source that owns the module currently being compiled, so an
// unqualified import resolves in that same source.
const ImportCtx = struct {
    builder: *Builder,
    source: ?Source,
};

// importerFor returns the ModuleImporter bound to `ctx`. The context must
// outlive the Compiler it is attached to.
fn importerFor(ctx: *ImportCtx) ModuleImporter {
    return .{ .data = @ptrCast(ctx), .func = dirImportFn };
}

// dirImportFn is the ModuleImporter callback for a Builder: it qualifies the
// compiler-supplied package path against the importing source, then looks it
// up among the Builder's already-compiled modules.
fn dirImportFn(data: *anyopaque, io: std.Io, wo: stores.WO, pkgpath: []const u8) anyerror!Module {
    _ = io;
    _ = wo;
    const ctx: *ImportCtx = @ptrCast(@alignCast(data));
    const b = ctx.builder;
    const key = try b.qualify(ctx.source, pkgpath);
    defer b.allocator.free(key);
    return b.modules.get(key) orelse b.test_modules.get(key) orelse error.ImportNotFound;
}

// filterTestSlices returns a new FileSlice containing only `files` whose names
// do not end in `_test.sp`. The surviving names and contents are duplicated;
// the caller keeps ownership of the original slice.
fn filterTestSlices(alloc: std.mem.Allocator, files: FileSlice) !FileSlice {
    var out: std.ArrayList(File) = .empty;
    errdefer {
        for (out.items) |file| {
            alloc.free(file.name);
            alloc.free(file.contents);
        }
        out.deinit(alloc);
    }
    for (files) |file| {
        if (std.mem.endsWith(u8, file.name, "_test.sp")) continue;
        try out.append(alloc, .{
            .name = try alloc.dupe(u8, file.name),
            .contents = try alloc.dupe(u8, file.contents),
        });
    }
    return out.toOwnedSlice(alloc);
}

fn freeImportSlice(alloc: std.mem.Allocator, imports: [][]const u8) void {
    for (imports) |p| alloc.free(p);
    alloc.free(imports);
}

// freeFileSlice releases the name and contents of every file, then the slice.
fn freeFileSlice(alloc: std.mem.Allocator, files: FileSlice) void {
    for (files) |file| {
        alloc.free(@constCast(file.name));
        alloc.free(@constCast(file.contents));
    }
    alloc.free(@constCast(files));
}

// basename returns the final path element of `path`, dropping any leading
// directory components.
fn basename(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| {
        return path[i + 1 ..];
    }
    return path;
}

// collectDir returns a FileSlice containing the immediate children of `dir`
// whose names end in `.sp`. A dir of "" denotes the root of the tree.
fn collectDir(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, entries: []const wantfs.Entry, dir: []const u8) !FileSlice {
    const prefix = if (dir.len == 0) "" else try std.fmt.allocPrint(alloc, "{s}/", .{dir});
    defer if (dir.len != 0) alloc.free(prefix);

    var files: std.ArrayList(File) = .empty;
    errdefer {
        for (files.items) |file| {
            alloc.free(file.contents);
            alloc.free(file.name);
        }
        files.deinit(alloc);
    }

    var children = std.StringHashMap(void).init(alloc);
    defer children.deinit();

    for (entries) |entry| {
        // Only file (info) entries have a distinct name.
        if (entry.key.end_at != 0) continue;
        const p = entry.key.path;
        if (!std.mem.startsWith(u8, p, prefix)) continue;
        const rest = p[prefix.len..];
        if (rest.len == 0) continue;
        // Reset to a path that contains a subdirectory: not an immediate child.
        if (std.mem.indexOfScalar(u8, rest, '/') != null) continue;
        if (!std.mem.endsWith(u8, rest, ".sp")) continue;
        try children.put(rest, {});
    }

    var it = children.iterator();
    while (it.next()) |kv| {
        const fname = kv.key_ptr.*;
        const child_path = try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, fname });
        defer alloc.free(child_path);
        const contents = try readFile(alloc, io, ro, entries, child_path);
        errdefer alloc.free(contents);
        const name = try alloc.dupe(u8, fname);
        errdefer alloc.free(name);
        try files.append(alloc, .{ .name = name, .contents = contents });
    }

    // compile requires the files to be sorted by name.
    std.mem.sort(File, files.items, {}, lessThanFile);
    return files.toOwnedSlice(alloc);
}

fn lessThanFile(_: void, a: File, b: File) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

// isDir reports whether `path` resolves to a directory within the tree.
// A path that names a directory exactly is a directory; a path with
// descendants is a directory. An absent path is an error, except "" which is
// the root dir.
fn isDir(entries: []const wantfs.Entry, path: []const u8) !bool {
    for (entries) |entry| {
        if (entry.key.end_at != 0) continue;
        const p = entry.key.path;
        if (std.mem.eql(u8, p, path)) {
            return switch (entry.value) {
                .info => |info| (info.mode & 0o170000) == 0o040000,
                .extent => false,
            };
        }
        if (p.len > path.len and std.mem.startsWith(u8, p, path) and p[path.len] == '/') {
            return true;
        }
    }
    if (path.len == 0) return true;
    return error.PathNotFound;
}

// readFile reads the full contents of the file at `path`, returning an
// owned slice.
fn readFile(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, entries: []const wantfs.Entry, path: []const u8) ![]u8 {
    var size: usize = 0;
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.key.path, path)) continue;
        switch (entry.value) {
            .extent => |ext| size += ext.len,
            .info => {},
        }
    }

    const out = try alloc.alloc(u8, size);
    errdefer alloc.free(out);
    var off: usize = 0;
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.key.path, path)) continue;
        switch (entry.value) {
            .extent => |ext| {
                const n = try ro.get(io, ext.ref.cid, out[off .. off + ext.len]);
                if (n != ext.len) return error.InvalidLoadSize;
                off += ext.len;
            },
            .info => {},
        }
    }
    return out;
}

// decodeEntries reconstructs full Keys from their delta-encoded wire form via
// wantfs.Iter, so each Entry carries its complete path. Paths are allocated
// from `alloc` and freed by `freeEntries`.
fn decodeEntries(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, seg: wantfs.Segment) ![]wantfs.Entry {
    var it = try wantfs.Iter.init(io, alloc, ro, seg, .{});
    defer it.deinit();

    var out: std.ArrayList(wantfs.Entry) = .empty;
    errdefer {
        for (out.items) |entry| alloc.free(entry.key.path);
        out.deinit(alloc);
    }

    while (try it.next(io)) |entry| {
        // The iterator reuses a single path buffer across entries, so each
        // entry's path must be copied to keep it valid after the iterator
        // advances.
        const path = try alloc.dupe(u8, entry.key.path);
        errdefer alloc.free(path);
        try out.append(alloc, .{
            .key = .{ .path = path, .end_at = entry.key.end_at },
            .value = entry.value,
        });
    }
    return out.toOwnedSlice(alloc);
}

fn freeEntries(alloc: std.mem.Allocator, entries: []const wantfs.Entry) void {
    for (entries) |entry| alloc.free(entry.key.path);
    alloc.free(entries);
}
