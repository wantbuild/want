//! Compilation is the compiler-service abstraction the spore Session talks
//! to. It is a vtable-erased interface (like build.Source): the Session owns
//! the build graph, source loading, package cache, and diagnostics, and asks
//! the Compilation only to (a) find a package's direct imports and (b)
//! compile one package given its already-compiled imports.
//!
//! Two implementations exist:
//!   * LocalCompilation (this file) runs the in-process Compiler.
//!   * exec/spore's JobCompilation routes the same two operations through a
//!     sys.Ctx, so compilation happens as cacheable child jobs. It lives
//!     outside this module (and outside the spore module), so no spore
//!     component depends on the want job system.
//!
//! Both operations write into Session-owned memory: `scanImports` allocates
//! its result from the Session's allocator, and `compile` posts its Package
//! into the store the Session passes in (using the Session's allocator for
//! temporaries).
const std = @import("std");
const stores = @import("stores");
const compiler = @import("compiler/compiler.zig");
const Package = @import("package.zig");

pub const File = compiler.File;
pub const FileSlice = compiler.FileSlice;
pub const Diagnostics = compiler.Diagnostics;
/// Binding is one compile-time name a compile is seeded with.
pub const Binding = compiler.Binding;
/// Expected maps an exported symbol name to the type its value must have.
pub const Expected = compiler.Expected;

/// Compilation is a compiler service. `data` is the implementation's state and
/// `vtable` its methods; construct one with an implementation's `compilation`
/// method (e.g. LocalCompilation.compilation).
pub const Compilation = struct {
    data: *anyopaque,
    vtable: *const VTable,

    /// ImportTable maps an import path exactly as spelled in the importing
    /// source to the Package already compiled for it. The compiler asks for
    /// imports by their raw spelling, so keys are raw paths (not qualified
    /// with the importing source's prefix); the Session built each entry by
    /// qualifying the raw path and recursing.
    pub const ImportTable = struct {
        entries: []const Entry,

        pub const Entry = struct {
            raw_path: []const u8,
            package: Package,
        };

        pub fn get(self: ImportTable, raw_path: []const u8) ?Package {
            for (self.entries) |e| {
                if (std.mem.eql(u8, e.raw_path, raw_path)) return e.package;
            }
            return null;
        }
    };

    pub const VTable = struct {
        /// scanImports returns the direct imports of `files`, one entry per
        /// distinct raw import path, allocated from `alloc` (Session-owned).
        scanImports: *const fn (
            data: *anyopaque,
            io: std.Io,
            alloc: std.mem.Allocator,
            files: FileSlice,
        ) anyerror![][]const u8,

        /// scanEmbeds returns the raw paths named by `(#embedFile "path")`
        /// forms anywhere in `files`, one entry per distinct path, allocated
        /// from `alloc` (Session-owned). The Session loads each path and passes
        /// the bytes back through `compile`'s embed table.
        scanEmbeds: *const fn (
            data: *anyopaque,
            io: std.Io,
            alloc: std.mem.Allocator,
            files: FileSlice,
        ) anyerror![][]const u8,

        /// compile compiles `files` into a Package. Imports resolve against
        /// `imports`; `embeds` supplies each `#embedFile` path's bytes;
        /// `expected` constrains exported symbols (and the main under the
        /// empty name); `bindings` are seeded into every file scope. Package
        /// data is posted to `wo`; `ro` is the read handle for the same store.
        /// Temporaries come from `alloc`.
        compile: *const fn (
            data: *anyopaque,
            io: std.Io,
            alloc: std.mem.Allocator,
            ro: stores.RO,
            wo: stores.WO,
            files: FileSlice,
            imports: ImportTable,
            embeds: compiler.EmbedTable,
            expected: Expected,
            bindings: []const Binding,
            diags: *Diagnostics,
        ) anyerror!Package,

        /// deinit frees the implementation's state. `allocator` is the
        /// allocator the implementation was built with (or is otherwise
        /// responsible for freeing through).
        deinit: *const fn (data: *anyopaque, allocator: std.mem.Allocator) void,
    };

    pub fn scanImports(self: Compilation, io: std.Io, alloc: std.mem.Allocator, files: FileSlice) anyerror![][]const u8 {
        return self.vtable.scanImports(self.data, io, alloc, files);
    }

    pub fn scanEmbeds(self: Compilation, io: std.Io, alloc: std.mem.Allocator, files: FileSlice) anyerror![][]const u8 {
        return self.vtable.scanEmbeds(self.data, io, alloc, files);
    }

    pub fn compile(
        self: Compilation,
        io: std.Io,
        alloc: std.mem.Allocator,
        ro: stores.RO,
        wo: stores.WO,
        files: FileSlice,
        imports: ImportTable,
        embeds: compiler.EmbedTable,
        expected: Expected,
        bindings: []const Binding,
        diags: *Diagnostics,
    ) anyerror!Package {
        return self.vtable.compile(self.data, io, alloc, ro, wo, files, imports, embeds, expected, bindings, diags);
    }

    pub fn deinit(self: Compilation, allocator: std.mem.Allocator) void {
        self.vtable.deinit(self.data, allocator);
    }
};

/// LocalCompilation is the in-process Compilation: it drives the spore
/// Compiler directly. It holds no compiler state of its own (each operation
/// builds a fresh Compiler), so it is safe to call from concurrent build
/// tasks. `mvm` is the VM the Compiler constant-folds against; it is borrowed
/// and must outlive the LocalCompilation.
pub const LocalCompilation = struct {
    allocator: std.mem.Allocator,
    mvm: compiler.MVM,

    pub fn init(allocator: std.mem.Allocator, mvm: compiler.MVM) LocalCompilation {
        return .{ .allocator = allocator, .mvm = mvm };
    }

    /// compilation returns the erased vtable handle bound to this instance.
    /// The instance must outlive the returned handle; free it with deinit.
    pub fn compilation(self: *LocalCompilation) Compilation {
        return .{ .data = @ptrCast(self), .vtable = &vtable };
    }

    /// deinit frees the instance. `allocator` must be the allocator the
    /// instance was created with.
    pub fn deinit(self: *LocalCompilation, allocator: std.mem.Allocator) void {
        allocator.destroy(self);
    }

    const vtable = Compilation.VTable{
        .scanImports = scanImportsImpl,
        .scanEmbeds = scanEmbedsImpl,
        .compile = compileImpl,
        .deinit = deinitImpl,
    };

    fn deinitImpl(data: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *LocalCompilation = @ptrCast(@alignCast(data));
        self.deinit(allocator);
    }

    fn scanImportsImpl(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, files: FileSlice) anyerror![][]const u8 {
        const self: *LocalCompilation = @ptrCast(@alignCast(data));
        _ = io;
        var empty = compiler.ImportMap.init(alloc);
        defer empty.deinit();
        var comp = try compiler.Compiler.init(alloc, compiler.preamble, empty, self.mvm);
        defer comp.deinit();
        return comp.scanImports(alloc, files);
    }

    fn scanEmbedsImpl(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, files: FileSlice) anyerror![][]const u8 {
        const self: *LocalCompilation = @ptrCast(@alignCast(data));
        _ = io;
        var empty = compiler.ImportMap.init(alloc);
        defer empty.deinit();
        var comp = try compiler.Compiler.init(alloc, compiler.preamble, empty, self.mvm);
        defer comp.deinit();
        return comp.scanEmbeds(alloc, files);
    }

    fn compileImpl(
        data: *anyopaque,
        io: std.Io,
        alloc: std.mem.Allocator,
        ro: stores.RO,
        wo: stores.WO,
        files: FileSlice,
        imports: Compilation.ImportTable,
        embeds: compiler.EmbedTable,
        expected: Expected,
        bindings: []const Binding,
        diags: *Diagnostics,
    ) anyerror!Package {
        const self: *LocalCompilation = @ptrCast(@alignCast(data));
        var map = try importMap(alloc, imports);
        defer map.deinit();
        var comp = try compiler.Compiler.init(alloc, compiler.preamble, map, self.mvm);
        defer comp.deinit();
        comp.bindings = bindings;
        comp.embeds = embeds;
        const pkg = try comp.compile(io, wo, ro, files, expected, diags);
        return try pkg.clone(alloc);
    }
};

/// importMap materializes a Compilation.ImportTable as the string-keyed map
/// the compiler resolves imports against. Keys are the raw import paths (the
/// compiler asks for imports by their source spelling); both the paths and
/// the packages are borrowed from the table.
fn importMap(alloc: std.mem.Allocator, table: Compilation.ImportTable) !compiler.ImportMap {
    var map = compiler.ImportMap.init(alloc);
    errdefer map.deinit();
    for (table.entries) |entry| {
        try map.put(entry.raw_path, entry.package);
    }
    return map;
}
