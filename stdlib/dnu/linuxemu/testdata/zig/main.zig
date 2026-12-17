const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const out_path: []const u8 = if (args.len >= 2) args[1] else "/out/run.txt";

    var out = try std.Io.Dir.createFileAbsolute(init.io, out_path, .{ .truncate = true });
    defer out.close(init.io);
    try out.writeStreamingAll(init.io, "hello from linuxemu zig\n");
}

test "basic arithmetic" {
    try std.testing.expectEqual(@as(u32, 42), 6 * 7);
}

test "threads run and join" {
    const Counter = struct {
        hits: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        fn run(self: *@This()) void {
            _ = self.hits.fetchAdd(1, .seq_cst);
        }
    };

    var counter: Counter = .{};
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Counter.run, .{&counter});
    }
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u32, 4), counter.hits.load(.seq_cst));
}

test "symlink resolution and shell child" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "target.txt", .data = "symlink ok\n" });
    try tmp.dir.symLink(std.testing.io, "target.txt", "link.txt", .{});
    const data = try tmp.dir.readFileAlloc(std.testing.io, "link.txt", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("symlink ok\n", data);

    const res = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "printf shell-ok" },
    });
    defer std.testing.allocator.free(res.stdout);
    defer std.testing.allocator.free(res.stderr);
    try std.testing.expect(res.term.success());
    try std.testing.expectEqualStrings("shell-ok", res.stdout);

}
