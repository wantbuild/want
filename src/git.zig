const std = @import("std");
const stores = @import("stores");

/// A Git repository
pub const Repo = struct {
    /// dir is the directory containing .git
    dir: std.io.Dir,
};

pub const WorkTree = struct {
    alloc: std.mem.Allocator,
    dir: std.io.Dir,
    cached_ignore: ?CachedIgnore,

    const CachedIgnore = struct {
        hash: stores.CID,
        patterns: [][]const u8,
    };

    pub fn init(alloc: std.mem.Allocator, dir: std.io.Dir) WorkTree {
        return .{ .alloc = alloc, .dir = dir };
    }

    pub fn is_ignored(self: *WorkTree, io: std.Io, x: []const u8) !bool {
        if (!self.cached_ignore) {
            const cign = try load_ignore(self, io);
            self.cached_ignore = cign;
        }
        for (self.cached_ignore.patterns) |pat| {
            matches(pat, x);
        }
        return;
    }

    pub fn set_ignore(self: WorkTree, filedata: []const u8) void {
        // TODO: need to parse patterns.
        self.cached_ignore = .{ .hash = stores.hash(filedata) };
    }

    // load_ignore loads the ignore patters from a .gitignore file
    // if the file does not exist, then, an empty file is assumed.
    fn load_ignore(self: *WorkTree, io: std.Io) !CachedIgnore {
        const f = try io.dirOpenFile(self.dir, .{});
        defer f.close();
    }
};

pub fn matches(pat: []const u8, x: []const u8) bool {
    _ = pat;
    _ = x;
}
