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

/// evalMain loads a package's entry value and returns it as T. A Lazy entry is
/// forced on the mvm; a constant entry is unwrapped directly. A package with
/// no entry records the script diagnostic and fails.
fn evalMain(comptime T: type, io: std.Io, scratch: std.mem.Allocator, result_alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, diags: *Diagnostics, pkg: Package) !T {
    const av = pkg.main(io, scratch, ro) catch |e| switch (e) {
        error.NoMain => {
            try diags.appendUnlocated("script must end with an expression");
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

/// packageMain evaluates a compiled package's main entry as T: the single
/// unassigned top-level expression a script ends with (a trailing lambda
/// becomes a Proc, an SExpr a Lazy). A package without a main records the
/// script diagnostic into `out` (or an internal arena when null) and fails
/// with error.CompileFailed. `scratch` frees the VM state and unwrap copies
/// as the call unwinds; `result_alloc` owns the unmarshalled result.
pub fn packageMain(comptime T: type, out: ?*Diagnostics, io: std.Io, scratch: std.mem.Allocator, result_alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, pkg: Package) !T {
    var internal = Diagnostics.init(std.heap.ArenaAllocator.init(scratch));
    defer internal.deinit();
    const diags: *Diagnostics = out orelse &internal;
    return evalMain(T, io, scratch, result_alloc, ro, wo, diags, pkg);
}

/// packageAsStruct assembles a config-shaped T (an annotated Distinct Struct,
/// see isConfigType) from a compiled package's exported fields, one field per
/// export. A Zig optional field is an optional export: a missing export is
/// null and a present one must have the payload type (the compiler constrains
/// it when the package came from buildScript). The package's main entry is not
/// consulted: exports are the struct's fields. A non-config T has no fields
/// to assemble — evaluate such a package with packageMain instead — so this
/// records "script must end with an expression" and fails. `scratch` frees
/// the namespace lookups and diagnostics as the call unwinds; `result_alloc`
/// owns the unmarshalled result.
pub fn packageAsStruct(comptime T: type, out: ?*Diagnostics, io: std.Io, scratch: std.mem.Allocator, result_alloc: std.mem.Allocator, s: stores.RO, pkg: Package) !T {
    var internal = Diagnostics.init(std.heap.ArenaAllocator.init(scratch));
    defer internal.deinit();
    const diags: *Diagnostics = out orelse &internal;

    if (comptime isConfigType(T)) {
        return packageAsStructFields(T, diags, io, scratch, result_alloc, s, pkg);
    }
    try diags.appendUnlocated("script must end with an expression");
    return error.CompileFailed;
}

/// packageAsStructFields is packageAsStruct's field assembly for a config-shaped
/// T: every export is looked up by field name and unmarshalled into the
/// field. Optional fields may be absent.
fn packageAsStructFields(comptime T: type, diags: *Diagnostics, io: std.Io, scratch: std.mem.Allocator, result_alloc: std.mem.Allocator, s: stores.RO, pkg: Package) !T {
    const M = comptime zmyc.marshallerOf(T);
    var result: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types, 0..) |name, ftype, i| {
        const av = try myccanon.nsGet(io, scratch, s, pkg.ns, name);
        if (comptime isOptionalField(T, i)) {
            if (av) |present| {
                const child = @typeInfo(ftype).optional.child;
                @field(result, name) = @as(ftype, try M.unwrapAnyValue(child, io, result_alloc, s, present));
            } else {
                @field(result, name) = null;
            }
        } else {
            const present = av orelse {
                const msg = try std.fmt.allocPrint(scratch, "missing package export '{s}'", .{name});
                defer scratch.free(msg);
                try diags.appendUnlocated(msg);
                return error.CompileFailed;
            };
            const FW = MLFieldType(T, i);
            const wire = try myc.load(FW, io, s, .{ .cid = present.ref.cid });
            @field(result, name) = try M.unmarshal(ftype, result_alloc, io, s, wire);
        }
    }
    return result;
}

pub const File = compiler.File;
pub const FileSlice = compiler.FileSlice;
const Package = @import("package.zig");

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
// package-relative. An import may name a source explicitly with its prefix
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
    // read_file returns the raw bytes of any file named by `path`, not just
    // `.sp` sources. `#embedFile` uses it; `path` is prefix-stripped before
    // the callback runs, and ImportNotFound means this source has no such file.
    read_file: *const fn (data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror![]u8,
    // read_dir returns every regular file under the directory named by
    // `path`, recursively, each with its path relative to that directory (no
    // leading slash) and sorted by path. `#embedFiles` uses it; `path` is
    // prefix-stripped before the callback runs, and ImportNotFound means this
    // source has no such directory. The File names and contents are owned by
    // `alloc`.
    read_dir: *const fn (data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice,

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

    // readFile returns the raw bytes of the file at `path`, for `#embedFile`.
    // Like import/isFile, `path` must carry this source's prefix, which is
    // stripped before the callback runs.
    pub fn readFile(self: Source, io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        if (!std.mem.startsWith(u8, path, self.prefix)) {
            return error.ImportNotFound;
        }
        return self.read_file(self.data, io, alloc, path[self.prefix.len..]);
    }

    // readDir returns the regular files under the directory at `path`, for
    // `#embedFiles`. Like readFile, `path` must carry this source's prefix,
    // which is stripped before the callback runs.
    pub fn readDir(self: Source, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !FileSlice {
        if (!std.mem.startsWith(u8, path, self.prefix)) {
            return error.ImportNotFound;
        }
        return self.read_dir(self.data, io, alloc, path[self.prefix.len..]);
    }
};

pub const WantFSSource = @import("source/wantfs.zig");
pub const JSONSource = @import("source/json.zig");
pub const DirSource = @import("source/dir.zig");

/// sourceName returns the namespace name a source prefix registers under: the
// part before the first ':', or the whole prefix when it has no colon. The
// unnamed worktree ("") registers under "".
fn sourceName(prefix: []const u8) []const u8 {
    return prefix[0 .. std.mem.indexOfScalar(u8, prefix, ':') orelse prefix.len];
}

// Session is the top-level type for working with a set of spore sources: it
// owns the source registry, the compiler service, one store, and the package
// caches, and exposes build and eval operations over them. `srcs` are
// external sources referencing state owned by the caller; the spore standard
// library is appended automatically under the "core:" prefix.
//
// The Session owns the build graph: it loads source files, asks its
// Compilation service to find each package's imports, builds every import
// concurrently (std.Io), and then asks the Compilation to compile the package
// given its already-compiled imports. Compiled packages are cached in
// `packages`/`test_packages`, keyed by their canonical (prefixed) package path.
//
// Every build and eval compiles into the session's store: reads resolve
// imports through it and writes post the new packages into it, so the caches
// and the store are always coherent. Callers that want compiled packages in a
// particular store (e.g. the job store backing a spore.compile job) pass that
// store at init; a Package references its session's store and so must not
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
        /// store receives every package the session compiles. It must outlive
        /// the session and every Package it produced; with JobCompilation it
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
    packages: std.StringHashMap(Package),
    /// test_packages caches build_test builds (which include `_test.sp`
    /// sources) keyed by package path, kept separate so the two build modes
    /// never return each other's (differently filtered) packages.
    test_packages: std.StringHashMap(Package),
    /// owned_packages tracks compiled packages' owned file metadata so
    /// Session.deinit releases it. Packages returned to callers are borrowed
    /// for the Session's lifetime; call Package.clone to outlive it.
    owned_packages: std.ArrayList(Package) = .empty,
    /// lock guards packages/test_packages and every per-build context's
    /// in-flight set, condition, and diagnostics merge. It is shared across a
    /// build's concurrent tasks; the persistent caches it also protects live
    /// as long as the Session.
    lock: std.Io.Mutex = .init,

    // Test running is implemented in test.zig; its API is exposed here so the
    // top-level surface stays small. The ro/wo parameters these functions take
    // are the store the package and its results live in (normally the
    // session's own store).
    pub const TestOutcomeT = test_runner.TestOutcomeT;
    pub const TestEntry = test_runner.TestEntry;
    pub const RunResult = test_runner.RunResult;
    pub const PackageResults = test_runner.PackageResults;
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
            .packages = std.StringHashMap(Package).init(allocator),
            .test_packages = std.StringHashMap(Package).init(allocator),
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

        for (self.owned_packages.items) |pkg| pkg.deinit(self.allocator);
        self.owned_packages.deinit(self.allocator);
        freePackageMap(self.allocator, &self.packages);
        freePackageMap(self.allocator, &self.test_packages);
    }

    /// ro returns the read handle of the session's store.
    pub fn ro(self: *Self) stores.RO {
        return self.store.ro();
    }

    /// wo returns the write handle of the session's store.
    pub fn wo(self: *Self) stores.WO {
        return self.store.wo();
    }

    // build compiles the package at `path` and returns its Package. Source
    // files come from the Session's `srcs`; packages are marshalled into the
    // session's store. When the compilation fails (diagnostics are produced),
    // `diags` is populated with the error details and error.CompileFailed is
    // returned. A `path` that resolves to a source file (rather than a
    // directory/package) is compiled as a one-file package: its single
    // unassigned top-level expression is the entry under the empty name.
    pub fn build(self: *Self, io: std.Io, path: []const u8, diags: *Diagnostics) !Package {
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
    // `_test.sp` sources, so the returned Package carries the package's test
    // Procs (populating `tests`) ready for a test runner.
    pub fn build_test(self: *Self, io: std.Io, path: []const u8, diags: *Diagnostics) !Package {
        var ctx = BuildCtx.init(self, io, self.ro(), self.wo(), diags);
        defer ctx.deinit();
        try ctx.setup();
        try self.checkRootCycles(&ctx, path, true);
        return self.buildPath(&ctx, path, true, null);
    }

    // evalScript compiles `script` as a one-file package and evaluates its
    // entry, returning the result unmarshalled into the Zig type `T`. A
    // package with a main entry evaluates it as T (see packageMain); otherwise
    // a config-shaped T is assembled from the package's exported fields (see
    // packageAsStruct). The compiler is given the result type as an expected
    // type, so context-typed literals (lists, structs) coerce correctly.
    // Imports are resolved from the Session's sources and the standard
    // library; the script and its dependencies are compiled and run in the
    // session's store, and the mycelium result lives there too. One allocator
    // serves both scratch and result for one-shot evals.
    pub fn evalScript(self: *Self, comptime T: type, io: std.Io, alloc: std.mem.Allocator, script: []const u8) !T {
        const pkg = try self.buildScript(T, null, io, alloc, script);
        if (try pkg.hasMain(io, alloc, self.ro())) {
            return packageMain(T, null, io, alloc, alloc, self.ro(), self.wo(), pkg);
        }
        return packageAsStruct(T, null, io, alloc, alloc, self.ro(), pkg);
    }

    // buildScript compiles `script` (a one-file spore package) into a Package
    // and returns it. The compiler is expected-type mapped from T: the result
    // type under the empty name, plus, for a config-shaped T (an annotated
    // Distinct Struct), every export field's type, so a body of exports is
    // compiled against its field types (and a trailing expression against the
    // result type). A Zig optional field is an optional export and is
    // constrained to its payload type (see MLPresentFieldType); whether it is
    // present is packageAsStruct's business.
    //
    // When `out` is set, compile diagnostics are recorded into it (the caller
    // owns and deinits it) and error.CompileFailed is returned once any were
    // recorded, so the caller can report them with the reason. `scratch`
    // backs everything the compile frees before returning and should be an
    // allocator that really frees (the job allocator), not a scope arena.
    pub fn buildScript(self: *Self, comptime T: type, out: ?*Diagnostics, io: std.Io, scratch: std.mem.Allocator, script: []const u8) !Package {
        return self.buildScriptExtra(T, out, io, scratch, script, &.{});
    }

    // buildScriptExtra is buildScript with additional expected exports seeded
    // beyond T's fields. Each entry constrains an export T does not name (for
    // example the WANT's optional `.secrets` export, which lives outside
    // ModuleConfig so a struct-literal WANT body need not name it). An entry's
    // wire type must be derived under T's own marshaller, exactly as T's
    // fields are; extra entries may be absent from the compiled body without
    // error (they are only constrained when present).
    pub fn buildScriptExtra(self: *Self, comptime T: type, out: ?*Diagnostics, io: std.Io, scratch: std.mem.Allocator, script: []const u8, extra: []const compiler.Expected.Entry) !Package {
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
        const embeds = try self.compilation.scanEmbeds(io, ctx.galloc, files[0..]);
        defer freeImportSlice(ctx.galloc, embeds);
        {
            var seen = std.StringHashMap(void).init(ctx.alloc);
            defer seen.deinit();
            try self.checkCycles(&ctx, current, "", imports, false, null, &seen);
        }
        const table = try self.buildImportTable(&ctx, current, "", imports, false, null);
        defer ctx.alloc.free(table);
        const embed_table = try self.buildEmbedTable(&ctx, current, embeds);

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

        const pkg = try self.compilation.compile(io, ctx.galloc, store_ro, store_wo, files[0..], .{ .entries = table }, embed_table, .{ .entries = entries[0..n] }, self.prelude, diags);
        if (diags.count() > 0) {
            pkg.deinit(ctx.galloc);
            return error.CompileFailed;
        }
        self.trackPackage(io, pkg) catch |err| {
            pkg.deinit(ctx.galloc);
            return err;
        };
        return pkg;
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
    // returns its Package. Imports are resolved from the Session's sources and
    // the standard library; the imported packages are built into the same store
    // first, exactly like build. The file's single unassigned top-level
    // expression is the package's entry under the empty name: a trailing lambda
    // becomes a Proc ready for spore.run, and an SExpr becomes a Lazy.
    fn buildFile(self: *Self, ctx: *BuildCtx, path: []const u8, chain: ?*const Chain) !Package {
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

    // buildPath builds (or returns the cached) Package for `path`, recursively
    // building any imported packages first. Concurrent requests for the same
    // path share one build via the context's in-flight map; `chain` names the
    // package's ancestors so import cycles fail instead of self-waiting.
    // Diagnostic details of a failed compilation are written to ctx.diags.
    fn buildPath(self: *Self, ctx: *BuildCtx, path: []const u8, include_tests: bool, chain: ?*const Chain) anyerror!Package {
        const cache = if (include_tests) ctx.test_packages else ctx.packages;
        try self.lock.lock(ctx.io);
        if (cache.get(path)) |pkg| {
            self.lock.unlock(ctx.io);
            return pkg;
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
        if (res) |pkg| {
            // Under self.lock, so the check and the insert are atomic. A
            // concurrent eval sharing this cache may have cached `path`
            // first; inserting again would leave our duplicated key
            // unreferenced (StringHashMap.put keeps the existing key).
            if (!cache.contains(path)) {
                const owned = ctx.galloc.dupe(u8, path) catch null;
                if (owned) |k| cache.put(k, pkg) catch ctx.galloc.free(k);
            }
        } else |_| {}
        _ = ctx.inflight.remove(path);
        ctx.cond.broadcast(ctx.io);
        self.lock.unlock(ctx.io);
        return res;
    }

    fn buildPathWork(self: *Self, ctx: *BuildCtx, path: []const u8, include_tests: bool, chain: ?*const Chain) anyerror!Package {
        const current = self.sourceFor(path);
        const file_slice = try self.loadFileSlice(ctx, path, include_tests);
        defer freeFileSlice(ctx.galloc, file_slice);
        return self.compileFiles(ctx, current, path, file_slice, include_tests, chain);
    }

    // buildEmbedTable loads the bytes for each raw embed path of a package.
    // Each path is qualified against the importing source (exactly like an
    // import) and read raw, without the `.sp` filter imports apply. A path
    // that cannot be read is omitted, so the compiler reports it at the
    // `#embedFile`/`#embedFiles` node instead. A path tagged with
    // EMBED_FILES_TAG names an `#embedFiles` directory: it is read with
    // readDir and its files encoded into the entry's contents, keeping both
    // embed forms in one table (and so in one wire form). Entries live in
    // ctx.alloc (the build arena).
    fn buildEmbedTable(self: *Self, ctx: *BuildCtx, current: ?Source, embeds: [][]const u8) !compiler.EmbedTable {
        const entries = try ctx.alloc.alloc(compiler.EmbedTable.Entry, embeds.len);
        var n: usize = 0;
        for (embeds) |raw| {
            const tagged = std.mem.startsWith(u8, raw, compiler.EMBED_FILES_TAG);
            const spelled = if (tagged) raw[compiler.EMBED_FILES_TAG.len..] else raw;
            const q = try self.qualify(ctx.alloc, current, spelled);
            const src = self.sourceFor(q) orelse continue;
            const contents = if (tagged) blk: {
                const files = src.readDir(ctx.io, ctx.alloc, q) catch continue;
                const packed_files = try ctx.alloc.alloc(compiler.EmbedFile, files.len);
                for (files, 0..) |f, i| packed_files[i] = .{ .path = f.name, .contents = f.contents };
                break :blk try compiler.encodeEmbedFiles(ctx.alloc, packed_files);
            } else src.readFile(ctx.io, ctx.alloc, q) catch continue;
            // Keyed by the raw spelling (tag included): codegen looks up the
            // path exactly as it appears in the embed form, not its qualified
            // form.
            entries[n] = .{ .path = raw, .contents = contents };
            n += 1;
        }
        return .{ .entries = entries[0..n] };
    }

    // compileFiles scans `files` for imports, builds every import concurrently
    // (recursing through buildPath), and then compiles the package with the
    // resulting import table. A compilation that produced diagnostics fails
    // the build (the package is partial and must not be used).
    fn compileFiles(
        self: *Self,
        ctx: *BuildCtx,
        current: ?Source,
        path: []const u8,
        files: FileSlice,
        include_tests: bool,
        chain: ?*const Chain,
    ) anyerror!Package {
        const imports = try self.compilation.scanImports(ctx.io, ctx.galloc, files);
        defer freeImportSlice(ctx.galloc, imports);
        const embeds = try self.compilation.scanEmbeds(ctx.io, ctx.galloc, files);
        defer freeImportSlice(ctx.galloc, embeds);

        const table = try self.buildImportTable(ctx, current, path, imports, include_tests, chain);
        defer ctx.alloc.free(table);
        const embed_table = try self.buildEmbedTable(ctx, current, embeds);

        var local = Diagnostics.init(std.heap.ArenaAllocator.init(ctx.galloc));
        defer local.deinit();
        const pkg = self.compilation.compile(ctx.io, ctx.galloc, ctx.ro, ctx.wo, files, .{ .entries = table }, embed_table, .{}, &.{}, &local) catch |err| {
            self.mergeDiags(ctx, &local, path);
            return err;
        };
        if (local.count() > 0) {
            self.mergeDiags(ctx, &local, path);
            pkg.deinit(ctx.galloc);
            return error.CompileFailed;
        }
        self.trackPackage(ctx.io, pkg) catch |err| {
            pkg.deinit(ctx.galloc);
            return err;
        };
        return pkg;
    }

    // checkRootCycles walks the full reachable import graph from the build
    // root and fails with error.ImportCycle if it contains a cycle. It runs
    // before any parallel building: a cycle that reaches the same package
    // through two independent paths (e.g. pkg imports both a and b, and a and
    // b import each other) would otherwise deadlock two tasks waiting on each
    // other's in-flight build. A depth-first walk with an explicit ancestor
    // chain detects such cycles; `seen` keeps each package's subtree to one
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
            table[i] = .{ .raw_path = raw, .package = undefined };
            jobs[i] = .{
                .session = self,
                .ctx = ctx,
                .path = qpaths[i],
                .include_tests = include_tests,
                .chain = &here,
                .out = &table[i].package,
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

    // mergeDiags copies `src`'s diagnostics and their referenced source files
    // into the build's shared diagnostics under the Session lock. File names
    // are qualified with the package path (or the single-file path) and
    // duplicate sources are shared through the diagnostics file table, so each
    // source travels once and diagnostics are remapped to its index.
    fn mergeDiags(self: *Self, ctx: *BuildCtx, src: *const Diagnostics, package_path: []const u8) void {
        if (src.count() == 0) return;
        self.lock.lockUncancelable(ctx.io);
        defer self.lock.unlock(ctx.io);
        const map = ctx.alloc.alloc(u32, src.files.items.len) catch return;
        for (src.files.items, 0..) |f, i| {
            const qualified = qualifyDiagFileName(ctx.alloc, package_path, f.name) catch f.name;
            map[i] = ctx.diags.addFile(qualified, f.contents) catch return;
        }
        for (src.items.items) |d| {
            const mapped: ?u32 = if (d.file) |fi| (if (fi < map.len) map[fi] else null) else null;
            ctx.diags.appendLocated(d.msg, mapped, d.line_beg, d.col_beg, d.line_end, d.col_end) catch return;
        }
    }

    /// trackPackage records a freshly compiled Package's file metadata so the
    /// Session frees it on deinit.
    fn trackPackage(self: *Self, io: std.Io, pkg: Package) !void {
        try self.lock.lock(io);
        defer self.lock.unlock(io);
        try self.owned_packages.append(self.allocator, pkg);
    }

    /// qualifyDiagFileName turns a compile-local file name (a package member
    /// basename, or empty for a script) into the canonical display path.
    fn qualifyDiagFileName(alloc: std.mem.Allocator, package_path: []const u8, file_name: []const u8) ![]const u8 {
        if (file_name.len == 0) return alloc.dupe(u8, package_path);
        if (file_name[0] == '<') return alloc.dupe(u8, file_name);
        if (std.mem.endsWith(u8, package_path, ".sp")) return alloc.dupe(u8, package_path);
        if (package_path.len == 0) return alloc.dupe(u8, file_name);
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ package_path, file_name });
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
    packages: *std.StringHashMap(Package),
    test_packages: *std.StringHashMap(Package),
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
            .packages = &session.packages,
            .test_packages = &session.test_packages,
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
    result: anyerror!Package = error.BuildNotDone,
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
// either its Package or its error for compileFiles to collect.
const ImportJob = struct {
    session: *Session,
    ctx: *BuildCtx,
    path: []const u8,
    include_tests: bool,
    chain: *const Chain,
    out: *Package,
    err: ?anyerror = null,
};

fn buildImportTask(job: *ImportJob) std.Io.Cancelable!void {
    job.out.* = job.session.buildPath(job.ctx, job.path, job.include_tests, job.chain) catch |err| {
        job.err = err;
        return;
    };
}

// freePackageMap frees the owned keys of a package cache, then deinits it.
fn freePackageMap(alloc: std.mem.Allocator, map: *std.StringHashMap(Package)) void {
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
