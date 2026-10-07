//! Builds the `want.build` task that runs one build of a worktree snapshot.
//! The pipeline module takes this as a runtime `TaskBuilder`, so it never has
//! to know the build op.
const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");
const stores = @import("stores");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");

/// task builds the `want.build` root job whose input is `seg`. It matches
/// `pipeline.TaskBuilder.func`; `ctx` is the pipeline's borrowed `*sys.System`
/// (see the builder in the UI's state). `wo` is unused: the task input is
/// posted into the system's own store.
pub fn task(ctx: *anyopaque, io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, seg: wantfs.Segment) anyerror!sys.Task {
    _ = alloc;
    _ = wo;
    const bsys: *sys.System = @ptrCast(@alignCast(ctx));
    const op = try myccanon.SmallString.init(exec.want_exec.OP_BUILD);
    const input = try bsys.makeAnyValue(exec.want_exec.BuildTask, io, .{
        .srcfs = seg,
        .env = exec.want_exec.buildEnvID(io),
        // Pipeline builds (the watch/UI) never publish; sinks are a `want
        // build --publish` action.
        .publish = 0,
        // Pipeline builds are workspace builds: no metadata.
        .metadata = try myccanon.makeNS(io, bsys.fsstore.rw().wo(), &.{}),
    });
    return .{ .op_name = op, .input = input };
}
