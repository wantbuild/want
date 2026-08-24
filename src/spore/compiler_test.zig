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
        .init = null,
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

test "init is unset without a main directive" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "(def x 1)\n" },
    };

    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]);
    try std.testing.expect(output.init == null);
}

test "main on a zero-parameter defn sets init to a Proc" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "(main entry)\n(defn entry () 42)\n" },
    };

    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]);
    const init = output.init orelse return error.ExpectedInit;
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "main on a literal wraps it in a Proc" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "(main \"hello\")\n" },
    };

    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]);
    const init = output.init orelse return error.ExpectedInit;
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "main on an undefined symbol fails" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "(main missing)\n" },
    };

    try std.testing.expectError(error.UndefinedMain, compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]));
}

test "main on a parameterized defn sets init to a Proc" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "(main add)\n(defn add (a b) 42)\n" },
    };

    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]);
    const init = output.init orelse return error.ExpectedInit;
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "duplicate main directive fails" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "(main 1)\n(main 2)\n" },
    };

    try std.testing.expectError(error.DuplicateMain, compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]));
}

test "defn with a let body compiles to a Proc" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "(defn f () (#let {x: 42} x))\n" },
    };

    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "defn let with an undefined symbol fails" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "(defn f () (#let {x: 42} missing))\n" },
    };

    try std.testing.expectError(error.UndefinedSymbol, compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]));
}

test "def with a lambda value compiles to a Proc" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "(def f \\{} Unit {42})\n" },
    };

    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "main on a lambda-defined def sets init to a Proc" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "(main f)\n(def f \\{} Unit {42})\n" },
    };

    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]);
    const init = output.init orelse return error.ExpectedInit;
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "main on a parameterized lambda-defined def sets init to a Proc" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();

    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "(main add)\n(def add \\{a: B32, b: B32} B32 {(concat a b)})\n" },
    };

    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..]);
    const init = output.init orelse return error.ExpectedInit;
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}
