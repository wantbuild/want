const std = @import("std");

/// Diagnostic is a single error or warning produced while parsing or
/// compiling a source file. `beg` and `end` are byte offsets into the source
/// (carried by the AST nodes they describe, or recorded at the point of
/// failure). `msg` is owned by the Diagnostics arena and lives until the
/// Diagnostics is deinit'd.
pub const Diagnostic = struct {
    /// msg is the error message
    msg: []const u8,
    beg: u32,
    end: u32,
};

/// detail_max bounds a pending detail message: the formatted context an
/// error site attaches to an error it is about to return (e.g. which symbol
/// was undefined).
pub const detail_max = 192;

/// Detail is a pending error detail: the message an error site formatted for
/// `err` before returning it. errors.recordErr consumes it when the recorded
/// error matches, so the diagnostic carries the site's context instead of
/// the error's generic message. A detail whose error was swallowed (never
/// recorded) stays pending until the next setDetail overwrites it;
/// takeDetail only releases it to a matching error, so a stale detail never
/// decorates an unrelated diagnostic.
const Detail = struct {
    err: anyerror,
    msg: [detail_max]u8,
    len: usize,
};

/// Diagnostics collects the errors produced by a single parse or compile.
/// The caller owns it and frees it with `deinit`, so there is no ambiguity
/// about how to free the messages it owns.
pub const Diagnostics = struct {
    allocator: std.heap.ArenaAllocator,
    items: std.ArrayList(Diagnostic) = .empty,
    detail: ?Detail = null,

    pub fn init(allocator: std.heap.ArenaAllocator) Diagnostics {
        return .{ .allocator = allocator };
    }

    /// gpa returns the allocation interface of the Diagnostics' arena: the
    /// messages are allocated in the arena and freed all at once by deinit.
    fn gpa(self: *Diagnostics) std.mem.Allocator {
        return self.allocator.allocator();
    }

    pub fn deinit(self: *Diagnostics) void {
        self.allocator.deinit();
    }

    pub fn count(self: *const Diagnostics) usize {
        return self.items.items.len;
    }

    /// render joins every diagnostic into a single newline-separated string of
    /// the form `msg [beg..end]`, owned by `allocator`. An empty slice result
    /// is never returned; a single diagnostic produces a one-line string.
    pub fn render(self: *const Diagnostics, allocator: std.mem.Allocator) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for (self.items.items) |d| {
            if (buf.items.len > 0) try buf.append(allocator, '\n');
            const line = try std.fmt.allocPrint(allocator, "{s} [{d}..{d}]", .{ d.msg, d.beg, d.end });
            defer allocator.free(line);
            try buf.appendSlice(allocator, line);
        }
        return buf.toOwnedSlice(allocator);
    }

    pub fn append(self: *Diagnostics, msg: []const u8, beg: u32, end: u32) !void {
        const owned = try self.gpa().dupe(u8, msg);
        try self.items.append(self.gpa(), .{
            .msg = owned,
            .beg = beg,
            .end = end,
        });
    }

    /// setDetail attaches a formatted detail message to `e`, which the
    /// caller returns immediately after. Best effort: an oversized message
    /// is dropped and the error reports generically.
    pub fn setDetail(self: *Diagnostics, e: anyerror, comptime fmt: []const u8, args: anytype) void {
        var buf: [detail_max]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
        self.detail = .{ .err = e, .msg = undefined, .len = msg.len };
        @memcpy(self.detail.?.msg[0..msg.len], msg);
    }

    /// takeDetail returns (and clears) the pending detail when it describes
    /// `e`; null otherwise. The message is duplicated into the arena so it
    /// outlives the pending slot.
    pub fn takeDetail(self: *Diagnostics, e: anyerror) ?[]const u8 {
        const d = self.detail orelse return null;
        self.detail = null;
        if (d.err != e) return null;
        return self.gpa().dupe(u8, d.msg[0..d.len]) catch null;
    }
};
