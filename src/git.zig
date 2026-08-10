const std = @import("std");
const stores = @import("stores");

/// A Git repository
pub const Repo = struct {
    /// dir is the directory containing .git
    dir: std.Io.Dir,

    pub fn init(dir: std.Io.Dir, io: std.Io) !Repo {
        _ = dir.statFile(io, ".git", .{}) catch return error.NotAGitRepository;
        return .{ .dir = dir };
    }

    pub fn getFirstRemoteUrl(self: Repo, alloc: std.mem.Allocator, io: std.Io) !?[]const u8 {
        _ = self;
        
        const argv_remote = &[_][]const u8{ "git", "remote" };
        const res_remote = try std.process.run(alloc, io, .{ .argv = argv_remote });
        defer {
            alloc.free(res_remote.stdout);
            alloc.free(res_remote.stderr);
        }
        
        if (res_remote.term != .exited or res_remote.term.exited != 0) {
            return null;
        }
        
        var lines = std.mem.splitScalar(u8, std.mem.trim(u8, res_remote.stdout, " \n\r\t"), '\n');
        const first_remote = lines.next() orelse return null;
        const remote_name = std.mem.trim(u8, first_remote, " \n\r\t");
        
        if (remote_name.len == 0) return null;
        
        const argv_url = &[_][]const u8{ "git", "remote", "get-url", remote_name };
        const res_url = try std.process.run(alloc, io, .{ .argv = argv_url });
        defer {
            alloc.free(res_url.stdout);
            alloc.free(res_url.stderr);
        }
        
        if (res_url.term != .exited or res_url.term.exited != 0) {
            return null;
        }
        
        const url_trim = std.mem.trim(u8, res_url.stdout, " \n\r\t");
        return try alloc.dupe(u8, url_trim);
    }

    pub fn listWorktrees(self: Repo, alloc: std.mem.Allocator, io: std.Io) ![]WorkTree {
        const argv = &[_][]const u8{ "git", "worktree", "list", "--porcelain" };
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = try std.Io.Dir.realPath(self.dir, io, &cwd_buf);
        const cwd_str = cwd_buf[0..cwd_len];
        
        const res = try std.process.run(alloc, io, .{ .argv = argv, .cwd = .{ .path = cwd_str } });
        defer {
            alloc.free(res.stdout);
            alloc.free(res.stderr);
        }

        if (res.term != .exited or res.term.exited != 0) {
            return error.GitCommandFailed;
        }

        var worktrees = std.ArrayList(WorkTree).empty;
        errdefer {
            for (worktrees.items) |wt| {
                var m_wt = wt;
                m_wt.dir.close(io);
            }
            worktrees.deinit(alloc);
        }

        var lines = std.mem.splitScalar(u8, res.stdout, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r");
            if (std.mem.startsWith(u8, trimmed, "worktree ")) {
                const path = trimmed["worktree ".len..];
                // It is an absolute path. Let's open an absolute dir.
                const wt_dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
                try worktrees.append(alloc, .{ .alloc = alloc, .dir = wt_dir, .cached_ignore = null });
            }
        }

        return worktrees.toOwnedSlice(alloc);
    }
};

pub const WorkTree = struct {
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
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
