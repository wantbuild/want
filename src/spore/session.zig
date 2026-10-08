const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const mvm = @import("mvm");
const myccanon = @import("myccanon");
const compiler = @import("compiler/compiler.zig");
const compilation = @import("compilation.zig");
const eval = @import("eval.zig");
const test_runner = @import("test.zig");

// stdLibSource returns the embedded spore standard library as a Source
// namespaced under "core:".
fn stdLibSource() Source {
    var s = Session.StdLib.source();
    s.prefix = "core:";
    return s;
}

/// isConfigType reports whether T is config-shaped: a Zig struct that
/// marshals to an annotated Distinct, whose spore body is a set of exports
/// naming its fields (a WANT, .want, or .wants shape).
fn isConfigType(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    const ML = zmyc.marshallerOf(T).typeOfMarshal(T);
    return @hasDecl(ML, "is_distinct");
}

/// MLFieldType returns the mycelium wire type of T's i-th field, computed
/// under T's own marshaller, so its exclusions (e.g. do_not_annotate) apply
/// exactly as they do when T itself is marshalled.
fn MLFieldType(comptime T: type, comptime i: usize) type {
    const ML = zmyc.marshallerOf(T).typeOfMarshal(T);
    return ML.base_elem.fields[i];
}

/// isOptionalField reports whether T's i-th field is a Zig optional. An
/// optional field is an optional config export: a body may omit it (the
/// assembled value is null), and when present it must have the payload type.
fn isOptionalField(comptime T: type, comptime i: usize) bool {
    return @typeInfo(@typeInfo(T).@"struct".field_types[i]) == .optional;
}

/// MLPresentFieldType returns the mycelium wire type T's i-th field is
/// compiled against when exported: the field's own wire type, or for an
/// optional field its payload's type — an optional export is absent or the
/// payload itself, never a Maybe/Sum value.
fn MLPresentFieldType(comptime T: type, comptime i: usize) type {
    if (comptime isOptionalField(T, i)) {
        const F = @typeInfo(T).@"struct".field_types[i];
        const M = zmyc.marshallerOf(T);
        return M.typeOfMarshal(@typeInfo(F).optional.child);
    }
    return MLFieldType(T, i);
}

/// evalMain loads a module's entry value and returns it as T. A Lazy entry is
/// forced on the mvm; a constant entry is unwrapped directly. A module with
/// no entry records the script diagnostic and fails.
fn evalMain(comptime T: type, io: std.Io, scratch: std.mem.Allocator, result_alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, diags: *Diagnostics, mod: Module) !T {
    const av = mod.main(io, scratch, ro) catch |e| switch (e) {
        error.NoMain => {
            try diags.append("script must end with an expression", 0, 0);
            return error.CompileFailed;
        },
        else => return e,
    };
    const M = comptime zmyc.marshallerOf(T);
    const MT = M.typeOfMarshal(T);
    if (av._type.type2.code == .LAZY) {
        const lazy = try M.unwrapAnyValue(myc.Lazy(MT), io, scratch, ro, av);
        const value = try mvm.doEval(MT, io, scratch, ro, wo, lazy);
        return try M.unmarshal(T, result_alloc, io, ro, value);
    }
    return try M.unwrapAnyValue(T, io, result_alloc, ro, av);
}

/// moduleMain evaluates a compiled module's main entry as T: the single
/// unassigned top-level expression a script ends with (a trailing lambda
/// becomes a Proc, an SExpr a Lazy). A module without a main records the
/// script diagnostic into `out` (or an internal arena when null) and fails
/// with error.CompileFailed. `scratch` frees the VM state and unwrap copies
/// as the call unwinds; `result_alloc` owns the unmarshalled result.
pub fn moduleMain(comptime T: type, out: ?*Diagnostics, io: std.Io, scratch: std.mem.Allocator, result_alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, mod: Module) !T {
    var internal = Diagnostics.init(std.heap.ArenaAllocator.init(scratch));
    defer internal.deinit();
    const diags: *Diagnostics = out orelse &internal;
    return evalMain(T, io, scratch, result_alloc, ro, wo, diags, mod);
}

/// moduleAsStruct assembles a config-shaped T (an annotated Distinct Struct,
/// see isConfigType) from a compiled module's exported fields, one field per
/// export. A Zig optional field is an optional export: a missing export is
/// null and a present one must have the payload type (the compiler constrains
/// it when the module came from buildScript). The module's main entry is not
/// consulted: exports are the struct's fields. A non-config T has no fields
/// to assemble — evaluate such a module with moduleMain instead — so this
/// records "script must end with an expression" and fails. `scratch` frees
/// the namespace lookups and diagnostics as the call unwinds; `result_alloc`
/// owns the unmarshalled result.
pub fn moduleAsStruct(comptime T: type, out: ?*Diagnostics, io: std.Io, scratch: std.mem.Allocator, result_alloc: std.mem.Allocator, s: stores.RO, mod: Module) !T {
    var internal = Diagnostics.init(std.heap.ArenaAllocator.init(scratch));
    defer internal.deinit();
    const diags: *Diagnostics = out orelse &internal;

    if (comptime isConfigType(T)) {
        return moduleAsStructFields(T, diags, io, scratch, result_alloc, s, mod);
    }
    try diags.append("script must end with an expression", 0, 0);
    return error.CompileFailed;
}

/// moduleAsStructFields is moduleAsStruct's field assembly for a config-shaped
/// T: every export is looked up by field name and unmarshalled into the
/// field. Optional fields may be absent.
fn moduleAsStructFields(comptime T: type, diags: *Diagnostics, io: std.Io, scratch: std.mem.Allocator, result_alloc: std.mem.Allocator, s: stores.RO, mod: Module) !T {
    const M = comptime zmyc.marshallerOf(T);
    var result: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types, 0..) |name, ftype, i| {
        const av = try myccanon.nsGet(io, scratch, s, mod.ns, name);
        if (comptime isOptionalField(T, i)) {
            if (av) |present| {
                const child = @typeInfo(ftype).optional.child;
                @field(result, name) = @as(ftype, try M.unwrapAnyValue(child, io, result_alloc, s, present));
            } else {
                @field(result, name) = null;
            }
        } else {
            const present = av orelse {
                const msg = try std.fmt.allocPrint(scratch, "missing module export '{s}'", .{name});
                defer scratch.free(msg);
                try diags.append(msg, 0, 0);
                return error.CompileFailed;
            };
            const FW = MLFieldType(T, i);
            const wire = try myc.load(FW, io, s, .{ .cid = present.ref.cid });
            @field(result, name) = try M.unmarshal(ftype, result_alloc, io, s, wire);
        }
    }
    return result;
}

const File = compiler.File;
const FileSlice = compiler.FileSlice;
const Module = @import("module.zig");

const Diagnostics = compiler.Diagnostics;

// LockedAllocator wraps an allocator with a std.Io.Mutex so the Session's
// concurrent build tasks can allocate even when the underlying allocator
// (e.g. an ArenaAllocator supplied by a caller) is not thread-safe. It is a
// thin pass-through: only the vtable entry points take the lock.
const LockedAllocator = struct {
    child: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,

    fn allocator(self: *LockedAllocator) std.mem.Allocator {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn lock(self: *LockedAllocator) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *LockedAllocator) void {
        self.mutex.unlock(self.io);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        return self.child.vtable.alloc(self.child.ptr, len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        return self.child.vtable.resize(self.child.ptr, memory, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        return self.child.vtable.remap(self.child.ptr, memory, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        self.child.vtable.free(self.child.ptr, memory, alignment, ra);
    }
};

// Source resolves a package path to the source files that make it up. It is
// a vtable-erased callback; holding types keep whatever state they need.
//
// A `prefix` namespaces the paths this source owns. Standard libraries use
// "core:" and "want:"; the worktree is unnamed (prefix ""), so its paths are
// module-relative. An import may name a source explicitly with its prefix
// (e.g. "core:ns", "want:build"); without a prefix it resolves in the source
// that contains the importing file (see Session.qualify).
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

// Session is the top-level type for working with a set of spore sources: it
// owns the source registry, the compiler service, one store, and the module
// caches, and exposes build and eval operations over them. `srcs` are
// external sources referencing state owned by the caller; the spore standard
// library is appended automatically under the "core:" prefix.
//
// The Session owns the build graph: it loads source files, asks its
// Compilation service to find each package's imports, builds every import
// concurrently (std.Io), and then asks the Compilation to compile the package
// given its already-compiled imports. Compiled modules are cached in
// `modules`/`test_modules`, keyed by their canonical (prefixed) package path.
//
// Every build and eval compiles into the session's store: reads resolve
// imports through it and writes post the new modules into it, so the caches
// and the store are always coherent. Callers that want compiled modules in a
// particular store (e.g. the job store backing a spore.compile job) pass that
// store at init; a Module references its session's store and so must not
// outlive it.
//
// Compilation is the compiler-service abstraction (see compilation.zig): the
// in-process LocalCompilation by default, or a JobCompilation that routes
// compilation through a Ctx. The Session never references the job system,
// so spore stays independent of the want build infrastructure.
pub const Session = struct {
    const Self = @This();

    /// Compilation is the compiler-service vtable the Session drives.
    pub const Compilation = compilation.Compilation;
    /// ImportTable is the Session-owned map of a package's compiled imports.
    pub const ImportTable = compilation.Compilation.ImportTable;

    /// StdLib is the embedded spore standard library: a JSONSource whose keys
    /// are package paths relative to the stdlib root. init appends it
    /// automatically, namespaced under "core:", so imports of standard library
    /// packages are written "core:<path>". It stays public for callers that
    /// need the raw stdlib tree rather than a Source.
    pub const StdLib = JSONSource.init(@import("spore_stdlib").json);

    /// Options selects the session's store and compiler service.
    pub const Options = struct {
        /// store receives every module the session compiles. It must outlive
        /// the session and every Module it produced; with JobCompilation it
        /// must be the job store (the job reads its inputs from, and posts
        /// its results into, that store).
        store: stores.RW,
        /// compilation is the compiler service the session drives. Null: the
        /// session creates and owns a LocalCompilation. A supplied service
        /// (e.g. JobCompilation wrapping a Ctx) is borrowed and must
        /// outlive the session.
        compilation: ?Compilation = null,
        /// prelude are compile-time bindings seeded into every script this
        /// session evaluates (see Compiler.Binding). The caller owns the
        /// slice and its names; it must outlive the session.
        prelude: []const compilation.Binding = &.{},
    };

    allocator: std.mem.Allocator,
    srcs: []const Source,
    stdlib: Source,
    /// prelude is Options.prelude: the bindings every evalScript resolves
    /// names against.
    prelude: []const compilation.Binding,
    /// sources indexes `srcs` (plus the appended stdlib) by the part of each
    /// source's prefix before ':' — "core", "want", or "" for the unnamed
    /// worktree — so an explicit "name:path" import is a single hash lookup.
    /// Keys are slices of the sources' prefixes and so are not owned here.
    sources: std.StringHashMap(Source),
    /// compilation is the compiler service the Session drives. When the
    /// Session constructed its own LocalCompilation, `owns_compilation` is
    /// set and deinit frees it; an injected service is owned by its caller.
    compilation: Compilation,
    owns_compilation: bool = false,
    /// local_eval is the in-process MVM implementation backing a
    /// self-constructed LocalCompilation. It is heap-allocated so the MVM
    /// handle the compilation service holds points at a stable address even
    /// though the Session itself is returned by value. Null when the caller
    /// supplied the compilation service (the executor's JobCompilation gives
    /// each compile job its own RemoteEval).
    local_eval: ?*eval.LocalEval = null,
    /// store is the read-write store every compile and eval works against.
    /// It is borrowed from the caller: the Session never frees it.
    store: stores.RW,
    modules: std.StringHashMap(Module),
    /// test_modules caches build_test builds (which include `_test.sp`
    /// sources) keyed by package path, kept separate so the two build modes
    /// never return each other's (differently filtered) modules.
    test_modules: std.StringHashMap(Module),
    /// lock guards modules/test_modules and every per-build context's
    /// in-flight set, condition, and diagnostics merge. It is shared across a
    /// build's concurrent tasks; the persistent caches it also protects live
    /// as long as the Session.
    lock: std.Io.Mutex = .init,

    // Test running is implemented in test.zig; its API is exposed here so the
    // top-level surface stays small. The ro/wo parameters these functions take
    // are the store the module and its results live in (normally the
    // session's own store).
    pub const TestOutcomeT = test_runner.TestOutcomeT;
    pub const TestEntry = test_runner.TestEntry;
    pub const RunResult = test_runner.RunResult;
    pub const ModuleResults = test_runner.ModuleResults;
    pub const AllResults = test_runner.AllResults;
    pub const Spawned = test_runner.Spawned;
    pub const WaitResult = test_runner.WaitResult;
    pub const Runner = test_runner.Runner;
    pub const runTests = test_runner.runTests;
    pub const unmarshalResult = test_runner.unmarshalResult;
    pub const failRunResult = test_runner.failRunResult;

    /// init constructs a Session over `srcs` with the given options. The
    /// standard library is appended automatically.
    pub fn init(allocator: std.mem.Allocator, srcs: []const Source, options: Options) !Self {
        var owns_compilation = false;
        var local_eval: ?*eval.LocalEval = null;
        const comp = options.compilation orelse blk: {
            // The compilation service constant-folds through an in-process
            // LocalEval. Both are heap-allocated: the service holds a pointer
            // to the eval, so neither may live inline in a Session that is
            // returned by value.
            const le = try allocator.create(eval.LocalEval);
            errdefer allocator.destroy(le);
            le.* = .{};
            local_eval = le;
            const lc = try allocator.create(compilation.LocalCompilation);
            errdefer allocator.destroy(lc);
            lc.* = compilation.LocalCompilation.init(allocator, le.mvm());
            owns_compilation = true;
            break :blk lc.compilation();
        };
        var self = Self{
            .allocator = allocator,
            .srcs = srcs,
            .stdlib = stdLibSource(),
            .prelude = options.prelude,
            .sources = std.StringHashMap(Source).init(allocator),
            .compilation = comp,
            .owns_compilation = owns_compilation,
            .local_eval = local_eval,
            .store = options.store,
            .modules = std.StringHashMap(Module).init(allocator),
            .test_modules = std.StringHashMap(Module).init(allocator),
        };
        errdefer self.deinit();
        for (srcs) |src| {
            try self.sources.put(sourceName(src.prefix), src);
        }
        try self.sources.put(sourceName(self.stdlib.prefix), self.stdlib);
        return self;
    }

    pub fn deinit(self: *Self) void {
        if (self.owns_compilation) self.compilation.deinit(self.allocator);
        if (self.local_eval) |le| self.allocator.destroy(le);
        self.sources.deinit();

        freeModuleMap(self.allocator, &self.modules);
        freeModuleMap(self.allocator, &self.test_modules);
    }

    /// ro returns the read handle of the session's store.
    pub fn ro(self: *Self) stores.RO {
        return self.store.ro();
    }

    /// wo returns the write handle of the session's store.
    pub fn wo(self: *Self) stores.WO {
        return self.store.wo();
    }

    // build compiles the package at `path` and returns its Module. Source
    // files come from the Session's `srcs`; modules are marshalled into the
    // session's store. When the compilation fails (diagnostics are produced),
    // `diags` is populated with the error details and error.CompileFailed is
    // returned. A `path` that resolves to a source file (rather than a
    // directory/package) is compiled as a one-file package: its single
    // unassigned top-level expression is the entry under the empty name.
    pub fn build(self: *Self, io: std.Io, path: []const u8, diags: *Diagnostics) !Module {
        var ctx = BuildCtx.init(self, io, self.ro(), self.wo(), diags);
        defer ctx.deinit();
        try ctx.setup();
        try self.checkRootCycles(&ctx, path, false);
        if (try self.pathIsFile(io, ctx.galloc, path)) {
            return self.buildFile(&ctx, path, null);
        }
        return self.buildPath(&ctx, path, false, null);
    }

    // build_test compiles the package at `path` like build, but includes
    // `_test.sp` sources, so the returned Module carries the package's test
    // Procs (populating `tests`) ready for a test runner.
    pub fn build_test(self: *Self, io: std.Io, path: []const u8, diags: *Diagnostics) !Module {
        var ctx = BuildCtx.init(self, io, self.ro(), self.wo(), diags);
        defer ctx.deinit();
        try ctx.setup();
        try self.checkRootCycles(&ctx, path, true);
        return self.buildPath(&ctx, path, true, null);
    }

    // evalScript compiles `script` as a one-file module and evaluates its
    // entry, returning the result unmarshalled into the Zig type `T`. A
    // module with a main entry evaluates it as T (see moduleMain); otherwise
    // a config-shaped T is assembled from the module's exported fields (see
    // moduleAsStruct). The compiler is given the result type as an expected
    // type, so context-typed literals (lists, structs) coerce correctly.
    // Imports are resolved from the Session's sources and the standard
    // library; the script and its dependencies are compiled and run in the
    // session's store, and the mycelium result lives there too. One allocator
    // serves both scratch and result for one-shot evals.
    pub fn evalScript(self: *Self, comptime T: type, io: std.Io, alloc: std.mem.Allocator, script: []const u8) !T {
        const mod = try self.buildScript(T, null, io, alloc, script);
        if (try mod.hasMain(io, alloc, self.ro())) {
            return moduleMain(T, null, io, alloc, alloc, self.ro(), self.wo(), mod);
        }
        return moduleAsStruct(T, null, io, alloc, alloc, self.ro(), mod);
    }

    // buildScript compiles `script` (a one-file spore module) into a Module
    // and returns it. The compiler is expected-type mapped from T: the result
    // type under the empty name, plus, for a config-shaped T (an annotated
    // Distinct Struct), every export field's type, so a body of exports is
    // compiled against its field types (and a trailing expression against the
    // result type). A Zig optional field is an optional export and is
    // constrained to its payload type (see MLPresentFieldType); whether it is
    // present is moduleAsStruct's business.
    //
    // When `out` is set, compile diagnostics are recorded into it (the caller
    // owns and deinits it) and error.CompileFailed is returned once any were
    // recorded, so the caller can report them with the reason. `scratch`
    // backs everything the compile frees before returning and should be an
    // allocator that really frees (the job allocator), not a scope arena.
    pub fn buildScript(self: *Self, comptime T: type, out: ?*Diagnostics, io: std.Io, scratch: std.mem.Allocator, script: []const u8) !Module {
        return self.buildScriptExtra(T, out, io, scratch, script, &.{});
    }

    // buildScriptExtra is buildScript with additional expected exports seeded
    // beyond T's fields. Each entry constrains an export T does not name (for
    // example the WANT's optional `.secrets` export, which lives outside
    // ModuleConfig so a struct-literal WANT body need not name it). An entry's
    // wire type must be derived under T's own marshaller, exactly as T's
    // fields are; extra entries may be absent from the compiled body without
    // error (they are only constrained when present).
    pub fn buildScriptExtra(self: *Self, comptime T: type, out: ?*Diagnostics, io: std.Io, scratch: std.mem.Allocator, script: []const u8, extra: []const compiler.Expected.Entry) !Module {
        const store_ro = self.ro();
        const store_wo = self.wo();

        var internal = Diagnostics.init(std.heap.ArenaAllocator.init(scratch));
        defer internal.deinit();
        const diags: *Diagnostics = out orelse &internal;

        // The session owns the caches and the store they reference; this
        // context only borrows them for the call.
        var ctx = BuildCtx.init(self, io, store_ro, store_wo, diags);
        defer ctx.deinit();
        try ctx.setup();

        // The script belongs to the first source (the caller's primary
        // source), so its unqualified imports resolve there.
        const current: ?Source = if (self.srcs.len > 0) self.srcs[0] else null;
        const file = File{ .name = "", .contents = script };
        const files = [_]File{file};

        // Build every imported package into the session store first, then
        // compile the script against the expected types.
        const imports = try self.compilation.scanImports(io, ctx.galloc, files[0..]);
        defer freeImportSlice(ctx.galloc, imports);
        {
            var seen = std.StringHashMap(void).init(ctx.alloc);
            defer seen.deinit();
            try self.checkCycles(&ctx, current, "", imports, false, null, &seen);
        }
        const table = try self.buildImportTable(&ctx, current, "", imports, false, null);
        defer ctx.alloc.free(table);

        // The expected-type map: the result type under the empty name always,
        // plus every field of a config-shaped T (an annotated Distinct
        // Struct), so a body of exports is compiled against its field types.
        // An optional field is an optional export and is constrained to its
        // payload type (see MLPresentFieldType). `extra` entries follow.
        const M = comptime zmyc.marshallerOf(T);
        const MT = M.typeOfMarshal(T);
        const n_extra = comptime if (isConfigType(T)) @typeInfo(T).@"struct".field_names.len else 0;
        const entries = try ctx.alloc.alloc(compiler.Expected.Entry, n_extra + 1 + extra.len);
        defer ctx.alloc.free(entries);
        entries[0] = .{ .name = "", .ty = try zmyc.deriveAnyType(MT, io, store_wo) };
        var n: usize = 1;
        if (comptime isConfigType(T)) {
            inline for (@typeInfo(T).@"struct".field_names, 0..) |name, i| {
                const FW = MLPresentFieldType(T, i);
                entries[n] = .{ .name = name, .ty = try zmyc.deriveAnyType(FW, io, store_wo) };
                n += 1;
            }
        }
        @memcpy(entries[n..][0..extra.len], extra);
        n += extra.len;

        const mod = try self.compilation.compile(io, ctx.galloc, store_ro, store_wo, files[0..], .{ .entries = table }, .{ .entries = entries[0..n] }, self.prelude, diags);
        if (diags.count() > 0) return error.CompileFailed;
        return mod;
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
    // The result is owned by `alloc`.
    fn qualify(self: *Self, alloc: std.mem.Allocator, current: ?Source, path: []const u8) ![]u8 {
        if (self.qualifiedName(path) != null) return alloc.dupe(u8, path);
        const prefix = if (current) |c| c.prefix else "";
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, path });
    }

    // pathIsFile reports whether `path` resolves to a single source file in the
    // source that owns it. A path naming a directory/package (or absent) reports
    // false, so build falls through to package compilation.
    fn pathIsFile(self: *Self, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !bool {
        const src = self.sourceFor(path) orelse return false;
        return src.isFile(io, alloc, path) catch return false;
    }

    // buildFile compiles the single file at `path` as a one-file package and
    // returns its Module. Imports are resolved from the Session's sources and
    // the standard library; the imported packages are built into the same store
    // first, exactly like build. The file's single unassigned top-level
    // expression is the module's entry under the empty name: a trailing lambda
    // becomes a Proc ready for spore.run, and an SExpr becomes a Lazy.
    fn buildFile(self: *Self, ctx: *BuildCtx, path: []const u8, chain: ?*const Chain) !Module {
        const current = self.sourceFor(path);
        const files = try self.loadRawFileSlice(ctx, path);
        defer freeFileSlice(ctx.galloc, files);
        if (files.len != 1) return error.ImportNotFound;
        return self.compileFiles(ctx, current, path, files, false, chain);
    }

    // loadFileSlice resolves `path` to its source files via the source that
    // owns it. When `include_tests` is false, files whose names end in
    // `_test.sp` are filtered out of the result, so a regular build never
    // compiles tests.
    fn loadFileSlice(self: *Self, ctx: *BuildCtx, path: []const u8, include_tests: bool) !FileSlice {
        const fs = try self.loadRawFileSlice(ctx, path);
        if (include_tests) return fs;
        defer freeFileSlice(ctx.galloc, fs);
        return filterTestSlices(ctx.galloc, fs);
    }

    fn loadRawFileSlice(self: *Self, ctx: *BuildCtx, path: []const u8) !FileSlice {
        const src = self.sourceFor(path) orelse return error.ImportNotFound;
        return src.import(ctx.io, ctx.galloc, path);
    }

    // buildPath builds (or returns the cached) Module for `path`, recursively
    // building any imported packages first. Concurrent requests for the same
    // path share one build via the context's in-flight map; `chain` names the
    // package's ancestors so import cycles fail instead of self-waiting.
    // Diagnostic details of a failed compilation are written to ctx.diags.
    fn buildPath(self: *Self, ctx: *BuildCtx, path: []const u8, include_tests: bool, chain: ?*const Chain) anyerror!Module {
        const cache = if (include_tests) ctx.test_modules else ctx.modules;
        try self.lock.lock(ctx.io);
        if (cache.get(path)) |mod| {
            self.lock.unlock(ctx.io);
            return mod;
        }
        if (ctx.inflight.get(path)) |slot| {
            while (!slot.done) {
                ctx.cond.wait(ctx.io, &self.lock) catch |err| {
                    self.lock.unlock(ctx.io);
                    return err;
                };
            }
            const res = slot.result;
            self.lock.unlock(ctx.io);
            return res;
        }

        const slot = ctx.alloc.create(Slot) catch |err| {
            self.lock.unlock(ctx.io);
            return err;
        };
        slot.* = .{};
        const ikey = ctx.alloc.dupe(u8, path) catch |err| {
            self.lock.unlock(ctx.io);
            return err;
        };
        ctx.inflight.put(ikey, slot) catch |err| {
            self.lock.unlock(ctx.io);
            return err;
        };
        self.lock.unlock(ctx.io);

        const res = self.buildPathWork(ctx, path, include_tests, chain);

        self.lock.lockUncancelable(ctx.io);
        slot.result = res;
        slot.done = true;
        if (res) |mod| {
            // Under self.lock, so the check and the insert are atomic. A
            // concurrent eval sharing this cache may have cached `path`
            // first; inserting again would leave our duplicated key
            // unreferenced (StringHashMap.put keeps the existing key).
            if (!cache.contains(path)) {
                const owned = ctx.galloc.dupe(u8, path) catch null;
                if (owned) |k| cache.put(k, mod) catch ctx.galloc.free(k);
            }
        } else |_| {}
        _ = ctx.inflight.remove(path);
        ctx.cond.broadcast(ctx.io);
        self.lock.unlock(ctx.io);
        return res;
    }

    fn buildPathWork(self: *Self, ctx: *BuildCtx, path: []const u8, include_tests: bool, chain: ?*const Chain) anyerror!Module {
        const current = self.sourceFor(path);
        const file_slice = try self.loadFileSlice(ctx, path, include_tests);
        defer freeFileSlice(ctx.galloc, file_slice);
        return self.compileFiles(ctx, current, path, file_slice, include_tests, chain);
    }

    // compileFiles scans `files` for imports, builds every import concurrently
    // (recursing through buildPath), and then compiles the package with the
    // resulting import table. A compilation that produced diagnostics fails
    // the build (the module is partial and must not be used).
    fn compileFiles(
        self: *Self,
        ctx: *BuildCtx,
        current: ?Source,
        path: []const u8,
        files: FileSlice,
        include_tests: bool,
        chain: ?*const Chain,
    ) anyerror!Module {
        const imports = try self.compilation.scanImports(ctx.io, ctx.galloc, files);
        defer freeImportSlice(ctx.galloc, imports);

        const table = try self.buildImportTable(ctx, current, path, imports, include_tests, chain);
        defer ctx.alloc.free(table);

        var local = Diagnostics.init(std.heap.ArenaAllocator.init(ctx.galloc));
        defer local.deinit();
        const mod = self.compilation.compile(ctx.io, ctx.galloc, ctx.ro, ctx.wo, files, .{ .entries = table }, .{}, &.{}, &local) catch |err| {
            self.mergeDiags(ctx, &local);
            return err;
        };
        if (local.count() > 0) {
            self.mergeDiags(ctx, &local);
            return error.CompileFailed;
        }
        return mod;
    }

    // checkRootCycles walks the full reachable import graph from the build
    // root and fails with error.ImportCycle if it contains a cycle. It runs
    // before any parallel building: a cycle that reaches the same module
    // through two independent paths (e.g. pkg imports both a and b, and a and
    // b import each other) would otherwise deadlock two tasks waiting on each
    // other's in-flight build. A depth-first walk with an explicit ancestor
    // chain detects such cycles; `seen` keeps each module's subtree to one
    // visit.
    fn checkRootCycles(self: *Self, ctx: *BuildCtx, path: []const u8, include_tests: bool) !void {
        const current = self.sourceFor(path);
        const files = if (try self.pathIsFile(ctx.io, ctx.galloc, path))
            try self.loadRawFileSlice(ctx, path)
        else
            try self.loadFileSlice(ctx, path, include_tests);
        defer freeFileSlice(ctx.galloc, files);
        const imports = try self.compilation.scanImports(ctx.io, ctx.galloc, files);
        defer freeImportSlice(ctx.galloc, imports);

        var seen = std.StringHashMap(void).init(ctx.alloc);
        defer seen.deinit();
        try self.checkCycles(ctx, current, path, imports, include_tests, null, &seen);
    }

    fn checkCycles(
        self: *Self,
        ctx: *BuildCtx,
        current: ?Source,
        parent_path: []const u8,
        imports: [][]const u8,
        include_tests: bool,
        chain: ?*const Chain,
        seen: *std.StringHashMap(void),
    ) anyerror!void {
        const here = Chain{ .path = parent_path, .parent = chain };
        for (imports) |raw| {
            const q = try self.qualify(ctx.galloc, current, raw);
            defer ctx.galloc.free(q);
            if (here.contains(q)) return error.ImportCycle;
            if (seen.contains(q)) continue;
            try seen.put(try ctx.alloc.dupe(u8, q), {});

            const sub_current = self.sourceFor(q);
            const sub_files = if (try self.pathIsFile(ctx.io, ctx.galloc, q))
                try self.loadRawFileSlice(ctx, q)
            else
                try self.loadFileSlice(ctx, q, include_tests);
            defer freeFileSlice(ctx.galloc, sub_files);
            const sub_imports = try self.compilation.scanImports(ctx.io, ctx.galloc, sub_files);
            defer freeImportSlice(ctx.galloc, sub_imports);
            try self.checkCycles(ctx, sub_current, q, sub_imports, include_tests, &here, seen);
        }
    }

    // buildImportTable builds every raw import of a package concurrently and
    // returns the ImportTable keyed by raw import path. `parent_path` names the
    // importing package for cycle detection; `chain` is its ancestors.
    fn buildImportTable(
        self: *Self,
        ctx: *BuildCtx,
        current: ?Source,
        parent_path: []const u8,
        imports: [][]const u8,
        include_tests: bool,
        chain: ?*const Chain,
    ) anyerror![]ImportTable.Entry {
        const table = try ctx.alloc.alloc(ImportTable.Entry, imports.len);
        errdefer ctx.alloc.free(table);
        const qpaths = try ctx.alloc.alloc([]const u8, imports.len);
        errdefer ctx.alloc.free(qpaths);

        const here = Chain{ .path = parent_path, .parent = chain };
        // Resolve paths and detect cycles before starting any task, so a cycle
        // is an error rather than a wait on an in-flight ancestor.
        for (imports, 0..) |raw, i| {
            const q = try self.qualify(ctx.galloc, current, raw);
            const qdup = ctx.alloc.dupe(u8, q) catch |err| {
                ctx.galloc.free(q);
                return err;
            };
            ctx.galloc.free(q);
            if (here.contains(qdup)) return error.ImportCycle;
            qpaths[i] = qdup;
        }

        const jobs = try ctx.alloc.alloc(ImportJob, imports.len);
        errdefer ctx.alloc.free(jobs);
        var group: std.Io.Group = .init;
        for (imports, 0..) |raw, i| {
            table[i] = .{ .raw_path = raw, .module = undefined };
            jobs[i] = .{
                .session = self,
                .ctx = ctx,
                .path = qpaths[i],
                .include_tests = include_tests,
                .chain = &here,
                .out = &table[i].module,
                .err = null,
            };
            group.async(ctx.io, buildImportTask, .{&jobs[i]});
        }
        try group.await(ctx.io);
        for (jobs) |*job| {
            if (job.err) |err| return err;
        }
        return table;
    }

    // mergeDiags copies `src`'s diagnostics into the build's shared
    // diagnostics under the Session lock (each concurrent compile has its own
    // Diagnostics, so merging serializes the shared arena).
    fn mergeDiags(self: *Self, ctx: *BuildCtx, src: *const Diagnostics) void {
        if (src.count() == 0) return;
        self.lock.lockUncancelable(ctx.io);
        defer self.lock.unlock(ctx.io);
        for (src.items.items) |d| {
            ctx.diags.append(d.msg, d.beg, d.end) catch {};
        }
    }
};

// BuildCtx is the per-build-call context shared by a build's concurrent tasks.
// It holds the session's store handles, a locked allocator (`galloc`) over the
// Session's allocator for thread-safe general allocation, an arena (`alloc`)
// for graph metadata that lives until the call ends, the in-flight map of
// builds in progress, and the condition used to wait on them.
const BuildCtx = struct {
    io: std.Io,
    ro: stores.RO,
    wo: stores.WO,
    diags: *Diagnostics,
    modules: *std.StringHashMap(Module),
    test_modules: *std.StringHashMap(Module),
    base_allocator: std.mem.Allocator,

    arena: std.heap.ArenaAllocator = undefined,
    arena_locked: LockedAllocator = undefined,
    self_locked: LockedAllocator = undefined,

    /// alloc is the per-call arena allocator for graph metadata.
    alloc: std.mem.Allocator = undefined,
    /// galloc is a locked allocator over the Session's allocator, safe to use
    /// from concurrent tasks.
    galloc: std.mem.Allocator = undefined,

    inflight: std.StringHashMap(*Slot) = undefined,
    cond: std.Io.Condition = .init,
    _setup: bool = false,

    fn init(session: *Session, io: std.Io, ro: stores.RO, wo: stores.WO, diags: *Diagnostics) BuildCtx {
        return .{
            .io = io,
            .ro = ro,
            .wo = wo,
            .diags = diags,
            .modules = &session.modules,
            .test_modules = &session.test_modules,
            .base_allocator = session.allocator,
        };
    }

    /// setup wires the allocation wrappers. It must be called on a BuildCtx at
    /// its final address: the allocator handles it produces point back into
    /// this struct, so the context must not be moved afterward.
    fn setup(self: *BuildCtx) !void {
        // The arena is backed by the (possibly not thread-safe) session
        // allocator; `arena_locked` serializes access to it, and `self_locked`
        // serializes the session allocator for everything else.
        self.arena = std.heap.ArenaAllocator.init(self.base_allocator);
        self.arena_locked = .{ .child = self.arena.allocator(), .io = self.io };
        self.self_locked = .{ .child = self.base_allocator, .io = self.io };
        self.alloc = self.arena_locked.allocator();
        self.galloc = self.self_locked.allocator();
        self.inflight = std.StringHashMap(*Slot).init(self.alloc);
        self._setup = true;
    }

    fn deinit(self: *BuildCtx) void {
        if (self._setup) {
            self.inflight.deinit();
            self.arena.deinit();
            self._setup = false;
        }
    }
};

// Slot is the in-flight record for one package build. The owner fills `result`
// and sets `done`, then broadcasts; concurrent requesters wait on `done` and
// read `result`. Slots live in the build context's arena.
const Slot = struct {
    done: bool = false,
    result: anyerror!Module = error.BuildNotDone,
};

// Chain is an ancestor list for import-cycle detection, threaded through the
// build graph on the stack. `path` is the package's qualified build path.
const Chain = struct {
    path: []const u8,
    parent: ?*const Chain,

    fn contains(self: *const Chain, path: []const u8) bool {
        var it: ?*const Chain = self;
        while (it) |c| : (it = c.parent) {
            if (std.mem.eql(u8, c.path, path)) return true;
        }
        return false;
    }
};

// ImportJob is one concurrent import build: it recurses into `path` and stores
// either its Module or its error for compileFiles to collect.
const ImportJob = struct {
    session: *Session,
    ctx: *BuildCtx,
    path: []const u8,
    include_tests: bool,
    chain: *const Chain,
    out: *Module,
    err: ?anyerror = null,
};

fn buildImportTask(job: *ImportJob) std.Io.Cancelable!void {
    job.out.* = job.session.buildPath(job.ctx, job.path, job.include_tests, job.chain) catch |err| {
        job.err = err;
        return;
    };
}

// freeModuleMap frees the owned keys of a module cache, then deinits it.
fn freeModuleMap(alloc: std.mem.Allocator, map: *std.StringHashMap(Module)) void {
    var it = map.keyIterator();
    while (it.next()) |key| alloc.free(key.*);
    map.deinit();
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
