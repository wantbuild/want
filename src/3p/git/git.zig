const std = @import("std");
const stores = @import("stores");

pub const MAX_HEX_LEN = 64;

pub const ID = union(enum) {
    sha1: u160,
    sha256: u256,

    /// parse parses a full-length hex object ID, selecting the algorithm by
    /// length (40 = sha1, 64 = sha256).
    pub fn parse(text: []const u8) !ID {
        return switch (text.len) {
            40 => .{ .sha1 = try parseHex(u160, text) },
            64 => .{ .sha256 = try parseHex(u256, text) },
            else => error.InvalidObjectID,
        };
    }

    /// hex renders the object ID as a lowercase hex string into `buf` and
    /// returns the slice actually used (40 bytes for sha1, 64 for sha256).
    pub fn hex(id: ID, buf: *[64]u8) []const u8 {
        const value: u256 = switch (id) {
            .sha1 => |v| v,
            .sha256 => |v| v,
        };
        const width: usize = switch (id) {
            .sha1 => 40,
            .sha256 => 64,
        };
        var v = value;
        var i = width;
        while (i > 0) {
            i -= 1;
            buf[i] = "0123456789abcdef"[@intCast(v & 0xf)];
            v >>= 4;
        }
        return buf[0..width];
    }

    /// byteLen returns the raw (binary) length of the object ID: 20 bytes for
    /// sha1, 32 for sha256.
    pub fn byteLen(id: ID) usize {
        return switch (id) {
            .sha1 => 20,
            .sha256 => 32,
        };
    }

    /// fromBytes parses a raw (binary, big-endian) object ID, selecting the
    /// algorithm by length (20 = sha1, 32 = sha256).
    pub fn fromBytes(bytes: []const u8) !ID {
        return switch (bytes.len) {
            20 => .{ .sha1 = std.mem.readInt(u160, bytes[0..20], .big) },
            32 => .{ .sha256 = std.mem.readInt(u256, bytes[0..32], .big) },
            else => error.InvalidObjectID,
        };
    }
};

pub const Commit = struct {
    tree: ID,

    pub fn parse(data: []const u8) !Commit {
        const tree = try parseCommitTree(data);
        return .{ .tree = tree };
    }

    /// parseCommitTree extracts the top-level tree ID from pretty-printed commit
    /// contents.
    fn parseCommitTree(data: []const u8) !ID {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "tree ")) {
                return ID.parse(std.mem.trim(u8, line["tree ".len..], " \r"));
            }
        }
        return error.InvalidCommit;
    }
};

pub const Tree = struct {
    entries: []const Entry,
    pub const Entry = struct {
        name: []const u8,
        mode: u32,
        value: ID,
    };

    /// parse parses `git cat-file -p <tree>` output, whose lines look like
    /// `<mode> <type> <id>\t<name>`.  Names and the children slice are allocated
    /// with `a`.
    pub fn parse(a: std.mem.Allocator, data: []const u8) !Tree {
        var entries = std.ArrayList(Tree.Entry).empty;
        errdefer {
            for (entries.items) |e| a.free(e.name);
            entries.deinit(a);
        }

        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trimEnd(u8, line, "\r");
            if (trimmed.len == 0) continue;

            const mode_end = std.mem.indexOfScalar(u8, trimmed, ' ') orelse return error.InvalidTree;
            const mode_str = trimmed[0..mode_end];

            const after_mode = trimmed[mode_end + 1 ..];
            const type_end = std.mem.indexOfScalar(u8, after_mode, ' ') orelse return error.InvalidTree;
            const after_type = after_mode[type_end + 1 ..];

            const tab = std.mem.indexOfScalar(u8, after_type, '\t') orelse return error.InvalidTree;
            const id = try ID.parse(after_type[0..tab]);
            const name = after_type[tab + 1 ..];

            try entries.append(a, .{
                .name = try a.dupe(u8, name),
                .mode = try std.fmt.parseInt(u32, mode_str, 8),
                .value = id,
            });
        }

        return .{ .entries = try entries.toOwnedSlice(a) };
    }

    /// parseRaw parses a raw (binary) tree object: a sequence of
    /// `<mode-ascii-octal> <name>\0<id-bytes>` records, where `id_bytes` is the
    /// object ID in binary, big-endian form. `id_len` is the ID width (20 for
    /// sha1, 32 for sha256). Names and the entries slice are allocated with
    /// `a`. This is the on-disk loose/packed form, as opposed to `parse`,
    /// which reads `git cat-file -p`'s pretty-printed form.
    pub fn parseRaw(a: std.mem.Allocator, data: []const u8, id_len: usize) !Tree {
        var entries = std.ArrayList(Tree.Entry).empty;
        errdefer {
            for (entries.items) |e| a.free(e.name);
            entries.deinit(a);
        }

        var i: usize = 0;
        while (i < data.len) {
            const space = i + (std.mem.indexOfScalar(u8, data[i..], ' ') orelse return error.InvalidTree);
            if (space == i) return error.InvalidTree;

            const name_start = space + 1;
            const nul = name_start + (std.mem.indexOfScalar(u8, data[name_start..], 0) orelse return error.InvalidTree);

            const id_start = nul + 1;
            const id_end = id_start + id_len;
            if (id_end > data.len) return error.InvalidTree;

            try entries.append(a, .{
                .name = try a.dupe(u8, data[name_start..nul]),
                .mode = try std.fmt.parseInt(u32, data[i..space], 8),
                .value = try ID.fromBytes(data[id_start..id_end]),
            });
            i = id_end;
        }

        return .{ .entries = try entries.toOwnedSlice(a) };
    }

    /// deinit frees the entry names and the entries slice, both allocated by
    /// `parse` with `a`.
    pub fn deinit(self: Tree, a: std.mem.Allocator) void {
        for (self.entries) |e| a.free(e.name);
        if (self.entries.len > 0) a.free(self.entries);
    }
};

pub const Object = union(enum) {
    commit: Commit,
    tree: Tree,
    blob: []const u8,
};

fn parseHex(comptime T: type, hex: []const u8) !T {
    var v: T = 0;
    for (hex) |c| {
        const d: u8 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return error.InvalidObjectID,
        };
        v = (v << 4) | @as(T, d);
    }
    return v;
}

pub const Repo = @import("repo.zig");
pub const WorkTree = @import("worktree.zig");
pub const CatFile = @import("catfile.zig");

test {
    _ = @import("repo.zig");
    _ = @import("catfile.zig");
}

/// runCmd runs `args` with `dir` as the working directory and fails the test
/// if the process exits non-zero.
pub fn runCmd(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, args: []const []const u8) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try std.Io.Dir.realPath(dir, io, &path_buf);
    const res = try std.process.run(alloc, io, .{
        .argv = args,
        .cwd = .{ .path = path_buf[0..path_len] },
    });
    defer {
        alloc.free(res.stdout);
        alloc.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("git command failed:\n{s}\n", .{res.stderr});
        return error.GitCommandFailed;
    }
}
