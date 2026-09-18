const std = @import("std");
const spore = @import("root.zig");

test "parse/print roundtrip table" {
    const allocator = std.testing.allocator;
    var parser = spore.Parser.init(std.heap.ArenaAllocator.init(allocator));
    defer parser.deinit();

    const cases = [_][]const u8{
        "",
        "alpha",
        "alpha.beta",
        "42",
        "\"hello\"",
        "#eval",
        "#macro",
        "#add",
        "#closure",
        "#proc",
        "#Struct",
        "#TaggedUnion",
        "[]",
        "{}",
        "{a b}",
        "{a, b}",
        "{x = 1 y = 2 (f x y)}",
        "{key: value}",
        "()",
        "\\() Unit {}",
        "\\(a: B32, b: B32) B32 {(bits.addB32 a b)}",
        "@0000000000000000000000000000000000000000000000000000000000000000",
        "\n\n",
        "// note\n",
    };

    for (cases) |source| {
        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
        defer diags.deinit();
        const ast = try parser.parseStr(source, &diags);
        try std.testing.expectEqual(@as(usize, 0), diags.count());

        var out1: std.Io.Writer.Allocating = .init(allocator);
        defer out1.deinit();
        try spore.printAST(&out1.writer, ast);
        try std.testing.expectEqualStrings(source, out1.written());

        const ast2 = try parser.parseStr(out1.written(), &diags);

        var out2: std.Io.Writer.Allocating = .init(allocator);
        defer out2.deinit();
        try spore.printAST(&out2.writer, ast2);
        try std.testing.expectEqualStrings(source, out2.written());
    }
}
