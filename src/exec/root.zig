const ExecImpl = struct {
    module: type,
};

const exec_modules = [_]ExecImpl{
    .{ .module = @import("linux/linux.zig") },
    .{ .module = @import("wasm/wasm.zig") },
};

pub const Executors = buildExecutorsType(exec_modules[0..]);

fn buildExecutorsType(comptime modules: []const ExecImpl) type {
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

test {
    _ = @import("wasm/wasm.zig");
    _ = @import("linux/linux.zig");
    _ = @import("mvm/mvm.zig");
}
