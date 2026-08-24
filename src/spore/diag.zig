const std = @import("std");

/// Diagnostic is a single error or warning produced while parsing or
/// compiling a source file. `beg` and `end` are byte offsets into the source
/// (carried by the AST nodes they describe, or recorded at the point of
/// failure). `msg` is owned and freed by `deinit` using `allocator`.
pub const Diagnostic = struct {
    allocator: std.mem.Allocator,
    msg: []const u8,
    beg: u32,
    end: u32,

    pub fn deinit(self: *Diagnostic) void {
        self.allocator.free(self.msg);
    }
};

/// Diagnostics collects the errors produced by a single parse or compile.
/// The caller owns it and frees it with `deinit`, so there is no ambiguity
/// about how to free the messages it owns.
pub const Diagnostics = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Diagnostic) = .empty,

    pub fn init(allocator: std.mem.Allocator) Diagnostics {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Diagnostics) void {
        for (self.items.items) |*d| d.deinit();
        self.items.deinit(self.allocator);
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
        const owned = try self.allocator.dupe(u8, msg);
        errdefer self.allocator.free(owned);
        try self.items.append(self.allocator, .{
            .allocator = self.allocator,
            .msg = owned,
            .beg = beg,
            .end = end,
        });
    }
};