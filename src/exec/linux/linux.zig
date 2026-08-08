const std = @import("std");
const sys = @import("../../sys/root.zig");
const stores = @import("stores");
const myc = @import("mycelium");

pub const MountConfig = @import("config.zig").MountConfig;
pub const NetworkConfig = @import("config.zig").NetworkConfig;
pub const ContainerConfig = @import("config.zig").ContainerConfig;

pub const Executor = struct {
    pub fn init() Executor {
        .{};
    }

    pub fn execute(io: std.Io, dir: std.Io.Dir, task: sys.Task) myc.AnyValue {
        _ = io;
        _ = task;
        _ = dir;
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
pub fn unmarshalTask(s: stores.RO, x: sys.Task) !Task {
    _ = x;
    _ = s;
}
