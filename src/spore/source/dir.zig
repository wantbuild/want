//! DirSource produces FileSlices from a host directory tree: a path naming a
//! directory resolves to its immediate `.sp` children (a spore package), and a
//! path naming a `.sp` file resolves to that one file. Paths are relative to
//! the source's directory; "" is its root. Non-`.sp` entries are invisible, so
//! a directory may mix spore sources with anything else. The directory handle
//! is borrowed: the caller keeps it open for as long as the source is used.
const std = @import("std");
const session = @import("../session.zig");
const Source = session.Source;
const FileSlice = session.FileSlice;
const File = session.File;

const DirSource = @This();

dir: std.Io.Dir,
filter: *const fn ([]const u8) bool,

pub fn init(dir: std.Io.Dir, filter: ?*const fn ([]const u8) bool) DirSource {
    return .{
        .dir = dir,
        .filter = filter orelse nullFilter,
    };
}

fn nullFilter(_: []const u8) bool {
    return true;
}

// source erases the importer into a Source callback bound to this
// instance.
pub fn source(self: *DirSource) Source {
    return .{
        .data = @ptrCast(self),
        .func = dirImportFn,
        .is_file = dirIsFileFn,
        .read_file = dirReadFileFn,
        .read_dir = dirReadDirFn,
    };
}

// load materializes the FileSlice for `path`: a directory's immediate
// `.sp` files, or one `.sp` file.
fn load(self: *DirSource, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !FileSlice {
    if (!self.filter(path)) return error.ImportNotFound;
    if (try self.isDir(io, path)) return self.collectDir(io, alloc, path);

    // Only regular spore source files are imported.
    if (!std.mem.endsWith(u8, path, ".sp")) return error.ImportNotFound;

    const contents = self.dir.readFileAlloc(io, path, alloc, .unlimited) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir => return error.ImportNotFound,
        else => return err,
    };
    errdefer alloc.free(contents);

    const name = try alloc.dupe(u8, basename(path));
    errdefer alloc.free(name);
    const out = try alloc.alloc(File, 1);
    errdefer alloc.free(out);
    out[0] = .{ .name = name, .contents = contents };
    return out;
}

fn collectDir(self: *DirSource, io: std.Io, a: std.mem.Allocator, path: []const u8) !FileSlice {
    // The root is always collected; the filter only applies to packages
    // below it (e.g. the config source skips its secret/ directory).
    if (path.len != 0 and !self.filter(path)) return &.{};
    return self.collectSpFiles(io, a, path);
}

// isDir reports whether `path` names a directory of this source. "" is
// the root; an absent path or a non-directory is not a directory.
fn isDir(self: *DirSource, io: std.Io, path: []const u8) !bool {
    if (path.len == 0) return true;
    const st = self.dir.statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

// isFile reports whether `path` names a single spore source file.
fn isFile(self: *DirSource, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !bool {
    _ = alloc;
    if (path.len == 0) return false;
    if (!std.mem.endsWith(u8, path, ".sp")) return error.ImportNotFound;
    const st = self.dir.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.ImportNotFound,
        else => return err,
    };
    return st.kind == .file;
}

// readFile returns the raw bytes of any regular file at `path` (not just
// `.sp` sources), for `#embedFile`. Directories and absent paths are
// ImportNotFound.
fn readFile(self: *DirSource, io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0) return error.ImportNotFound;
    if (!self.filter(path)) return error.ImportNotFound;
    return self.dir.readFileAlloc(io, path, alloc, .unlimited) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir => return error.ImportNotFound,
        else => return err,
    };
}

fn dirImportFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice {
    const ds: *DirSource = @ptrCast(@alignCast(data));
    return ds.load(io, alloc, path);
}

fn dirIsFileFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!bool {
    const ds: *DirSource = @ptrCast(@alignCast(data));
    return ds.isFile(io, alloc, path);
}

fn dirReadFileFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror![]u8 {
    const ds: *DirSource = @ptrCast(@alignCast(data));
    return ds.readFile(io, alloc, path);
}

// readDir returns every regular file under the directory at `dir`,
// recursively, named by its path relative to `dir` and sorted by path, for
// `#embedFiles`. A non-directory or absent path is ImportNotFound. The filter
// applies to each file's root-relative path, so a filtered-out subtree is
// invisible here too.
fn readDir(self: *DirSource, io: std.Io, alloc: std.mem.Allocator, dir: []const u8) !FileSlice {
    if (!try self.isDir(io, dir)) return error.ImportNotFound;
    if (dir.len != 0 and !self.filter(dir)) return error.ImportNotFound;

    var files: std.ArrayList(File) = .empty;
    errdefer {
        for (files.items) |file| {
            alloc.free(file.name);
            alloc.free(file.contents);
        }
        files.deinit(alloc);
    }

    const root = if (dir.len == 0) self.dir else self.dir.openDir(io, dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.ImportNotFound,
        else => return err,
    };
    defer if (dir.len != 0) root.close(io);

    var walker = try root.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        // The filter is defined over paths relative to the source root, so a
        // walked path is rejoined with the embedded directory first.
        const full = if (dir.len == 0)
            try alloc.dupe(u8, entry.path)
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, entry.path });
        defer alloc.free(full);
        if (!self.filter(full)) continue;
        const contents = entry.dir.readFileAlloc(io, entry.basename, alloc, .unlimited) catch continue;
        errdefer alloc.free(contents);
        const name = try alloc.dupe(u8, entry.path);
        errdefer alloc.free(name);
        try files.append(alloc, .{ .name = name, .contents = contents });
    }

    std.mem.sort(File, files.items, {}, lessThanFile);
    return files.toOwnedSlice(alloc);
}

fn dirReadDirFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice {
    const ds: *DirSource = @ptrCast(@alignCast(data));
    return ds.readDir(io, alloc, path);
}

// basename returns the final path element of `path`, dropping any leading
// directory components.
fn basename(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| {
        return path[i + 1 ..];
    }
    return path;
}

// collectSpFiles reads the immediate `.sp` files of the directory at `path`
// ("" is the source root), sorted by name (the compiler requires it).
// Symlinks are followed; any entry that does not resolve to a regular file is
// skipped.
fn collectSpFiles(self: @This(), io: std.Io, alloc: std.mem.Allocator, path: []const u8) !FileSlice {
    var names: std.ArrayList([]const u8) = .empty;
    // Names transfer into the FileSlice as they are consumed, so a failure
    // midway frees each name exactly once: the tail stays with `names`, the
    // consumed head with `files`.
    var transferred: usize = 0;
    defer {
        for (names.items[transferred..]) |name| alloc.free(name);
        names.deinit(alloc);
    }
    const dir = if (path.len == 0) self.dir else try self.dir.openDir(io, path, .{ .iterate = true });
    defer if (path.len != 0) dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".sp")) continue;
        if (entry.kind == .directory) continue;
        const st = dir.statFile(io, entry.name, .{}) catch continue;
        if (st.kind != .file) continue;
        try names.append(alloc, try alloc.dupe(u8, entry.name));
    }

    var files: std.ArrayList(File) = .empty;
    errdefer {
        for (files.items) |file| {
            alloc.free(file.name);
            alloc.free(file.contents);
        }
        files.deinit(alloc);
    }
    for (names.items) |name| {
        const contents = try dir.readFileAlloc(io, name, alloc, .unlimited);
        errdefer alloc.free(contents);
        try files.append(alloc, .{ .name = name, .contents = contents });
        transferred += 1;
    }
    std.mem.sort(File, files.items, {}, lessThanFile);
    return files.toOwnedSlice(alloc);
}

fn lessThanFile(_: void, a: File, b: File) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}
