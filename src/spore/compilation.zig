//! Compilation is the compiler-service abstraction the spore Session talks
//! to. It is a vtable-erased interface (like build.Source): the Session owns
//! the build graph, source loading, module cache, and diagnostics, and asks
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
//! its result from the Session's allocator, and `compile`/`compileScript`
//! post their value into the store the Session passes in (using the Session's
//! allocator for temporaries).
const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");
const compiler = @import("compiler/compiler.zig");
const Module = @import("module.zig");

pub const File = compiler.File;
pub const FileSlice = compiler.FileSlice;
pub const Diagnostics = compiler.Diagnostics;
/// Binding is one compile-time name a script compile is seeded with.
pub const Binding = compiler.Binding;

/// Compilation is a compiler service. `data` is the implementation's state and
/// `vtable` its methods; construct one with an implementation's `compilation`
/// method (e.g. LocalCompilation.compilation).
pub const Compilation = struct {
    data: *anyopaque,
    vtable: *const VTable,

    /// Mode selects how a package's entrypoint is chosen: `module` takes a
    /// package's single unassigned top-level expression; `script` treats the
    /// (single) file as a script and takes its last expression.
    pub const Mode = enum { module, script };

    /// ImportTable maps an import path exactly as spelled in the importing
    /// source to the Module already compiled for it. The compiler asks for
    /// imports by their raw spelling, so keys are raw paths (not qualified
    /// with the importing source's prefix); the Session built each entry by
    /// qualifying the raw path and recursing.
    pub const ImportTable = struct {
        entries: []const Entry,

        pub const Entry = struct {
            raw_path: []const u8,
            module: Module,
        };

        pub fn get(self: ImportTable, raw_path: []const u8) ?Module {
            for (self.entries) |e| {
                if (std.mem.eql(u8, e.raw_path, raw_path)) return e.module;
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

        /// compile compiles `files` into a Module. Imports resolve against
        /// `imports`. Module data is posted to `wo`; `ro` is the read handle
        /// for the same store. Temporaries come from `alloc`.
        compile: *const fn (
            data: *anyopaque,
            io: std.Io,
            alloc: std.mem.Allocator,
            ro: stores.RO,
            wo: stores.WO,
            files: FileSlice,
            imports: ImportTable,
            mode: Mode,
            diags: *Diagnostics,
        ) anyerror!Module,

        /// compileScript compiles a single script against the expected result
        /// type descriptor `expected`, returning the compiled `Lazy` value as
        /// an AnyValue (its output descriptor is `expected`). Imports resolve
        /// against `imports` and the caller's `bindings` are seeded into the
        /// script's scope; the same ownership rules as compile apply.
        compileScript: *const fn (
            data: *anyopaque,
            io: std.Io,
            alloc: std.mem.Allocator,
            ro: stores.RO,
            wo: stores.WO,
            file: File,
            expected: myc.AnyType,
            imports: ImportTable,
            bindings: []const Binding,
            diags: *Diagnostics,
        ) anyerror!myc.AnyValue,

        /// deinit frees the implementation's state. `allocator` is the
        /// allocator the implementation was built with (or is otherwise
        /// responsible for freeing through).
        deinit: *const fn (data: *anyopaque, allocator: std.mem.Allocator) void,
    };

    pub fn scanImports(self: Compilation, io: std.Io, alloc: std.mem.Allocator, files: FileSlice) anyerror![][]const u8 {
        return self.vtable.scanImports(self.data, io, alloc, files);
    }

    pub fn compile(
        self: Compilation,
        io: std.Io,
        alloc: std.mem.Allocator,
        ro: stores.RO,
        wo: stores.WO,
        files: FileSlice,
        imports: ImportTable,
        mode: Mode,
        diags: *Diagnostics,
    ) anyerror!Module {
        return self.vtable.compile(self.data, io, alloc, ro, wo, files, imports, mode, diags);
    }

    pub fn compileScript(
        self: Compilation,
        io: std.Io,
        alloc: std.mem.Allocator,
        ro: stores.RO,
        wo: stores.WO,
        file: File,
        expected: myc.AnyType,
        imports: ImportTable,
        bindings: []const Binding,
        diags: *Diagnostics,
    ) anyerror!myc.AnyValue {
        return self.vtable.compileScript(self.data, io, alloc, ro, wo, file, expected, imports, bindings, diags);
    }

    pub fn deinit(self: Compilation, allocator: std.mem.Allocator) void {
        self.vtable.deinit(self.data, allocator);
    }
};

/// LocalCompilation is the in-process Compilation: it drives the spore
/// Compiler directly. It holds no compiler state of its own (each operation
/// builds a fresh Compiler), so it is safe to call from concurrent build
/// tasks.
pub const LocalCompilation = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) LocalCompilation {
        return .{ .allocator = allocator };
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
        .compile = compileImpl,
        .compileScript = compileScriptImpl,
        .deinit = deinitImpl,
    };

    fn deinitImpl(data: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *LocalCompilation = @ptrCast(@alignCast(data));
        self.deinit(allocator);
    }

    fn scanImportsImpl(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, files: FileSlice) anyerror![][]const u8 {
        _ = data;
        _ = io;
        var empty = compiler.ImportMap.init(alloc);
        defer empty.deinit();
        var comp = compiler.Compiler.init(alloc, compiler.preamble, empty);
        defer comp.deinit();
        return comp.scanImports(alloc, files);
    }

    fn compileImpl(
        data: *anyopaque,
        io: std.Io,
        alloc: std.mem.Allocator,
        ro: stores.RO,
        wo: stores.WO,
        files: FileSlice,
        imports: Compilation.ImportTable,
        mode: Compilation.Mode,
        diags: *Diagnostics,
    ) anyerror!Module {
        _ = data;
        var map = try importMap(alloc, imports);
        defer map.deinit();
        var comp = compiler.Compiler.init(alloc, compiler.preamble, map);
        defer comp.deinit();
        return switch (mode) {
            .module => comp.compile(io, wo, ro, files, diags),
            .script => {
                if (files.len != 1) return error.ImportNotFound;
                return comp.compileScriptModule(io, wo, ro, files[0].contents, diags);
            },
        };
    }

    fn compileScriptImpl(
        data: *anyopaque,
        io: std.Io,
        alloc: std.mem.Allocator,
        ro: stores.RO,
        wo: stores.WO,
        file: File,
        expected: myc.AnyType,
        imports: Compilation.ImportTable,
        bindings: []const Binding,
        diags: *Diagnostics,
    ) anyerror!myc.AnyValue {
        _ = data;
        var map = try importMap(alloc, imports);
        defer map.deinit();
        var comp = compiler.Compiler.init(alloc, compiler.preamble, map);
        defer comp.deinit();
        comp.bindings = bindings;
        return comp.compileScriptAt(io, wo, ro, file, expected, diags);
    }
};

/// importMap materializes a Compilation.ImportTable as the string-keyed map
/// the compiler resolves imports against. Keys are the raw import paths (the
/// compiler asks for imports by their source spelling); both the paths and
/// the modules are borrowed from the table.
fn importMap(alloc: std.mem.Allocator, table: Compilation.ImportTable) !compiler.ImportMap {
    var map = compiler.ImportMap.init(alloc);
    errdefer map.deinit();
    for (table.entries) |entry| {
        try map.put(entry.raw_path, entry.module);
    }
    return map;
}
