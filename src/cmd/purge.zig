//! purge.zig implements `want purge`: clear the build cache.
//!
//! It does three things, in order:
//!
//!   1. Removes the current worktree's local directory import cache
//!      (`.want/local_db`). That cache maps host paths to the store extents
//!      they previously imported; the worktree re-imports from the host on
//!      the next build.
//!   2. Empties the shared git importer cache (blob extents, imported roots,
//!      and parsed trees) in the state directory. A later git import
//!      re-fetches from the network.
//!   3. Removes every task-cache entry whose op is not a network-IO op. IO
//!      results (downloads and uploads) are expensive to recompute, so their
//!      entries survive.
//!
//! It does not touch the store. Job records root their inputs and outputs, so
//! clearing cache entries alone frees no blobs; `want prune` removes the old
//! job records and then runs the collector.
const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");

/// run implements `want purge`.
pub fn run(io: std.Io, dir: std.Io.Dir, system: *sys.System) !void {
    // 1. Local directory import cache.
    const removed_import = try purgeLocalImportCache(io, dir);

    // 2. Shared git importer cache.
    const removed_git = try system.purgeGitCache();

    // 3. Non-IO task-cache entries.
    const removed_cache = try system.purgeCache(isIoOp);

    var stdout_buffer: [512]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;
    try w.print("purge: removed import cache ({s}), {d} git cache entries, {d} task cache entries\n", .{
        if (removed_import) "present" else "absent",
        removed_git,
        removed_cache,
    });
    try w.flush();
}

/// purgeLocalImportCache removes the worktree's `.want/local_db` LMDB
/// environment. A worktree that never imported has no such directory, so its
/// absence is not an error. Returns whether it was present.
fn purgeLocalImportCache(io: std.Io, dir: std.Io.Dir) !bool {
    // deleteTree reports a missing path as success, so probe first to tell the
    // caller whether there was anything to remove.
    var cache_dir = dir.openDir(io, ".want/local_db", .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    cache_dir.close(io);
    try dir.deleteTree(io, ".want/local_db");
    return true;
}

/// isIoOp reports whether `op` is handled by the network-IO executor, whose
/// results (downloads and OCI pushes) a purge must keep. It compares against
/// the executor's own op table, so the two never drift.
fn isIoOp(op: []const u8) bool {
    for (exec.io_exec.Executor.op_names) |name| {
        if (std.mem.eql(u8, op, name)) return true;
    }
    return false;
}

test {
    std.testing.refAllDecls(@This());
}

test "isIoOp keeps network-IO ops and rejects compute ops" {
    try std.testing.expect(isIoOp("download.file"));
    try std.testing.expect(isIoOp("download.oci_image"));
    // Outgoing git is no longer a host op: it runs in a VM via stdlib/git.
    try std.testing.expect(!isIoOp("upload.git_set_ref"));
    try std.testing.expect(!isIoOp("mvm.apply"));
    try std.testing.expect(!isIoOp("vm.amd64"));
}

test "purgeLocalImportCache removes the local import cache" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // A worktree that never imported has no local_db; that is not an error.
    try std.testing.expect(!try purgeLocalImportCache(io, tmp.dir));

    try tmp.dir.createDirPath(io, ".want/local_db");
    try std.testing.expect(try purgeLocalImportCache(io, tmp.dir));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, ".want/local_db", .{}));
}
