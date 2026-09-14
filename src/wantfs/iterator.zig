const std = @import("std");
const stores = @import("stores");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs.zig");
const Span = @import("span.zig").Span;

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
ro: stores.RO,
entries: []const MEntry,
span: wantfs.PathSpan,
index: usize = 0,
prev_path: []const u8 = "",
prev_end_at: u64 = 0,
cur_path: ?[]const u8 = null,

/// cmp orders paths by ascending byte order, matching the wire format's
/// strictly increasing path requirement.
pub fn pathCompare(a: wantfs.Path, b: wantfs.Path) std.math.Order {
    return std.mem.order(u8, a, b);
}

pub const PathSpan = Span(wantfs.Path, pathCompare);

/// init constructs an Iter over `root` reading from `ro`. The marshalled
/// entry slice is owned by the iterator and freed by `deinit`.
pub fn init(io: std.Io, allocator: std.mem.Allocator, ro: stores.RO, root: Root, span: PathSpan) !@This() {
    const entries = try zmyc.unmarshal([]MEntry, allocator, io, ro, root.idx.entries);
    return .{
        .allocator = allocator,
        .ro = ro,
        .entries = entries,
        .span = span,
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

/// next returns the next decoded Entry whose path lies within the
/// iterator's span, or null when the iteration is complete. Entries are
/// delta-encoded in strictly increasing path order, so every entry must be
/// decoded to reconstruct later paths: entries before the span are skipped,
/// and decoding stops early once a path lands at or past the span's end.
/// The returned Entry's path is owned by the iterator and remains valid
/// only until the next call to `next` or `deinit`.
pub fn next(self: *@This(), io: std.Io) !?Entry {
    while (self.index < self.entries.len) {
        const m = self.entries[self.index];
        self.index += 1;

        const append = try zmyc.unmarshal([]u8, self.allocator, io, self.ro, m.key.append);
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

        // Release the path from the previous call now that we no longer need
        // it for delta reconstruction. This also covers paths decoded for
        // skipped entries, which are never yielded.
        if (self.cur_path) |p| self.allocator.free(p);
        self.cur_path = path;
        self.prev_path = path;
        self.prev_end_at = end_at;

        if (self.span.contains(path)) {
            return Entry{
                .key = .{ .path = path, .end_at = end_at },
                .value = m.value,
            };
        }

        // Paths are strictly increasing, so a path at or past the span's end
        // means every remaining entry is out of span as well: stop early.
        if (self.span.spanIsBefore(path)) {
            self.index = self.entries.len;
            break;
        }
        // Otherwise the entry sits before the span's start; keep scanning.
    }

    if (self.cur_path) |p| {
        self.allocator.free(p);
        self.cur_path = null;
        self.prev_path = "";
    }
    return null;
}
