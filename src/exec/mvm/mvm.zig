const std = @import("std");
const sys = @import("../../sys/root.zig");
const myc = @import("mycelium");
const stores = @import("stores");
const zigcelium = @import("zigcelium");

// NS is a Namespace.
pub const NS = myc.String;

const identity_cid = blk: {
    @setEvalBranchQuota(2_000_000);
    break :blk stores.hash("mvm.identity");
};

pub const NSEntry = struct {
    key: []const u8,
    value: myc.AnyValue,
};

pub const EntrySpec = struct {
    key: []const u8,
    value: union(enum) {
        /// buildSys adds the build system as a port.
        buildSys,
        /// input adds the Task payload as an AnyValue.
        input,
    },
};

pub const EnvSpec = []const EntrySpec;

pub const Task = struct {
    /// main is a mycelium.Proc[NS, AnyValue]
    main: myc.Proc(myc.String, myc.AnyValue),
    /// env is used to specify the env that is passed to the mvm.
    env: EnvSpec,
};

pub const Executor = struct {
    pub const op_names = [_][]const u8{
        "mvm.run",
        "mvm.identity",
    };

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myc.String)) !void {
        for (op_names) |name| {
            try out.append(try zigcelium.marshal([]const u8, io, s, name));
        }
    }
    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !myc.AnyValue {
        _ = self;
        _ = jc;
        if (task.op_name.ref.cid == identity_cid) {
            return task.input;
        }
        return error.NotImplemented;
    }
};
