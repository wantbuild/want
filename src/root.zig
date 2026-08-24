const std = @import("std");
const builtin = @import("builtin");

const sys_root = @import("sys/root.zig");

pub const System = sys_root.System;
pub const WorkTree = sys_root.WorkTree;
pub const Snapshot = sys_root.Snapshot;
pub const Handle = sys_root.Handle;
pub const Job = sys_root.Job;
pub const Task = sys_root.Task;
pub const JobInfo = sys_root.JobInfo;
pub const JobCtx = sys_root.JobCtx;
pub const Result = sys_root.Result;
pub const Pipeline = sys_root.Pipeline;
pub const JobID = sys_root.JobID;
pub const LogReader = sys_root.LogReader;
pub const FQJobID = sys_root.FQJobID;
pub const Post = sys_root.Post;
pub const UnmarshalTaskResult = sys_root.UnmarshalTaskResult;
pub const unmarshalTask = sys_root.unmarshalTask;

pub const exec = @import("exec/root.zig");

// `harness` is the WASM syscall bridge (src/exec/wasm/harness.zig). It is
// guarded by a comptime check that only permits wasm targets, so re-export it
// conditionally: on non-wasm builds the import is never analyzed (the comptime
// guard never fires), and consumers reach it as `@import("sys").harness`.
pub const harness = if (builtin.cpu.arch == .wasm32 or builtin.cpu.arch == .wasm64)
    @import("exec/wasm/harness.zig")
else
    struct {};

test {
    _ = @import("sys/root.zig");
    _ = @import("exec/root.zig");

    std.testing.refAllDecls(@This());
}
