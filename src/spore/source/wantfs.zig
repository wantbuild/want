//! WantFSSource produces FileSlices from a wantfs.Segment. It is created per
//! build; io and allocation are passed through the callback args.
const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs");

const session = @import("../session.zig");
const Source = session.Source;
const FileSlice = session.FileSlice;
const File = session.File;

const Self = @This();

ro: stores.RO,
segment: wantfs.Segment,

pub fn init(ro: stores.RO, segment: wantfs.Segment) Self {
    return .{ .ro = ro, .segment = segment };
}

// source erases the importer into a Source callback bound to this
// instance.
pub fn source(self: *Self) Source {
    return .{
        .data = @ptrCast(self),
        .func = wantfsImportFn,
        .is_file = wantfsIsFileFn,
        .read_file = wantfsReadFileFn,
        .read_dir = wantfsReadDirFn,
    };
}

// load materializes the FileSlice for `path` out of the Segment.
fn load(self: *Self, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !FileSlice {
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
fn isFile(self: *Self, io: std.Io, alloc: std.mem.Allocator, path: []const u8) !bool {
    const entries = try decodeEntries(alloc, io, self.ro, self.segment);
    defer freeEntries(alloc, entries);

    if (try isDir(entries, path)) return false;
    if (!std.mem.endsWith(u8, path, ".sp")) return error.ImportNotFound;
    return true;
}

fn wantfsImportFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice {
    const wf: *Self = @ptrCast(@alignCast(data));
    return wf.load(io, alloc, path);
}

fn wantfsIsFileFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!bool {
    const wf: *Self = @ptrCast(@alignCast(data));
    return wf.isFile(io, alloc, path);
}

// readFileAny returns the raw bytes of any file at `path` (not just `.sp`
// sources), for `#embedFile`. A directory or absent path is ImportNotFound.
fn readFileAny(self: *Self, io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const entries = try decodeEntries(alloc, io, self.ro, self.segment);
    defer freeEntries(alloc, entries);
    if (try isDir(entries, path)) return error.ImportNotFound;
    return readFile(alloc, io, self.ro, entries, path);
}

fn wantfsReadFileFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror![]u8 {
    const wf: *Self = @ptrCast(@alignCast(data));
    return wf.readFileAny(io, alloc, path);
}

// readDirAny returns every regular file under the directory at `dir`,
// recursively, named by its path relative to `dir` and sorted by path, for
// `#embedFiles`. A path that is not a directory is ImportNotFound.
fn readDirAny(self: *Self, io: std.Io, alloc: std.mem.Allocator, dir: []const u8) !FileSlice {
    const entries = try decodeEntries(alloc, io, self.ro, self.segment);
    defer freeEntries(alloc, entries);
    const is_dir = isDir(entries, dir) catch return error.ImportNotFound;
    if (!is_dir) return error.ImportNotFound;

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

    for (entries) |entry| {
        // Only the info entry names a path once; extents repeat it.
        if (entry.key.end_at != 0) continue;
        const mode = switch (entry.value) {
            .info => |info| info.mode,
            .extent => continue,
        };
        // Regular files only: directories, symlinks and devices have no
        // contents to embed.
        if ((mode & 0o170000) != 0o100000) continue;
        const p = entry.key.path;
        if (!std.mem.startsWith(u8, p, prefix)) continue;
        const rest = p[prefix.len..];
        if (rest.len == 0) continue;
        const contents = try readFile(alloc, io, self.ro, entries, p);
        errdefer alloc.free(contents);
        const name = try alloc.dupe(u8, rest);
        errdefer alloc.free(name);
        try files.append(alloc, .{ .name = name, .contents = contents });
    }

    std.mem.sort(File, files.items, {}, lessThanFile);
    return files.toOwnedSlice(alloc);
}

fn wantfsReadDirFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice {
    const wf: *Self = @ptrCast(@alignCast(data));
    return wf.readDirAny(io, alloc, path);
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
                const n = try ro.get(io, ext.ref, out[off .. off + ext.len]);
                if (n != ext.len) return error.InvalidLoadSize;
                off += ext.len;
            },
            .info => {},
        }
    }
    return out;
}

fn lessThanFile(_: void, a: File, b: File) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

// basename returns the final path element of `path`, dropping any leading
// directory components.
fn basename(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| {
        return path[i + 1 ..];
    }
    return path;
}
