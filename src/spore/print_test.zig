const std = @import("std");
const spore = @import("root.zig");

test "parse/print roundtrip table" {
    const allocator = std.testing.allocator;
    var parser = spore.Parser.init(allocator);
    defer parser.deinit();

    const cases = [_][]const u8{
        "",
        "alpha",
        "42",
        "\"hello\"",
        "#eval",
        "[]",
        "{}",
        "{a b}",
        "{a, b}",
        "{key: value}",
        "()",
        "\\{} Unit {}",
        "\\{a: B32, b: B32} B32 {(bits.addB32 a b)}",
        "@0000000000000000000000000000000000000000000000000000000000000000",
        "\n\n",
        "// note\n",
    };

    for (cases) |source| {
        var ast = try parser.parseStr(source);
        defer ast.deinit(allocator);

        var out1: std.Io.Writer.Allocating = .init(allocator);
        defer out1.deinit();
        try spore.printAst(&out1.writer, ast);
        try std.testing.expectEqualStrings(source, out1.written());

        var ast2 = try parser.parseStr(out1.written());
        defer ast2.deinit(allocator);

        var out2: std.Io.Writer.Allocating = .init(allocator);
        defer out2.deinit();
        try spore.printAst(&out2.writer, ast2);
        try std.testing.expectEqualStrings(source, out2.written());
    }
}
