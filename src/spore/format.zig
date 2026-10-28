//! format.zig renders Spore source into its canonical text. It is pure (no IO)
//! so the `want sp fmt` and `want fmt` commands can share it and tests can
//! exercise it without a filesystem.
const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const Diagnostic = @import("diag.zig").Diagnostic;
const print = @import("print.zig");

pub const Error = error{ ParseFailed, OutOfMemory };

/// formatSource parses `source` and returns its canonical rendering, owned by
/// `alloc`. Parse diagnostics are appended to `diags` (owned by the caller);
/// when there are any, error.ParseFailed is returned.
pub fn formatSource(alloc: std.mem.Allocator, source: []const u8, diags: *std.ArrayList(Diagnostic)) ![]u8 {
    var nodes: std.ArrayList(ast.Node) = .empty;
    defer nodes.deinit(alloc);

    parser.parse(alloc, source, &nodes, diags) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ParseFailed,
    };
    if (diags.items.len > 0) return error.ParseFailed;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try print.printAST(&out.writer, alloc, source, nodes.items, nodes.items[nodes.items.len - 1]);
    return try alloc.dupe(u8, out.written());
}

test "formatSource renders canonical text" {
    const allocator = std.testing.allocator;
    var diags: std.ArrayList(Diagnostic) = .empty;
    defer diags.deinit(allocator);

    const got = try formatSource(allocator, "x = 1\nyy = 2", &diags);
    defer allocator.free(got);
    try std.testing.expectEqualStrings("x  = 1\nyy = 2\n", got);
}

test "formatSource reports parse errors" {
    const allocator = std.testing.allocator;
    var diags: std.ArrayList(Diagnostic) = .empty;
    defer diags.deinit(allocator);

    try std.testing.expectError(error.ParseFailed, formatSource(allocator, "(", &diags));
    try std.testing.expect(diags.items.len > 0);
}
