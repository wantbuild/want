//! cache_dir.zig owns the on-disk layout of the persistent directories behind
//! `cache` mounts, shared by the linux and vm executors. A cache capability
//! carries a volume name obtained from the System port's cache method; the
//! executor resolves the name to {exec-state}/cache/v1/<name> and binds or
//! shares that directory for the run. The directory outlives the run and is
//! reused by every task that names the same cache, which is what makes
//! compiler caches effective across builds.
//!
//! The name still arrives through a task spec (inside a port token), so it is
//! validated before any filesystem operation: without that, `..` or an
//! embedded `/` would let a spec escape the cache root.
const std = @import("std");

/// cache_root is the subdirectory of an executor's state dir holding the v1
/// cache volumes. The generation suffix is part of the on-disk layout: a
/// directory written by an older layout can be wrong even under the right
/// name, so it is versioned.
pub const cache_root = "cache/v1";

/// validateCacheName rejects names that would escape the cache root or are
/// otherwise unusable as a directory name. The accepted set is intentionally
/// narrow: a non-empty name of at most 255 bytes drawn from [A-Za-z0-9._-],
/// and neither "." nor "..".
pub fn validateCacheName(name: []const u8) !void {
    if (name.len == 0 or name.len > 255) return error.InvalidCacheName;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidCacheName;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-';
        if (!ok) return error.InvalidCacheName;
    }
}

/// openCacheDir opens (creating if needed) the persistent directory backing
/// the cache named `name`, under {state_dir}/cache/v1. The returned directory
/// is never removed by task cleanup: it outlives the run and is shared by
/// every task that names the same cache.
pub fn openCacheDir(io: std.Io, state_dir: std.Io.Dir, name: []const u8) !std.Io.Dir {
    try validateCacheName(name);
    try state_dir.createDirPath(io, cache_root);
    var root = try state_dir.openDir(io, cache_root, .{});
    defer root.close(io);
    try root.createDirPath(io, name);
    return root.openDir(io, name, .{ .iterate = true });
}

test {
    std.testing.refAllDecls(@This());
}

test "validateCacheName accepts safe names and rejects path escapes" {
    try validateCacheName("zig-build");
    try validateCacheName("a.b_c-1");
    try validateCacheName("0");

    try std.testing.expectError(error.InvalidCacheName, validateCacheName(""));
    try std.testing.expectError(error.InvalidCacheName, validateCacheName("."));
    try std.testing.expectError(error.InvalidCacheName, validateCacheName(".."));
    try std.testing.expectError(error.InvalidCacheName, validateCacheName("a/b"));
    try std.testing.expectError(error.InvalidCacheName, validateCacheName("../escape"));
    try std.testing.expectError(error.InvalidCacheName, validateCacheName("/etc"));
    try std.testing.expectError(error.InvalidCacheName, validateCacheName("a b"));
    try std.testing.expectError(error.InvalidCacheName, validateCacheName("a\x00b"));

    var long: [256]u8 = @splat('a');
    try validateCacheName(long[0..255]);
    try std.testing.expectError(error.InvalidCacheName, validateCacheName(long[0..]));
}

test "openCacheDir creates a persistent volume under the state root" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;

    var first = try openCacheDir(io, tmp.dir, "zig-build");
    try first.writeFile(io, .{ .sub_path = "stamp", .data = "kept" });
    first.close(io);

    // Reopening sees the earlier contents: the volume persists.
    var second = try openCacheDir(io, tmp.dir, "zig-build");
    defer second.close(io);
    var buf: [16]u8 = undefined;
    const data = try second.readFile(io, "stamp", &buf);
    try std.testing.expectEqualStrings("kept", data);

    try std.testing.expectError(error.InvalidCacheName, openCacheDir(io, tmp.dir, "../escape"));
}
