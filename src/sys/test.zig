const std = @import("std");
const System = @import("sys.zig").System;
const Pipeline = @import("pipeline.zig").Pipeline;

test {
    _ = @import("sys_test.zig");
}

test "system and pipeline init/deinit workflow" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "root.txt", .data = "ok" });

    var system = try System.init(std.testing.allocator, std.testing.io, tmp.dir);
    try system.loadJobs();
    defer system.deinit();

    const wt = try system.addDir(tmp.dir);

    var pipeline: Pipeline = undefined;
    try pipeline.init(&system, wt, std.testing.allocator);
    defer pipeline.deinit();

    try pipeline.setQuery(.empty);
}
