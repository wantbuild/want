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

// importStream imports a single regular file into the store and returns
// a Root referencing it, reading from `reader`. The first entry is an Info
// entry with an empty path. The stream is read in chunks of at most
// MAX_BLOB_SIZE bytes, each posted as an extent, until end of stream. This
// avoids materializing the whole file in memory or writing it out to disk
// before it is imported.
pub fn importStream(io: std.Io, dst: stores.WO, reader: *std.Io.Reader) !Root {
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(std.heap.page_allocator);

    // Info entry for the file path.
    try entries.append(std.heap.page_allocator, .{
        .key = .{ .path = "", .end_at = 0 },
        .value = .{ .info = .{ .mode = 0o100644 } },
    });

    // Read the stream and post as one or more extents.
    var byte_count: u64 = 0;
    var end_at: u64 = 0;
    var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
    while (true) {
        const n = try reader.readSliceShort(&buf);
        if (n == 0) break;
        const cid = try dst.post(io, buf[0..n]);
        end_at += n;
        byte_count += n;
        try entries.append(std.heap.page_allocator, .{
            .key = .{ .path = "", .end_at = end_at },
            .value = .{ .extent = .{ .ref = .{ .cid = cid }, .len = @intCast(n) } },
        });
    }
    return try wantfs.rootFromEntries(io, dst, &entries, byte_count);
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
// host directory `dir`. Directories, regular files, and symlinks are created
// with the modes recorded in their Info entries; other special file types are
// skipped. A symlink is represented as a regular file whose contents are the
// link-target path and whose mode has the symlink type bits set (0o120000).
pub fn materialize(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, root: Root, dir: std.Io.Dir) !void {
    var it = try Iter.init(io, alloc, ro, root, .{});
    defer it.deinit();

    var cur_file: ?std.Io.File = null;
    defer if (cur_file) |*f| f.close(io);
    var cur_end_at: u64 = 0;

    var cur_link_path: ?[]const u8 = null;
    defer if (cur_link_path) |p| alloc.free(p);
    var cur_link_target: std.ArrayList(u8) = .empty;
    defer cur_link_target.deinit(alloc);

    while (try it.next(io)) |entry| {
        switch (entry.value) {
            .info => |info| {
                if (cur_file) |*f| {
                    f.close(io);
                    cur_file = null;
                }
                if (cur_link_path) |p| {
                    try dir.symLink(io, cur_link_target.items, p, .{});
                    alloc.free(p);
                    cur_link_path = null;
                    cur_link_target.clearRetainingCapacity();
                }
                const path = entry.key.path;
                if (path.len == 0) continue; // the root itself is implicit.
                // Directories are explicit dir entries (0o040000) or
                // tar-style entries whose name ends in '/' (an archive may
                // carry permission-only modes without file-type bits).
                const type_bits = info.mode & 0o170000;
                if (type_bits == 0o040000 or (type_bits == 0 and std.mem.endsWith(u8, path, "/"))) {
                    try dir.createDirPath(io, path);
                    continue;
                }
                if (type_bits == 0o120000) {
                    cur_link_path = try alloc.dupe(u8, path);
                    cur_end_at = 0;
                    continue;
                }
                // Everything else is a regular file. Modes from tar archives
                // carry only permission bits, and an archive may omit dir
                // entries entirely, so parents are created on demand.
                if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
                cur_file = try dir.createFile(io, path, .{
                    .permissions = .fromMode(info.mode & 0o7777),
                });
                cur_end_at = 0;
            },
            .extent => |ext| {
                if (entry.key.end_at != cur_end_at + ext.len) return error.InvalidExtentEndAt;
                var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
                const got = try ro.get(io, ext.ref.cid, buf[0..ext.len]);
                if (got != ext.len) return error.InvalidLoadSize;
                if (cur_file) |*f| {
                    try f.writeStreamingAll(io, buf[0..got]);
                } else if (cur_link_path != null) {
                    try cur_link_target.appendSlice(alloc, buf[0..got]);
                } else {
                    return error.MaterializeExtentWithoutFile;
                }
                cur_end_at = entry.key.end_at;
            },
        }
    }
    if (cur_link_path) |p| {
        try dir.symLink(io, cur_link_target.items, p, .{});
        alloc.free(p);
        cur_link_path = null;
    }
}

// importDir walks the host directory `dir` and imports it into the store,
// returning a Root referencing the resulting tree. Paths are added in strictly
// increasing byte order via a sorted depth-first walk. Symlinks are stored as
// regular files whose contents are the link-target path and whose mode has the
// symlink type bits set (0o120000).
pub fn importDir(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, dir: std.Io.Dir) !Root {
    var writer = Writer.init(alloc, wo);
    defer writer.deinit();

    // Collect every entry (full path, kind, mode) with a recursive walk, then
    // emit in byte-sorted order. A depth-first walk cannot be reused directly:
    // it emits a directory's descendants immediately after the directory, which
    // is not byte order when one sibling name is a prefix of another (e.g.
    // "bash" vs "bash-completion", since "-" < "/"), while the wire format
    // requires strictly increasing byte order.
    var entries = std.ArrayList(PathEntry).empty;
    defer entries.deinit(alloc);
    try collectPathEntries(io, alloc, dir, "", &entries);

    std.mem.sort(PathEntry, entries.items, {}, lessPathEntry);

    for (entries.items) |e| {
        defer alloc.free(e.path);
        switch (e.kind) {
            .directory => {
                try writer.startFile(io, e.path, 0o040000 | (e.mode & 0o7777));
            },
            .file => {
                try writer.startFile(io, e.path, 0o100000 | (e.mode & 0o7777));
                var f = try dir.openFile(io, e.path, .{});
                defer f.close(io);
                const buf = try std.heap.page_allocator.alloc(u8, stores.MAX_BLOB_SIZE);
                defer std.heap.page_allocator.free(buf);
                var offset: u64 = 0;
                while (true) {
                    const n = try f.readPositionalAll(io, buf, offset);
                    if (n == 0) break;
                    try writer.appendData(io, buf[0..n]);
                    offset += n;
                }
            },
            .sym_link => {
                try writer.startFile(io, e.path, 0o120000 | (e.mode & 0o7777));
                var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const n = try dir.readLink(io, e.path, &buf);
                try writer.appendData(io, buf[0..n]);
            },
            else => {},
        }
    }

    return try writer.flush(io);
}

const PathEntry = struct {
    path: []const u8,
    kind: std.Io.File.Kind,
    mode: std.posix.mode_t,
};

fn lessPathEntry(_: void, a: PathEntry, b: PathEntry) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn collectPathEntries(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, prefix: []const u8, out: *std.ArrayList(PathEntry)) !void {
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(alloc);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const name = try alloc.dupe(u8, entry.name);
        errdefer alloc.free(name);
        try names.append(alloc, name);
    }

    for (names.items) |name| {
        defer alloc.free(name);
        const path = try std.fs.path.join(alloc, &.{ prefix, name });
        errdefer alloc.free(path);

        const st = try dir.statFile(io, name, .{ .follow_symlinks = false });
        switch (st.kind) {
            .directory => {
                try out.append(alloc, .{ .path = path, .kind = st.kind, .mode = st.permissions.toMode() });
                var sub_dir = try dir.openDir(io, name, .{ .iterate = true });
                defer sub_dir.close(io);
                try collectPathEntries(io, alloc, sub_dir, path, out);
            },
            .file, .sym_link => {
                try out.append(alloc, .{ .path = path, .kind = st.kind, .mode = st.permissions.toMode() });
            },
            else => alloc.free(path),
        }
    }
}
