const std = @import("std");
const sys = @import("../../sys/root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");

const MountConfig = @import("config.zig").MountConfig;
const NetworkConfig = @import("config.zig").NetworkConfig;
const ContainerConfig = @import("config.zig").ContainerConfig;
const SpawnConfig = @import("spawn.zig").SpawnConfig;

pub const Executor = struct {
    pub fn init() Executor {
        .{};
    }

    pub const op_names = [_][]const u8{
        "linux.run",
    };

    /// ops writes all the supported operations to out
    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myc.String)) !void {
        for (op_names) |name| {
            try out.append(try zigcelium.marshal([]const u8, io, s, name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !myc.AnyValue {
        _ = self;
        _ = task;
        _ = jc;
        return error.NotImplemented;
    }

    pub fn executeContainer(io: std.Io, dir: std.Io.Dir, task: Task) !void {
        _ = io;
        _ = task;
        _ = dir;
    }
};

const Task = union(enum) {
    asdf: *Task,
};

// unmarshalTask
pub fn unmarshalTask(io: std.Io, s: stores.RO, x: sys.Task) !Task {
    _ = io;
    _ = x;
    _ = s;
    unreachable;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("spawn_test.zig");
}
