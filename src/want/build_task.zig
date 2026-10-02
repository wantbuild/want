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
/// `pipeline.TaskBuilder.func`; `ctx` is the pipeline's borrowed `*sys.System`
/// (see the builder in the UI's state). The task's blobs are marshalled into
/// `wo`, the snapshot's own store, so the caller must keep that store alive.
pub fn task(ctx: *anyopaque, io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, seg: wantfs.Segment) anyerror!sys.Task {
    _ = alloc;
    const bsys: *sys.System = @ptrCast(@alignCast(ctx));
    const op = try zigcelium.marshal([]const u8, io, wo, exec.want_exec.OP_BUILD);
    const input = try bsys.makeAnyValue(exec.want_exec.BuildTask, io, .{
        .srcfs = seg,
        .env = exec.want_exec.buildEnvID(io),
    });
    return .{ .op_name = op, .input = input };
}
