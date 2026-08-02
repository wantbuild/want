const std = @import("std");
const os = std.os;

pub const Gitignore = struct {
    patterns: [256][]const u8 = undefined,
    patterns_len: usize = 0,
    allocator: std.mem.Allocator,

    pub fn load(allocator: std.mem.Allocator, dir_path: []const u8) !Gitignore {
        var list = Gitignore{
            .allocator = allocator,
        };
        errdefer list.deinit();

        const gi_path = try std.fs.path.joinZ(allocator, &.{ dir_path, ".gitignore" });
        defer allocator.free(gi_path);

        const fd_raw = os.linux.open(gi_path.ptr, .{ .ACCMODE = .RDONLY }, 0);
        if (@as(isize, @bitCast(fd_raw)) < 0) return list;
        defer _ = os.linux.close(@intCast(fd_raw));

        const content = try allocator.alloc(u8, 1 << 20);
        defer allocator.free(content);
        const n = os.linux.read(@intCast(fd_raw), content.ptr, content.len);
        if (@as(isize, @bitCast(n)) < 0) return list;
        const actual = content[0..n];

        var lines = std.mem.splitScalar(u8, actual, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            const duped = try allocator.dupe(u8, trimmed);
            list.patterns[list.patterns_len] = duped;
            list.patterns_len += 1;
        }

        return list;
    }

    pub fn deinit(self: *Gitignore) void {
        for (self.patterns[0..self.patterns_len]) |p| self.allocator.free(p);
    }

    pub fn matches(self: *const Gitignore, path: []const u8) bool {
        for (self.patterns[0..self.patterns_len]) |pattern| {
            if (matchPattern(path, pattern)) return true;
        }
        return false;
    }
};

fn matchPattern(path: []const u8, pattern: []const u8) bool {
    if (std.mem.endsWith(u8, pattern, "/")) {
        return std.mem.startsWith(u8, path, pattern);
    }
    if (std.mem.startsWith(u8, pattern, "*.")) {
        const ext = pattern[1..];
        return std.mem.endsWith(u8, path, ext);
    }
    return std.mem.eql(u8, path, pattern);
}