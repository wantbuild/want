const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs.zig");

const Entry = wantfs.Entry;
const Extent = wantfs.Extent;
const Root = wantfs.Root;
const Writer = wantfs.Writer;
const Iter = wantfs.Iter;

// importPath opens the regular file at the absolute path `p` on the host
// filesystem and imports it into the store, returning a Root referencing it.
pub fn importPath(io: std.Io, dst: stores.WO, p: wantfs.Path) !Root {
    var f = try std.Io.Dir.openFileAbsolute(io, p, .{});
    defer f.close(io);
    return try importFile(io, dst, f);
}

// importFile imports a single regular host file into the store and returns
// a Root referencing it. The first entry is an Info entry with an empty
// path. The file contents are split into extents of at most
// MAX_BLOB_SIZE bytes each.
pub fn importFile(io: std.Io, dst: stores.WO, f: std.Io.File) !Root {
    const stat = try f.stat(io);
    const total_size = stat.size;

    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(std.heap.page_allocator);

    // Info entry for the file path.
    try entries.append(std.heap.page_allocator, .{
        .key = .{ .path = "", .end_at = 0 },
        .value = .{ .info = .{ .mode = stat.permissions.toMode() } },
    });

    // Read the file contents and post as one or more extents.
    var offset: u64 = 0;
    var end_at: u64 = 0;
    var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
    while (offset < total_size) {
        const chunk_size = @min(@as(usize, stores.MAX_BLOB_SIZE), @as(usize, @intCast(total_size - offset)));
        const n = try std.Io.File.readPositionalAll(f, io, buf[0..chunk_size], offset);
        if (n != chunk_size) return error.UnexpectedEof;
        const cid = try dst.post(io, buf[0..n]);
        end_at += n;
        try entries.append(std.heap.page_allocator, .{
            .key = .{ .path = "", .end_at = end_at },
            .value = .{ .extent = .{ .ref = .{ .cid = cid }, .len = @intCast(n) } },
        });
        offset += n;
    }

    return try wantfs.rootFromEntries(io, dst, &entries, total_size);
}

// materialize reconstructs the filesystem tree described by `root` into the
// host directory `dir`. Directories and regular files are created with the
// modes recorded in their Info entries; symlinks and other special file types
// are skipped (wantfs does not represent link targets).
pub fn materialize(io: std.Io, ro: stores.RO, root: Root, dir: std.Io.Dir) !void {
    const alloc = std.heap.page_allocator;
    var it = try Iter.init(alloc, io, ro, root);
    defer it.deinit();

    var cur_file: ?std.Io.File = null;
    defer if (cur_file) |*f| f.close(io);
    var cur_end_at: u64 = 0;

    while (try it.next()) |entry| {
        switch (entry.value) {
            .info => |info| {
                if (cur_file) |*f| {
                    f.close(io);
                    cur_file = null;
                }
                const path = entry.key.path;
                if (path.len == 0) continue; // the root itself is implicit.
                switch (info.mode & 0o170000) {
                    0o040000 => try dir.createDirPath(io, path),
                    0o100000 => {
                        cur_file = try dir.createFile(io, path, .{
                            .permissions = .fromMode(info.mode & 0o7777),
                        });
                        cur_end_at = 0;
                    },
                    else => {}, // symlinks and other special files are skipped.
                }
            },
            .extent => |ext| {
                if (cur_file) |*f| {
                    if (entry.key.end_at != cur_end_at + ext.len) return error.InvalidExtentEndAt;
                    var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
                    const got = try ro.get(io, ext.ref.cid, buf[0..ext.len]);
                    if (got != ext.len) return error.InvalidLoadSize;
                    try f.writeStreamingAll(io, buf[0..got]);
                    cur_end_at = entry.key.end_at;
                } else {
                    return error.MaterializeExtentWithoutFile;
                }
            },
        }
    }
}

// importDir walks the host directory `dir` and imports it into the store,
// returning a Root referencing the resulting tree. Paths are added in strictly
// increasing byte order via a sorted depth-first walk. Symlinks are skipped.
pub fn importDir(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, dir: std.Io.Dir) !Root {
    var writer = Writer.init(alloc, io, wo);
    defer writer.deinit();
    try importDirInto(io, alloc, &writer, dir, "");
    return try writer.flush();
}

fn importDirInto(io: std.Io, alloc: std.mem.Allocator, writer: *Writer, dir: std.Io.Dir, prefix: []const u8) !void {
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(alloc);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .sym_link) continue;
        const name = try alloc.dupe(u8, entry.name);
        errdefer alloc.free(name);
        try names.append(alloc, name);
    }

    std.mem.sort([]const u8, names.items, {}, lessThanPath);

    for (names.items) |name| {
        defer alloc.free(name);
        const sub_path = try std.fs.path.join(alloc, &.{ prefix, name });
        defer alloc.free(sub_path);

        const st = try dir.statFile(io, name, .{});
        switch (st.kind) {
            .directory => {
                try writer.startFile(sub_path, 0o040000 | (st.permissions.toMode() & 0o7777));
                var sub_dir = try dir.openDir(io, name, .{ .iterate = true });
                defer sub_dir.close(io);
                try importDirInto(io, alloc, writer, sub_dir, sub_path);
            },
            .file => {
                try writer.startFile(sub_path, 0o100000 | (st.permissions.toMode() & 0o7777));
                var f = try dir.openFile(io, name, .{});
                defer f.close(io);
                var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
                var offset: u64 = 0;
                while (true) {
                    const n = try f.readPositionalAll(io, &buf, offset);
                    if (n == 0) break;
                    try writer.appendData(buf[0..n]);
                    offset += n;
                }
            },
            else => {},
        }
    }
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}