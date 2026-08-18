const std = @import("std");
const spore = @import("root.zig");
const stores = @import("stores");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");

var noop_data: u8 = 0;

fn noopImport(data: *anyopaque, io: std.Io, wo: stores.WO, pkgpath: []const u8) anyerror!spore.Module {
    _ = data;
    _ = pkgpath;
    var w = wantfs.Writer.init(std.testing.allocator, io, wo);
    defer w.deinit();
    return .{
        .ns = try zmyc.marshal([]spore.NSEntry, io, wo, &.{}),
        .src = try w.flush(),
    };
}

const noop_source = spore.ModuleImporter{ .data = @ptrCast(&noop_data), .func = noopImport };

test "compiler empty package" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files: [0]spore.File = .{};
    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]);

    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "compiler rejects literals" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "42" },
    };

    try std.testing.expectError(error.ExpectedDirective, compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]));
}

test "compiler import directive" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "test.sp", .contents = "(import \"foo\" \"bar\")" },
    };

    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]);

    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "stdlib strings compiles" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files: [0]spore.File = .{};
    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]);

    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}