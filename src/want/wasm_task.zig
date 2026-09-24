//! Builds the `wasm.run` task that executes the embedded `want-init.wasm`
//! payload against a worktree snapshot. The pipeline module takes this as a
//! runtime `TaskBuilder`, so it never has to embed the wasm itself.
const std = @import("std");
const sys = @import("sys");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");

const want_init = @embedFile("embedded/want-init.wasm");

/// task builds a `wasm.run` job whose input is `seg` and whose program is the
/// embedded want-init payload. It matches `pipeline.TaskBuilder.func`. The
/// task's blobs are marshalled into `wo`, the snapshot's own store, so the
/// caller must keep that store alive.
pub fn task(_: ?*anyopaque, io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, seg: wantfs.Segment) anyerror!sys.Task {
    _ = alloc;
    const op = try zigcelium.marshal([]const u8, io, wo, "wasm.run");
    const seg_val = try zigcelium.makeAnyValue(wantfs.Segment, io, wo, seg);
    const exec_task = sys.exec.wasm.Task{
        .wasm_binary = want_init,
        .input = seg_val,
    };
    const input = try exec_task.toAnyValue(io, wo);
    return .{ .op_name = op, .input = input };
}
