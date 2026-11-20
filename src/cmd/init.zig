//! init.zig implements `want init`: initialize the current directory as a
//! want module by writing the default module config (and the default
//! `.wantignore` when the directory has none).
const std = @import("std");

/// DEFAULT_WANT is the module config `want init` writes. It declares the
/// module's deps: the "want" dep registers the compiled-in want standard
/// library under "want:", so planning files can import "want:build" and
/// friends. The text is the formatter's canonical rendering: indentation is
/// tabs, and a multiline literal cannot carry a tab byte, so this is written
/// as an escaped string. It deliberately omits the optional `.budget` ceiling:
/// an absent `.budget` means no module-level ceiling (the root job's own budget
/// applies), whereas a present all-zero budget would be a zero ceiling and
/// leave the build with no resources.
pub const DEFAULT_WANT =
    ".deps = [\n" ++
    "\t{\"want\", \\(_: Ctx) FS LATEST},\n" ++
    "]\n";

/// DEFAULT_WANTIGNORE is the `.wantignore` `want init` writes when the
/// directory has none: every dotfile (including .git and other VCS metadata)
/// and the common build output directories.
pub const DEFAULT_WANTIGNORE =
    \\.*
    \\zig-out/
    \\zig-cache/
    \\
;

/// run initializes `dir` as a want module. An existing WANT is
/// error.AlreadyAModule: the directory is already a module, and init never
/// overwrites it. A `.wantignore` is written only when the directory has
/// none, so an existing filter is kept.
pub fn run(io: std.Io, dir: std.Io.Dir) !void {
    if (dir.access(io, "WANT", .{})) |_| {
        return error.AlreadyAModule;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    try dir.writeFile(io, .{ .sub_path = "WANT", .data = DEFAULT_WANT });

    if (dir.access(io, ".wantignore", .{})) |_| {
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    try dir.writeFile(io, .{ .sub_path = ".wantignore", .data = DEFAULT_WANTIGNORE });
}

test "want init writes WANT and .wantignore" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try run(io, tmp.dir);

    const want_text = try tmp.dir.readFileAlloc(io, "WANT", alloc, .unlimited);
    defer alloc.free(want_text);
    try std.testing.expectEqualStrings(DEFAULT_WANT, want_text);

    const ignore_text = try tmp.dir.readFileAlloc(io, ".wantignore", alloc, .unlimited);
    defer alloc.free(ignore_text);
    try std.testing.expectEqualStrings(DEFAULT_WANTIGNORE, ignore_text);
}

test "want init refuses an existing WANT" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "WANT", .data = ".deps = []\n" });
    try std.testing.expectError(error.AlreadyAModule, run(io, tmp.dir));

    // The existing config is untouched.
    const alloc = std.testing.allocator;
    const text = try tmp.dir.readFileAlloc(io, "WANT", alloc, .unlimited);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(".deps = []\n", text);
}

test "want init keeps an existing .wantignore" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = ".wantignore", .data = "custom/\n" });
    try run(io, tmp.dir);

    const text = try tmp.dir.readFileAlloc(io, ".wantignore", alloc, .unlimited);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("custom/\n", text);
}

test "the default module config is the formatter's canonical text" {
    const alloc = std.testing.allocator;
    var diags: std.ArrayList(@import("spore").Diagnostic) = .empty;
    defer diags.deinit(alloc);

    const formatted = try @import("spore").format.formatSource(alloc, DEFAULT_WANT, &diags);
    defer alloc.free(formatted);
    try std.testing.expectEqualStrings(DEFAULT_WANT, formatted);
}
