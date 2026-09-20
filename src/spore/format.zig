//! format.zig renders Spore source into its canonical text. It is pure (no IO)
//! so the `want sp fmt` and `want fmt` commands can share it and tests can
//! exercise it without a filesystem.
const std = @import("std");
const Parser = @import("parser.zig").Parser;
const Diagnostics = @import("compiler/compiler.zig").Diagnostics;
const print = @import("print.zig");

pub const Error = error{ ParseFailed, OutOfMemory };

/// formatSource parses `source` and returns its canonical rendering, owned by
/// `alloc`. When the source has parse errors they are left in `diags` (owned by
/// the caller) and error.ParseFailed is returned.
pub fn formatSource(alloc: std.mem.Allocator, source: []const u8, diags: *Diagnostics) ![]u8 {
    var parser = Parser.init(std.heap.ArenaAllocator.init(alloc));
    defer parser.deinit();

    const ast = parser.parseStr(source, diags) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ParseFailed,
    };
    if (diags.count() > 0) return error.ParseFailed;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try print.printASTSrc(&out.writer, ast, source);
    return try alloc.dupe(u8, out.written());
}

test "formatSource renders canonical text" {
    const allocator = std.testing.allocator;
    var diags = Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();

    const got = try formatSource(allocator, "x = 1\nyy = 2", &diags);
    defer allocator.free(got);
    try std.testing.expectEqualStrings("x  = 1\nyy = 2\n", got);
}

test "formatSource reports parse errors" {
    const allocator = std.testing.allocator;
    var diags = Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();

    try std.testing.expectError(error.ParseFailed, formatSource(allocator, "(", &diags));
    try std.testing.expect(diags.count() > 0);
}
