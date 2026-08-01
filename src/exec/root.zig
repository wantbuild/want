const ExecModule = struct {
    module: type,
};

const exec_modules = [_]ExecModule{
    .{ .module = @import("wantvm.zig") },
};

pub const Task = buildTaskType(exec_modules[0..]);
pub const Executors = buildExecutorsType(exec_modules[0..]);

fn buildTaskType(comptime modules: []const ExecModule) type {
    if (modules.len == 0) {
        @compileError("src/exec requires at least one module exposing Task");
    }

    comptime var out: type = modules[0].module.Task;
    inline for (modules[1..]) |mod| {
        out = union(enum) {
            left: out,
            right: mod.module.Task,
        };
    }
    return out;
}

fn buildExecutorsType(comptime modules: []const ExecModule) type {
    if (modules.len == 0) {
        @compileError("src/exec requires at least one module exposing Executor");
    }

    comptime var out: type = modules[0].module.Executor;
    inline for (modules[1..]) |mod| {
        out = struct {
            left: out = .{},
            right: mod.module.Executor = .{},
        };
    }
    return out;
}
