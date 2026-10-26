//! Builds the `want.build` task that runs one build of a worktree snapshot.
const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");
const stores = @import("stores");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");

/// task builds the `want.build` root job whose input is `seg`. `ctx` is a
/// borrowed `*sys.System`. `wo` is unused: the task input is posted into the
/// system's own store.
pub fn task(ctx: *anyopaque, io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, seg: wantfs.Segment) anyerror!sys.Task {
    _ = alloc;
    _ = wo;
    const bsys: *sys.System = @ptrCast(@alignCast(ctx));
    const op = try myccanon.SmallString.init(exec.want_exec.OP_BUILD);
    const input = try bsys.makeAnyValue(exec.want_exec.BuildTask, io, .{
        .srcfs = seg,
        .env = exec.want_exec.buildEnvID(io),
        // This builder never publishes; sinks are a `want build --publish`
        // action.
        .publish = 0,
        // A plain workspace build: no metadata.
        .metadata = try myccanon.makeNS(io, bsys.store.rw().wo(), &.{}),
    });
    return .{ .op_name = op, .input = input };
}
