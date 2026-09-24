const std = @import("std");
const stores = @import("stores");

const Self = @This();

alloc: std.mem.Allocator,
dir: std.Io.Dir,
cached_ignore: ?CachedIgnore,

const CachedIgnore = struct {
    hash: stores.CID,
    patterns: [][]const u8,
};

pub fn init(alloc: std.mem.Allocator, dir: std.Io.Dir) Self {
    return .{ .alloc = alloc, .dir = dir, .cached_ignore = null };
}

pub fn is_ignored(self: *Self, io: std.Io, x: []const u8) !bool {
    _ = io;
    if (self.cached_ignore == null) {
        const cign = try load_ignore(self);
        self.cached_ignore = cign;
    }
    for (self.cached_ignore.?.patterns) |pat| {
        if (matches(pat, x)) return true;
    }
    return false;
}

pub fn set_ignore(self: *Self, filedata: []const u8) void {
    self.cached_ignore = .{ .hash = stores.hash(filedata), .patterns = &.{} };
}

fn load_ignore(self: *Self) !CachedIgnore {
    _ = self;
    return CachedIgnore{ .hash = stores.hash(""), .patterns = &.{} };
}

pub fn matches(pat: []const u8, x: []const u8) bool {
    _ = pat;
    _ = x;
    return false;
}
