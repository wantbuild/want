//! Builds the `want.build` task that runs one build of a worktree snapshot.
//! The pipeline module takes this as a runtime `TaskBuilder`, so it never has
//! to know the build op.
const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");

/// task builds the `want.build` root job whose input is `seg`. It matches
/// `pipeline.TaskBuilder.func`. The task's blobs are marshalled into `wo`, the
/// snapshot's own store, so the caller must keep that store alive.
pub fn task(_: *anyopaque, io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, seg: wantfs.Segment) anyerror!sys.Task {
    _ = alloc;
    const op = try zigcelium.marshal([]const u8, io, wo, exec.want_exec.OP_BUILD);
    const input = try exec.task_marshaller.makeAnyValue(exec.want_exec.BuildTask, io, wo, .{ .srcfs = seg });
    return .{ .op_name = op, .input = input };
}
