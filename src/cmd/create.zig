//! create.zig implements `want create <path>`: write an empty templated
//! planning file. A path ending in `.want` gets the unit template (one target
//! that produces an empty directory); a path ending in `.wants` gets the multi
//! template (a valid file with no targets). The templates carry no comments
//! and are already in the formatter's canonical form.
const std = @import("std");

/// DEFAULT_WANT is the unit-file template. `.input = []` declares no
/// dependencies, and `.do` returns build.emptyDir, so the target produces an
/// empty directory at the path derived from the file's name.
const DEFAULT_WANT =
    "build = (#import \"want:build\")\n" ++
    "\n" ++
    ".input = []\n" ++
    ".do    = \\(ctx: build.Ctx) build.FS {\n" ++
    "\t(build.emptyDir ctx.jobs)\n" ++
    "}\n";

/// DEFAULT_WANTS is the multi-file template: `.targets = []` declares no
/// targets, so the file is valid but builds nothing.
const DEFAULT_WANTS = ".targets = []\n";

/// Kind is the planning-file kind a path's extension selects.
const Kind = enum { unit, multi };

/// classify returns the template kind a path selects, or null when the path
/// does not end in `.want` or `.wants`. `.wants` is checked first because
/// `.want` is a prefix of it.
fn classify(path: []const u8) ?Kind {
    if (std.mem.endsWith(u8, path, ".wants")) return .multi;
    if (std.mem.endsWith(u8, path, ".want")) return .unit;
    return null;
}

/// run writes the template selected by path's extension into dir. The parent
/// directory is created when missing; an existing file is never overwritten
/// and reports error.PathAlreadyExists.
pub fn run(io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
    if (path.len == 0) return error.EmptyPath;
    const kind = classify(path) orelse return error.UnknownExtension;
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len != 0) try dir.createDirPath(io, parent);
    }
    const text = switch (kind) {
        .unit => DEFAULT_WANT,
        .multi => DEFAULT_WANTS,
    };
    try dir.writeFile(io, .{ .sub_path = path, .data = text, .flags = .{ .exclusive = true } });
}

test "classify selects a kind by extension and rejects the rest" {
    try std.testing.expectEqual(Kind.unit, classify("hello_world.want").?);
    try std.testing.expectEqual(Kind.multi, classify("hello_world.wants").?);
    try std.testing.expect(classify("hello_world") == null);
    try std.testing.expect(classify("hello_world.want.txt") == null);
    try std.testing.expect(classify("") == null);
}

test "create writes the unit and multi templates" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try run(io, tmp.dir, "hello_world.want");
    const want_text = try tmp.dir.readFileAlloc(io, "hello_world.want", alloc, .unlimited);
    defer alloc.free(want_text);
    try std.testing.expectEqualStrings(DEFAULT_WANT, want_text);

    // A nested path creates its parent directories.
    try run(io, tmp.dir, "sub/hello_world.wants");
    const wants_text = try tmp.dir.readFileAlloc(io, "sub/hello_world.wants", alloc, .unlimited);
    defer alloc.free(wants_text);
    try std.testing.expectEqualStrings(DEFAULT_WANTS, wants_text);
}

test "create rejects empty and unknown-extension paths" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try std.testing.expectError(error.EmptyPath, run(io, tmp.dir, ""));
    try std.testing.expectError(error.UnknownExtension, run(io, tmp.dir, "hello_world"));
    try std.testing.expectError(error.UnknownExtension, run(io, tmp.dir, "hello_world.want.txt"));
}

test "create refuses to overwrite an existing file" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "hello_world.want", .data = "existing\n" });
    try std.testing.expectError(error.PathAlreadyExists, run(io, tmp.dir, "hello_world.want"));

    const text = try tmp.dir.readFileAlloc(io, "hello_world.want", alloc, .unlimited);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("existing\n", text);
}

test "the default templates are the formatter's canonical text" {
    const alloc = std.testing.allocator;
    const spore = @import("spore");

    for ([_][]const u8{ DEFAULT_WANT, DEFAULT_WANTS }) |source| {
        var diags: std.ArrayList(spore.Diagnostic) = .empty;
        defer diags.deinit(alloc);

        const formatted = try spore.format.formatSource(alloc, source, &diags);
        defer alloc.free(formatted);
        try std.testing.expectEqualStrings(source, formatted);
    }
}
