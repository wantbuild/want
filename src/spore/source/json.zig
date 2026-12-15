//! JSONSource produces FileSlices from a JSON object whose keys are package
//! paths and whose values are the corresponding file contents. It is backed by
//! the raw `data` JSON text and, like WantFSSource, only depends on the io and
//! allocator passed through the callback.
const std = @import("std");
const session = @import("../session.zig");
const Source = session.Source;
const FileSlice = session.FileSlice;
const File = session.File;

const JSONSource = @This();

data: []const u8,

pub fn init(data: []const u8) JSONSource {
    return .{ .data = data };
}

// source erases the importer into a Source callback bound to this
// instance.
pub fn source(self: *const JSONSource) Source {
    return .{
        .data = @ptrCast(@constCast(self)),
        .func = jsonImportFn,
        .is_file = jsonIsFileFn,
        .read_file = jsonReadFileFn,
        .read_dir = jsonReadDirFn,
    };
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

fn jsonImportFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice {
    const j: *const JSONSource = @ptrCast(@alignCast(data));
    return j.load(io, alloc, path);
}

fn jsonIsFileFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!bool {
    const j: *const JSONSource = @ptrCast(@alignCast(data));
    return j.isFile(io, alloc, path);
}

// readFile returns the raw bytes of any string-valued key at `path` (not just
// `.sp` sources), for `#embedFile`. Non-string and absent keys are
// ImportNotFound.
fn readFile(self: *const JSONSource, io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    _ = io;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, self.data, .{});
    defer parsed.deinit();
    const entries = switch (parsed.value) {
        .object => |obj| obj,
        else => return error.NotJSONObject,
    };
    const v = entries.get(path) orelse return error.ImportNotFound;
    switch (v) {
        .string => |str| return alloc.dupe(u8, str),
        // Binary files are stored as {"base64": "..."} because JSON strings
        // cannot carry arbitrary bytes. Decode it so #embedFile sees the raw
        // file bytes.
        .object => |obj| {
            const b64_val = obj.get("base64") orelse return error.ImportNotFound;
            if (b64_val != .string) return error.ImportNotFound;
            const b64 = b64_val.string;
            const size = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidEmbedFile;
            const out = try alloc.alloc(u8, size);
            errdefer alloc.free(out);
            std.base64.standard.Decoder.decode(out, b64) catch return error.InvalidEmbedFile;
            return out;
        },
        // Legacy/alternate encoding: an array of byte values.
        .array => |arr| {
            const out = try alloc.alloc(u8, arr.items.len);
            errdefer alloc.free(out);
            for (arr.items, 0..) |item, i| {
                const n = switch (item) {
                    .integer => |x| x,
                    else => return error.InvalidEmbedFile,
                };
                if (n < 0 or n > 255) return error.InvalidEmbedFile;
                out[i] = @intCast(n);
            }
            return out;
        },
        else => return error.ImportNotFound,
    }
}

fn jsonReadFileFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror![]u8 {
    const j: *const JSONSource = @ptrCast(@alignCast(data));
    return j.readFile(io, alloc, path);
}

// readDir returns every string-valued key under `dir` (at any depth), named
// by its path relative to `dir`, for `#embedFiles`. A `dir` of "" is the whole
// object. A directory with no keys beneath it is ImportNotFound: the JSON
// object has no directories of its own, so an empty result means the path
// names nothing.
fn readDir(self: *const JSONSource, io: std.Io, alloc: std.mem.Allocator, dir: []const u8) !FileSlice {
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

    const prefix = if (dir.len == 0) "" else try std.fmt.allocPrint(alloc, "{s}/", .{dir});
    defer if (dir.len != 0) alloc.free(prefix);

    var it = entries.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (kv.value_ptr.* != .string) continue;
        if (!std.mem.startsWith(u8, key, prefix)) continue;
        const rest = key[prefix.len..];
        if (rest.len == 0) continue;
        const name = try alloc.dupe(u8, rest);
        errdefer alloc.free(name);
        try files.append(alloc, .{ .name = name, .contents = try alloc.dupe(u8, kv.value_ptr.string) });
    }
    if (files.items.len == 0) return error.ImportNotFound;
    std.mem.sort(File, files.items, {}, lessThanFile);
    return files.toOwnedSlice(alloc);
}

fn jsonReadDirFn(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!FileSlice {
    const j: *const JSONSource = @ptrCast(@alignCast(data));
    return j.readDir(io, alloc, path);
}

// basename returns the final path element of `path`, dropping any leading
// directory components.
fn basename(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| {
        return path[i + 1 ..];
    }
    return path;
}

fn lessThanFile(_: void, a: File, b: File) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}
