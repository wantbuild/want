const std = @import("std");
const stores = @import("stores");
const values = @import("values.zig");
const print = @import("print.zig");

fn expectPrint(alloc: std.mem.Allocator, store: *stores.Mem, av: values.AnyValue, expected: []const u8) !void {
    var sw = std.Io.Writer.Allocating.init(alloc);
    defer sw.deinit();
    const w = &sw.writer;
    try print.AnyValue(w, std.testing.io, alloc, store.ro(), av);
    const got = try sw.toOwnedSlice();
    defer alloc.free(got);
    try std.testing.expectEqualStrings(expected, got);
}

test "print: integer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const av = try values.AnyValue.init(u8, std.testing.io, store.wo(), @as(u8, 42));
    try expectPrint(alloc, &store, av, "42");
}

test "print: string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const s = try values.String.init(std.testing.io, store.wo(), "hello");
    const av = try values.AnyValue.init(values.String, std.testing.io, store.wo(), s);
    try expectPrint(alloc, &store, av, "\"hello\"");
}

test "print: product of strings (a failure)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    const P = values.Product(&.{ values.String, values.String, values.String });
    var p: P = undefined;
    @field(p.data, "0") = try values.String.init(std.testing.io, store.wo(), "NoMain");
    @field(p.data, "1") = try values.String.init(std.testing.io, store.wo(), "module has no (main ...)");
    @field(p.data, "2") = try values.String.init(std.testing.io, store.wo(), "at app.sp:3");

    const av = try values.AnyValue.init(P, std.testing.io, store.wo(), p);
    try expectPrint(alloc, &store, av,
        \\{
        \\  0: "NoMain",
        \\  1: "module has no (main ...)",
        \\  2: "at app.sp:3"
        \\}
    );
}

test "print: array of integers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const av = try values.AnyValue.init([3]u16, std.testing.io, store.wo(), .{ 1, 2, 3 });
    try expectPrint(alloc, &store, av,
        \\[
        \\  1,
        \\  2,
        \\  3
        \\]
    );
}

test "print: list of integers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const l = try values.List(u16).init(std.testing.io, store.wo(), &.{ 1, 2, 3 });
    const av = try values.AnyValue.init(values.List(u16), std.testing.io, store.wo(), l);
    try expectPrint(alloc, &store, av, "[1, 2, 3]");
}

test "print: bit-packed list of narrow elements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const l = try values.List(u3).initPacked(std.testing.io, alloc, store.wo(), &.{ 1, 2, 3, 4, 5 });
    const av = try values.AnyValue.init(values.List(u3), std.testing.io, store.wo(), l);
    try expectPrint(alloc, &store, av, "[1, 2, 3, 4, 5]");
}

fn expectLog(alloc: std.mem.Allocator, av: values.AnyValue, expected: []const u8) !void {
    var sw = std.Io.Writer.Allocating.init(alloc);
    defer sw.deinit();
    const w = &sw.writer;
    try print.AnyValueLog(w, av);
    const got = try sw.toOwnedSlice();
    defer alloc.free(got);
    try std.testing.expectEqualStrings(expected, got);
}

test "print: AnyValueLog compact form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const av = try values.AnyValue.init(u8, std.testing.io, store.wo(), @as(u8, 42));
    const expected = try std.fmt.allocPrint(alloc, "AnyValue{{@{x}, @{x}, ARRAY}}", .{ av.ref.cid, av._type.ref.cid });
    defer alloc.free(expected);
    try expectLog(alloc, av, expected);
}

test "print: StringLog double quotes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var sw = std.Io.Writer.Allocating.init(alloc);
    defer sw.deinit();
    try print.StringLog(&sw.writer, "hello\nworld");
    const got = try sw.toOwnedSlice();
    defer alloc.free(got);
    try std.testing.expectEqualStrings("\"hello\\nworld\"", got);
}
