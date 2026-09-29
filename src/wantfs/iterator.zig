const std = @import("std");
const stores = @import("stores");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs.zig");
const Span = @import("span.zig").Span;

const MEntry = wantfs.MEntry;
const Entry = wantfs.Entry;
const Value = wantfs.Value;
const Segment = wantfs.Segment;
const END_AT_RESET = wantfs.END_AT_RESET;
const PathBuf = wantfs.PathBuf;
const MAX_PATH_LEN = wantfs.MAX_PATH_LEN;

/// Iter is a stateful iterator over the entries of a wantfs.Segment. It lazily
/// unmarshals the delta-encoded wire entries from the store and reconstructs
/// the full path and cumulative end_at for each entry, yielding one decoded
/// Entry at a time via `next`. The iterator owns the slice of marshalled
/// MEntries and frees it on deinit. Each Entry's path is decoded into a
/// fixed-size buffer reused across entries, so it is owned by the iterator
/// and remains valid only until the subsequent `next` call; callers that
/// need to retain a path must copy it out before advancing.
allocator: std.mem.Allocator,
ro: stores.RO,
span: wantfs.PathSpan,

entries: []const MEntry,
index: usize = 0,
// cur_buf[0..cur_len] holds the decoded path of the most recent entry; it
// doubles as the previous path when decoding the next delta (the kept
// prefix is left in place, only the suffix after it is rewritten).
// append_buf receives the fetched append suffix.
cur_buf: PathBuf = undefined,
cur_len: usize = 0,
append_buf: PathBuf = undefined,
prev_end_at: u64 = 0,
// pending_value holds an entry decoded past the end of a skipPrefix but not
// yet emitted: its path is cur_buf[0..cur_len] and its end_at is prev_end_at,
// so next can return it without decoding it again (a decoded entry cannot be
// un-decoded: its delta is relative to the entry before it, not to itself).
pending_value: ?Value = null,

/// cmp orders paths by ascending byte order, matching the wire format's
/// strictly increasing path requirement.
pub fn pathCompare(a: wantfs.Path, b: wantfs.Path) std.math.Order {
    return std.mem.order(u8, a, b);
}

pub const PathSpan = Span(wantfs.Path, pathCompare);

/// init constructs an Iter over `seg` reading from `ro`. The marshalled
/// entry slice is owned by the iterator and freed by `deinit`.
///
/// `seg.idx.first` is a full key and roots the entries' delta chain: the
/// iterator seeds its running key from it, so the first entry is a zero delta
/// and every entry's path is `first` with the intervening deltas applied. This
/// is what lets a prefix be added to or removed from the whole segment by
/// changing `first` alone.
pub fn init(io: std.Io, allocator: std.mem.Allocator, ro: stores.RO, seg: Segment, span: PathSpan) !@This() {
    const entries = try zmyc.unmarshal([]MEntry, allocator, io, ro, seg.idx.entries);
    errdefer allocator.free(entries);

    const first = seg.idx.first;
    const first_len: usize = first.append.len;
    if (first_len > MAX_PATH_LEN) return error.PathTooLong;

    var cur_buf: PathBuf = undefined;
    if (first_len > 0) {
        const n: usize = try ro.get(io, first.append.ref.cid, cur_buf[0..first_len]);
        if (n != first_len) return error.InvalidLoadSize;
    }
    const first_end: u64 = if (first.end_at_delta == END_AT_RESET) 0 else first.end_at_delta;

    return .{
        .allocator = allocator,
        .ro = ro,
        .entries = entries,
        .span = span,
        .cur_buf = cur_buf,
        .cur_len = first_len,
        .prev_end_at = first_end,
    };
}

/// deinit releases the marshalled entry slice.
pub fn deinit(self: *@This()) void {
    self.allocator.free(self.entries);
    self.* = undefined;
}

/// next returns the next decoded Entry whose path lies within the
/// iterator's span, or null when the iteration is complete. Entries are
/// delta-encoded in strictly increasing path order, so every entry must be
/// decoded to reconstruct later paths: entries before the span are skipped,
/// and decoding stops early once a path lands at or past the span's end.
/// The returned Entry's path is decoded into the iterator's fixed buffer and
/// remains valid only until the next call to `next` or `deinit`.
pub fn next(self: *@This(), io: std.Io) !?Entry {
    // An entry skipPrefix stopped on comes first, out of the buffer it was
    // decoded into.
    if (self.pending_value) |value| {
        self.pending_value = null;
        return Entry{
            .key = .{ .path = self.cur_buf[0..self.cur_len], .end_at = self.prev_end_at },
            .value = value,
        };
    }

    while (self.index < self.entries.len) {
        const m = self.entries[self.index];
        self.index += 1;

        const append_len: usize = @intCast(m.key.append.len);
        if (append_len > MAX_PATH_LEN) return error.PathTooLong;
        // Zero-length appends (e.g. extents sharing their file's path) have
        // no blob to fetch.
        var n: usize = 0;
        if (append_len > 0) {
            n = try self.ro.get(io, m.key.append.ref.cid, &self.append_buf);
            if (n != append_len) return error.InvalidLoadSize;
        }

        const keep = self.cur_len - @as(usize, m.key.backup);
        const path_len = keep + append_len;
        if (path_len > MAX_PATH_LEN) return error.PathTooLong;
        if (n > 0) @memcpy(self.cur_buf[keep..path_len], self.append_buf[0..n]);
        self.cur_len = path_len;
        const path = self.cur_buf[0..path_len];

        const end_at: u64 = if (m.key.end_at_delta == END_AT_RESET)
            0
        else
            self.prev_end_at + @as(u64, m.key.end_at_delta);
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

    return null;
}

/// skipPrefix advances the iterator past every entry whose path starts with
/// `prefix`: the next entry `next` returns has a path without that prefix (or
/// the iteration is complete). Matching is by bytes, not path components —
/// pass "a/b/" to skip a directory's subtree — and an empty prefix skips
/// everything. Entries are delta-encoded, so each skipped path is decoded on
/// the way past; the first entry that does not match is kept for the next
/// call to `next`.
pub fn skipPrefix(self: *@This(), io: std.Io, prefix: []const u8) !void {
    while (try self.next(io)) |ent| {
        if (std.mem.startsWith(u8, ent.key.path, prefix)) continue;
        self.pending_value = ent.value;
        return;
    }
}
