const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs.zig");

const Entry = wantfs.Entry;
const Root = wantfs.Root;

/// Writer accumulates a filesystem tree as a sequence of entries and produces
/// a Root on flush. Files are added one at a time via `startFile` (which posts
/// the file's info entry) followed by zero or more `appendData` calls (which
/// post extents referencing the file's content). File content is posted to the
/// store as it is appended, so only entry metadata is buffered in memory.
allocator: std.mem.Allocator,
io: std.Io,
dst: stores.WO,
entries: std.ArrayList(Entry) = .empty,
paths: std.ArrayList([]const u8) = .empty,
byte_count: u64 = 0,

const FileGroup = struct {
    start: usize,
    len: usize,
};

pub fn init(allocator: std.mem.Allocator, io: std.Io, dst: stores.WO) @This() {
    return .{ .allocator = allocator, .io = io, .dst = dst };
}

pub fn deinit(self: *@This()) void {
    for (self.paths.items) |p| self.allocator.free(p);
    self.paths.deinit(self.allocator);
    self.entries.deinit(self.allocator);
    self.* = undefined;
}

/// putFile appends a regular file at `path`, posting `data` as extents.
pub fn putFile(self: *@This(), path: []const u8, mode: u32, data: []const u8) !void {
    try self.startFile(path, mode);
    try self.appendData(data);
}

/// startFile begins a new file at `path`, posting its info entry. The path
/// is duplicated and owned by the Writer until deinit or flush.
///
/// Paths may be added in any order: flush groups each file's entries and
/// sorts them by path, so the wire format's delta encoding (which requires
/// strictly increasing paths) always sees a sorted stream. Each path must
/// still be unique; a duplicate is reported at flush.
pub fn startFile(self: *@This(), path: []const u8, mode: u32) !void {
    const owned = try self.allocator.dupe(u8, path);
    errdefer self.allocator.free(owned);
    self.paths.append(self.allocator, owned) catch |err| {
        self.allocator.free(owned);
        return err;
    };
    try self.entries.append(self.allocator, .{
        .key = .{ .path = owned, .end_at = 0 },
        .value = .{ .info = .{ .mode = mode } },
    });
}

/// appendData posts `data` as one or more extents of the most recent file.
pub fn appendData(self: *@This(), data: []const u8) !void {
    if (data.len == 0) return;
    if (self.entries.items.len == 0) return error.AppendWithoutFile;
    const idx = self.entries.items.len - 1;
    const path = self.entries.items[idx].key.path;
    var end_at = self.entries.items[idx].key.end_at;
    var offset: usize = 0;
    while (offset < data.len) {
        const n = @min(data.len - offset, stores.MAX_BLOB_SIZE);
        const cid = try self.dst.post(self.io, data[offset .. offset + n]);
        end_at += n;
        self.byte_count += n;
        try self.entries.append(self.allocator, .{
            .key = .{ .path = path, .end_at = end_at },
            .value = .{ .extent = .{ .ref = .{ .cid = cid }, .len = @intCast(n) } },
        });
        offset += n;
    }
}

/// flush produces a Root referencing the buffered entries. The entries are
/// grouped into per-file records (each file's info entry plus its extents)
/// and sorted by path before encoding, so the wire format sees strictly
/// increasing paths regardless of the order paths were added in.
pub fn flush(self: *@This()) !Root {
    var sorted = try self.sortedEntries();
    defer sorted.deinit(self.allocator);
    return try wantfs.rootFromEntries(self.io, self.dst, &sorted, self.byte_count);
}

// sortedEntries groups the buffered entries into per-file records (an info
// entry followed by its extents, which repeat the file's path with
// increasing end_at), sorts the groups by path, and flattens them back into
// an entry list. A duplicate path is rejected: the delta encoding cannot
// represent two entries with the same path.
fn sortedEntries(self: *@This()) !std.ArrayList(Entry) {
    var groups = std.ArrayList(FileGroup).empty;
    defer groups.deinit(self.allocator);
    var i: usize = 0;
    while (i < self.entries.items.len) {
        const start = i;
        i += 1;
        while (i < self.entries.items.len and self.entries.items[i].key.end_at != 0) i += 1;
        try groups.append(self.allocator, .{ .start = start, .len = i - start });
    }
    const Ctx = struct {
        entries: []const Entry,
        fn less(ctx: @This(), a: FileGroup, b: FileGroup) bool {
            return std.mem.order(u8, ctx.entries[a.start].key.path, ctx.entries[b.start].key.path) == .lt;
        }
    };
    std.mem.sort(FileGroup, groups.items, Ctx{ .entries = self.entries.items }, Ctx.less);

    var sorted: std.ArrayList(Entry) = .empty;
    errdefer sorted.deinit(self.allocator);
    for (groups.items, 0..) |g, k| {
        if (k > 0 and std.mem.eql(u8, self.entries.items[groups.items[k - 1].start].key.path, self.entries.items[g.start].key.path)) {
            return error.DuplicatePath;
        }
        try sorted.appendSlice(self.allocator, self.entries.items[g.start .. g.start + g.len]);
    }
    return sorted;
}
