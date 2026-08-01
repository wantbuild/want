const std = @import("std");
const spore = @import("root.zig");

var noop_data: u8 = 0;

fn noopImport(data: *anyopaque, io: std.Io, pkgpath: []const u8) anyerror!spore.Package {
    _ = data;
    _ = io;
    _ = pkgpath;
    return &[_]spore.File{};
}

const noop_source = spore.ImportSource{ .data = @ptrCast(&noop_data), .func = noopImport, .io = undefined };

test "compiler empty package" {
    const allocator = std.testing.allocator;
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files: [0]spore.File = .{};
    var output = try compiler.compile(allocator, files[0..]);
    defer output.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 0), output.ast_index.count());
}

test "compiler rejects literals" {
    const allocator = std.testing.allocator;
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "42" },
    };

    try std.testing.expectError(error.ExpectedDirective, compiler.compile(allocator, files[0..]));
}

test "compiler import directive" {
    const allocator = std.testing.allocator;
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "test.sp", .contents = "(import \"foo\" \"bar\")" },
    };

    var output = try compiler.compile(allocator, files[0..]);
    defer output.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 0), output.ast_index.count());
}

test "stdlib strings compiles" {
    const allocator = std.testing.allocator;
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files: [0]spore.File = .{};
    var output = try compiler.compile(allocator, files[0..]);
    defer output.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 0), output.ast_index.count());
}
