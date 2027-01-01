pub const Ctx = @import("ctx.zig");

const sys = @import("sys.zig");
pub const System = sys.System;
pub const NATIVE_RUN_OP = sys.NATIVE_RUN_OP;
pub const Config = sys.Config;
pub const Executor = sys.Executor;
pub const Capability = sys.Capability;
pub const http = @import("http.zig");
pub const HTTPClient = http.HTTPClient;
pub const ClientSpec = http.ClientSpec;
pub const FQJobID = sys.FQJobID;
pub const compareFQJobIDs = sys.compareFQJobIDs;

const jobs = @import("job.zig");
pub const LogReader = jobs.LogReader;
pub const LogName = jobs.LogName;
pub const logName = jobs.logName;
pub const Job = jobs.Job;
pub const Task = jobs.Task;
pub const JobInfo = Ctx.JobInfo;
pub const Result = jobs.Result;
pub const DoneRecord = jobs.DoneRecord;

const jobdb = @import("jobdb.zig");
pub const JobDB = jobdb.JobDB;
pub const JobRecord = jobdb.JobRecord;

const rsc = @import("resource.zig");
pub const Resource = rsc.Resource;
pub const Cost = rsc.Cost;
pub const ResourceSet = rsc.ResourceSet;
pub const hostCost = rsc.hostCost;
pub const executorClaim = rsc.executorClaim;
pub const cpu_per_core = rsc.cpu_per_core;
pub const roundCpuQuota = rsc.roundCpuQuota;

pub const Monitor = @import("Monitor.zig");

pub const runtime_options = sys.runtime_options;
pub const testIo = sys.testIo;
pub const testRuntime = sys.testRuntime;
pub const beginShield = sys.beginShield;
pub const endShield = sys.endShield;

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

// unmarshalTask compares task.op_name against each pair's op_name, and on
// the first match unwraps task.input (using `marshaller`, which must annotate
// the pair's type T — structs and tagged unions are annotated by default)
// into T, returning it tagged in a UnmarshalTaskResult(pairs) union. If no
// pair matches, returns error.UnknownOp.
pub fn unmarshalTask(
    comptime pairs: anytype,
    comptime marshaller: zigcelium.Marshaller,
    allocator: std.mem.Allocator,
    io: std.Io,
    s: stores.RO,
    task: Task,
) !UnmarshalTaskResult(pairs) {
    const UResult = UnmarshalTaskResult(pairs);
    // Copy the packed field out before slicing: a pointer into the packed
    // Task cannot coerce to a normal pointer in Zig 0.17.
    const task_op_name = task.op_name;
    const op_name = task_op_name.str();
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
    _ = @import("store.zig");
    _ = @import("gc.zig");
}
