pub const System = @import("sys.zig").System;
pub const JobQueue = @import("jobqueue.zig").JobQueue;
pub const Job = @import("job.zig").Job;
pub const Task = @import("job.zig").Task;
pub const JobInfo = @import("job.zig").JobInfo;
pub const JobCtx = @import("job.zig").JobCtx;
pub const Result = @import("job.zig").Result;
pub const JobID = @import("job.zig").JobID;
pub const LogReader = @import("job.zig").LogReader;
pub const FQJobID = @import("sys.zig").FQJobID;
pub const Capability = @import("sys.zig").Capability;
pub const Resource = @import("resource.zig").Resource;
pub const Resources = @import("resource.zig").Resources;
pub const ResourceSet = @import("resource.zig").ResourceSet;
pub const systemLimit = @import("resource.zig").systemLimit;
pub const cpu_per_core = @import("resource.zig").cpu_per_core;
pub const roundCpuQuota = @import("resource.zig").roundCpuQuota;

/// exec is the executor module (src/exec/root.zig): the job executors System
/// drives and the shared task marshaller. It is re-exported here so callers
/// reach it as `sys.exec`, as before the module split.
pub const exec = @import("exec");

const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const zigcelium = @import("zigcelium");

// UnmarshalTaskResult builds a tagged union with one variant per pair.
// Each pair is .{ tag_name, op_name, T }: `tag_name` names the union
// field (must be a valid Zig identifier), `op_name` is the string
// compared against `task.op_name` at runtime, and `T` is the type
// passed to `myc.unwrapAnyValue`.
pub fn UnmarshalTaskResult(comptime pairs: anytype) type {
    const N = pairs.len;
    var field_names: [N][]const u8 = undefined;
    var field_types: [N]type = undefined;
    inline for (pairs, 0..) |p, i| {
        field_names[i] = p[0];
        field_types[i] = p[2];
    }
    const IntTag = std.math.IntFittingRange(0, if (N == 0) 0 else N - 1);
    const Tag = @Enum(IntTag, .exhaustive, &field_names, &std.simd.iota(IntTag, N));
    return @Union(.auto, Tag, &field_names, &field_types, &@splat(.{}));
}

// unmarshalTask materializes task.op_name via myc.readString, compares it
// against each pair's op_name, and on the first match unwraps task.input
// (using `marshaller`, which must annotate the pair's type T — structs and
// tagged unions are annotated by default) into T, returning it tagged in a
// UnmarshalTaskResult(pairs) union. If no pair matches, returns
// error.UnknownOp.
pub fn unmarshalTask(
    comptime pairs: anytype,
    comptime marshaller: zigcelium.Marshaller,
    allocator: std.mem.Allocator,
    io: std.Io,
    s: stores.RO,
    task: Task,
) !UnmarshalTaskResult(pairs) {
    const UResult = UnmarshalTaskResult(pairs);
    var op_name_buf: [128]u8 = undefined;
    const op_name_len = try myc.readString(io, s, task.op_name, &op_name_buf);
    const op_name = op_name_buf[0..op_name_len];
    inline for (pairs) |p| {
        if (std.mem.eql(u8, op_name, p[1])) {
            const T = p[2];
            const v = try marshaller.unwrapAnyValue(T, io, allocator, s, task.input);
            return @unionInit(UResult, p[0], v);
        }
    }
    return error.UnknownOp;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("test.zig");
    _ = @import("resource.zig");
    _ = @import("jobqueue.zig");
}
