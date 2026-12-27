const std = @import("std");
const sys = @import("sys");

/// stdlib_cache_names are the persistent cache volumes the standard library
/// requests by name through `build.cache` / `job.cache`. Host setup registers
/// all of them on the System before a job can run, so a job request only
/// resolves an existing capability and can never add one.
const stdlib_cache_names = [_][]const u8{
    "zig",
    "zig-local",
    "zig-global",
    "go",
    "python-uv",
    "rust-target",
    "crosvm-target",
};

/// registerStdlibCachePorts installs every cache capability the standard
/// library uses. It is idempotent, so commands that build and commands that
/// run Spore programs can both call it.
pub fn registerStdlibCachePorts(system: *sys.System) !void {
    for (stdlib_cache_names) |name| {
        _ = try system.add_port(.{ .cache = name });
    }
}

test "standard library cache ports resolve after registration" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try @import("exec").Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    try registerStdlibCachePorts(&system);
    // Calling it again is harmless (the tokens are interned by name).
    try registerStdlibCachePorts(&system);
    for (stdlib_cache_names) |name| {
        const port = system.findCachePort(name) orelse return error.UnknownPort;
        const cap = system.get_port(port) orelse return error.UnknownPort;
        try std.testing.expectEqualStrings(name, cap.cache);
    }
}
