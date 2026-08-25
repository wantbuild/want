const std = @import("std");
const stores = @import("stores");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs.zig");

const MEntry = wantfs.MEntry;
const Entry = wantfs.Entry;
const Value = wantfs.Value;
const Root = wantfs.Root;
const END_AT_RESET = wantfs.END_AT_RESET;

/// Iter is a stateful iterator over the entries of a wantfs.Root. It lazily
/// unmarshals the delta-encoded wire entries from the store and reconstructs
/// the full path and cumulative end_at for each entry, yielding one decoded
/// Entry at a time via `next`. The iterator owns the slice of marshalled
/// MEntries and frees it on deinit; each Entry's path is owned by the caller
/// until the subsequent `next` call (which frees the previous path), so callers
/// that need to retain a path must copy it out before advancing.
allocator: std.mem.Allocator,
io: std.Io,
ro: stores.RO,
entries: []const MEntry,
index: usize = 0,
prev_path: []const u8 = "",
prev_end_at: u64 = 0,
cur_path: ?[]const u8 = null,

/// init constructs an Iter over `root` reading from `ro`. The marshalled
/// entry slice is owned by the iterator and freed by `deinit`.
pub fn init(allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, root: Root) !@This() {
    const entries = try zmyc.unmarshal([]MEntry, allocator, io, ro, root.idx.entries);
    return .{
        .allocator = allocator,
        .io = io,
        .ro = ro,
        .entries = entries,
    };
}

/// deinit releases the marshalled entry slice. The last yielded path, if
/// any, is also freed.
pub fn deinit(self: *@This()) void {
    if (self.cur_path) |p| self.allocator.free(p);
    self.cur_path = null;
    self.allocator.free(self.entries);
    self.* = undefined;
}

/// next returns the next decoded Entry, or null when the iteration is
/// complete. The returned Entry's path is owned by the iterator and remains
/// valid only until the next call to `next` or `deinit`.
pub fn next(self: *@This()) !?Entry {
    if (self.index >= self.entries.len) {
        if (self.cur_path) |p| {
            self.allocator.free(p);
            self.cur_path = null;
            self.prev_path = "";
        }
        return null;
    }

    const m = self.entries[self.index];
    self.index += 1;

    const append = try zmyc.unmarshal([]u8, self.allocator, self.io, self.ro, m.key.append);
    defer self.allocator.free(append);

    const keep = self.prev_path.len - @as(usize, @intCast(m.key.backup));
    const path = try self.allocator.alloc(u8, keep + append.len);
    errdefer self.allocator.free(path);
    if (keep > 0) @memcpy(path[0..keep], self.prev_path[0..keep]);
    if (append.len > 0) @memcpy(path[keep..], append);

    const end_at: u64 = if (m.key.end_at_delta == END_AT_RESET)
        0
    else
        self.prev_end_at + @as(u64, m.key.end_at_delta);

    // Release the previously yielded path now that we no longer need it
    // for delta reconstruction.
    if (self.cur_path) |p| self.allocator.free(p);
    self.cur_path = path;
    self.prev_path = path;
    self.prev_end_at = end_at;

    return Entry{
        .key = .{ .path = path, .end_at = end_at },
        .value = m.value,
    };
}