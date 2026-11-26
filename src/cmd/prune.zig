//! prune.zig implements `want prune`: drop stale job history, then reclaim the
//! store blobs only that history kept alive.
//!
//! A job is stale when it was created over `stale_after_ms` ago and its task
//! has no surviving cache entry. When a cache entry survives it already
//! preserves the result, so removing the job record loses nothing; when none
//! survives, removing the record drops the input/output roots and the store
//! collector can delete the blobs no other root reaches.
const std = @import("std");
const sys = @import("sys");

/// stale_after_ms is how old a job must be before pruning may remove it.
const stale_after_ms: u64 = 60 * 60 * 1000;

/// run implements `want prune`.
pub fn run(io: std.Io, system: *sys.System) !void {
    const now_ms: u64 = @intCast(std.Io.Timestamp.now(io, .real).toMilliseconds());
    const cutoff_ms = if (now_ms > stale_after_ms) now_ms - stale_after_ms else 0;

    const pruned = try system.pruneJobs(cutoff_ms);
    const stats = try system.gc();

    var stdout_buffer: [512]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;
    try w.print("prune: removed {d} stale jobs, {d} blobs ({d} marked)\n", .{
        pruned, stats.deleted, stats.marked,
    });
    try w.flush();
}

test {
    std.testing.refAllDecls(@This());
}
