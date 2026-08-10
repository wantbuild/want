const sys = @import("../../sys/root.zig");
const myc = @import("mycelium");

// NS is a Namespace.
pub const NS = myc.List;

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
    main: myc.Proc,
    /// env is used to specify the env that is passed to the mvm.
    env: EnvSpec,
};

pub const Executor = struct {
    pub fn exec(jc: sys.JobCtx, task: sys.Task) !myc.AnyValue {
        _ = jc;
        _ = task;
    }
};
