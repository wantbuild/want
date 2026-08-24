const std = @import("std");
const stores = @import("stores");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");
const compiler = @import("compiler.zig");

// StdLib is the standard library source, embedded at compile time as a
// JSONSource whose keys are package paths relative to the stdlib root. The
// Builder appends it as the last source, so imports of standard library
// packages resolve without callers naming it explicitly.
const StdLib = JSONSource.init(@import("spore_stdlib").json);

const File = compiler.File;
const FileSlice = compiler.FileSlice;

const Module = compiler.Module;
const Compiler = compiler.Compiler;
const Diagnostics = compiler.Diagnostics;
const preamble = compiler.preamble;
const ModuleImporter = compiler.ModuleImporter;

// Source resolves a package path to the source files that make it up. It is
// a vtable-erased callback; holding types keep whatever state they need. A
// `prefix` namespaces the paths this source owns.
pub const Source = struct {
    prefix: []const u8 = "",
    data: *anyopaque,
    func: *const fn (data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice,

    // import returns NotFound unless `path` starts with `prefix`; when it
    // does, it strips the prefix and dispatches the remainder to `func`.
    pub fn import(self: Source, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !FileSlice {
        if (!std.mem.startsWith(u8, path, self.prefix)) {
            return error.NotFound;
        }
        return self.func(self.data, io, alloc, path[self.prefix.len..]);
    }
};

// WantFSSource produces FileSlices from a wantfs.Root. It is created per
// build; io and allocation are passed through the callback args.
pub const WantFSSource = struct {
    ro: stores.RO,
    root: wantfs.Root,

    pub fn init(ro: stores.RO, root: wantfs.Root) WantFSSource {
        return .{ .ro = ro, .root = root };
    }

    // source erases the importer into a Source callback bound to this
    // instance.
    pub fn source(self: *WantFSSource) Source {
        return .{ .data = @ptrCast(self), .func = wantfsImportFn };
    }

    // load materializes the FileSlice for `path` out of the Root.
    fn load(self: *WantFSSource, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !FileSlice {
        const mentries = try zmyc.unmarshal([]wantfs.MEntry, alloc, io, self.ro, self.root.idx.entries);
        defer alloc.free(mentries);

        const entries = try decodeEntries(alloc, io, self.ro, mentries);
        defer freeEntries(alloc, entries);

        if (try isDir(entries, path)) {
            return collectDir(alloc, io, self.ro, entries, path);
        }

        // Only regular spore source files are imported.
        if (!std.mem.endsWith(u8, path, ".sp")) return error.NotFound;

        const contents = try readFile(alloc, io, self.ro, entries, path);
        errdefer alloc.free(contents);

        const name = try alloc.dupe(u8, basename(path));
        errdefer alloc.free(name);
        const out = try alloc.alloc(File, 1);
        errdefer alloc.free(out);
        out[0] = .{ .name = name, .contents = contents };
        return out;
    }
};

fn wantfsImportFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice {
    const wf: *WantFSSource = @ptrCast(@alignCast(data));
    return wf.load(io, alloc, path);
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
        return .{ .data = @ptrCast(@constCast(self)), .func = jsonImportFn };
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
            if (!std.mem.endsWith(u8, path, ".sp")) return error.NotFound;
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
        if (files.items.len == 0) return error.NotFound;
        std.mem.sort(File, files.items, {}, lessThanFile);
        return files.toOwnedSlice(alloc);
    }
};

fn jsonImportFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice {
    const j: *const JSONSource = @ptrCast(@alignCast(data));
    return j.load(io, alloc, path);
}

// Builder builds a Module from a set of sources, recursively compiling every
// imported package. `srcs` are external importers referencing state owned by
// the caller; the standard library is appended as the last source
// automatically. Compiled modules are cached in `modules`, keyed by package
// path, and imports resolve against that map via a single ModuleImporter
// callback.
pub const Builder = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    srcs: []const Source,
    stdlib: Source,
    modules: std.StringHashMap(Module),
    building: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator, srcs: []const Source) Self {
        return .{
            .allocator = allocator,
            .srcs = srcs,
            .stdlib = StdLib.source(),
            .modules = std.StringHashMap(Module).init(allocator),
            .building = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        var it = self.modules.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.modules.deinit();

        var bit = self.building.keyIterator();
        while (bit.next()) |key| self.allocator.free(key.*);
        self.building.deinit();
    }

    // build compiles the package at `path` and returns its Module. Source files
    // come from the Builder's `srcs`, modules are marshalled into `wo`, and `ro`
    // is the read handle for the same store (used to resolve imported symbols).
    // When the compilation fails (diagnostics are produced), `diags` is
    // populated with the error details and error.CompileFailed is returned.
    pub fn build(self: *Self, io: std.Io, ro: stores.RO, wo: stores.WO, path: []const u8, diags: *Diagnostics) !Module {
        return self.buildPath(io, ro, wo, path, diags);
    }

    // moduleImporter returns the single ModuleImporter callback, which looks
    // package paths up in the Builder's cached modules.
    fn moduleImporter(self: *Self) ModuleImporter {
        return .{ .data = @ptrCast(self), .func = dirImportFn };
    }

    // loadFileSlice resolves `path` to its source files by trying each of the
    // Builder's sources in order, then the standard library last.
    fn loadFileSlice(self: *Self, io: std.Io, path: []const u8) !FileSlice {
        for (self.srcs) |src| {
            if (src.import(io, self.allocator, path)) |fs| {
                return fs;
            } else |_| {}
        }
        if (self.stdlib.import(io, self.allocator, path)) |fs| {
            return fs;
        } else |_| {}
        return error.NotFound;
    }

    // buildPath builds (or returns the cached) Module for `path`, recursively
    // building any imported packages first. Paths currently being built are
    // tracked in `building` so import cycles fail instead of recursing forever.
    // Diagnostic details of a failed compilation are written to `diags`.
    fn buildPath(self: *Self, io: std.Io, ro: stores.RO, wo: stores.WO, path: []const u8, diags: *Diagnostics) !Module {
        if (self.modules.get(path)) |mod| {
            return mod;
        }
        if (self.building.contains(path)) {
            return error.ImportCycle;
        }

        const file_slice = try self.loadFileSlice(io, path);
        defer freeFileSlice(self.allocator, file_slice);

        // Mark this path as in-progress before recursing into imports.
        const key = try self.allocator.dupe(u8, path);
        self.building.put(key, {}) catch |err| {
            self.allocator.free(key);
            return err;
        };

        var comp = Compiler.init(self.allocator, preamble, self.moduleImporter());
        defer comp.deinit();

        // Recursively build every imported package before compiling so that
        // imports resolve purely as lookups during compilation. A failing
        // import propagates its diagnostics straight up via `diags`.
        const imports = try comp.scanImports(self.allocator, file_slice);
        defer freeImportSlice(self.allocator, imports);
        for (imports) |dep| {
            _ = try self.buildPath(io, ro, wo, dep, diags);
        }

        const mod = try comp.compile(io, wo, ro, file_slice, diags);
        if (diags.count() > 0) return error.CompileFailed;

        // Transfer the owned key from the in-progress set to the module cache.
        _ = self.building.remove(path);
        self.modules.put(key, mod) catch |err| {
            self.allocator.free(key);
            return err;
        };
        return mod;
    }
};

// dirImportFn is the ModuleImporter callback for a Builder: it looks the
// package path up among the Builder's already-compiled modules.
fn dirImportFn(data: *anyopaque, io: std.Io, wo: stores.WO, pkgpath: []const u8) anyerror!Module {
    _ = io;
    _ = wo;
    const b: *Builder = @ptrCast(@alignCast(data));
    return b.modules.get(pkgpath) orelse error.NotFound;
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

// decodeEntries reconstructs full Keys from their delta-encoded wire form, so
// each Entry carries its complete path. Paths are allocated from `alloc`.
fn decodeEntries(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, mentries: []const wantfs.MEntry) ![]wantfs.Entry {
    const out = try alloc.alloc(wantfs.Entry, mentries.len);
    errdefer {
        var done: usize = 0;
        while (done < mentries.len and out[done].key.path.len > 0) : (done += 1) {
            alloc.free(out[done].key.path);
        }
        alloc.free(out);
    }

    var prev_path: []const u8 = "";
    var prev_end_at: u64 = 0;
    for (mentries, 0..) |m, i| {
        // The wire form stores the path as a delta-encoded suffix; load it
        // back out of the store before reconstructing the full path.
        const append = try zmyc.unmarshal([]u8, alloc, io, ro, m.key.append);
        defer alloc.free(append);

        const keep = prev_path.len - @as(usize, @intCast(m.key.backup));
        const path = try alloc.alloc(u8, keep + append.len);
        if (keep > 0) @memcpy(path[0..keep], prev_path[0..keep]);
        if (append.len > 0) @memcpy(path[keep..], append);

        const end_at: u64 = if (m.key.end_at_delta == wantfs.END_AT_RESET)
            0
        else
            prev_end_at + @as(u64, m.key.end_at_delta);

        out[i] = .{ .key = .{ .path = path, .end_at = end_at }, .value = m.value };
        prev_path = path;
        prev_end_at = end_at;
    }
    return out;
}

fn freeEntries(alloc: std.mem.Allocator, entries: []const wantfs.Entry) void {
    for (entries) |entry| alloc.free(entry.key.path);
    alloc.free(entries);
}
