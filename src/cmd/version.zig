//! version implements `want version`: it prints the Zig compiler version and
//! the Git revision metadata embedded into the binary when it is built by
//! `want build-git` (see build/execs.want and build_metadata.txt).

const std = @import("std");
const builtin = @import("builtin");

/// metadata_text is the build metadata embedded into this binary. Workspace
/// builds keep the checked-in placeholder; build/execs.want overlays a
/// generated file carrying the revision's commit, refs, and tags.
const metadata_text = @embedFile("build_metadata.txt");

pub fn run(io: std.Io) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const w = &stdout_file_writer.interface;

    try w.print("zig: {s}\n", .{builtin.zig_version_string});

    if (lineValue(metadata_text, "commit ")) |raw_commit| {
        // GitInfo stores a SHA-1 object ID in the low 160 bits of its u256,
        // so the full rendering is 64 hex digits with 12 leading zero bytes.
        // Trim that zero padding to the canonical 40-digit SHA-1 form.
        const commit = if (raw_commit.len == 64 and
            std.mem.eql(u8, raw_commit[0..24], "000000000000000000000000"))
            raw_commit[24..64]
        else
            raw_commit;
        try w.writeAll("git:\n");
        try w.print("  commit_id: {s}\n", .{commit});
        try printSection(w, metadata_text, "ref ", "refs", "  ", "    ");
    } else {
        try w.writeAll("git: unknown\n");
    }
    try w.flush();
}

/// lineValue returns the trimmed value of the first line starting with
/// `prefix`, or null when no such non-empty line exists.
fn lineValue(text: []const u8, prefix: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const value = std.mem.trim(u8, line[prefix.len..], " \t\r");
        if (value.len > 0) return value;
    }
    return null;
}

/// printSection writes `<title_indent><title>:` followed by one
/// `<value_indent>`-prefixed value per line starting with `prefix`. It omits
/// the section entirely when there are none.
fn printSection(w: *std.Io.Writer, text: []const u8, prefix: []const u8, title: []const u8, title_indent: []const u8, value_indent: []const u8) !void {
    var wrote_header = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const value = std.mem.trim(u8, line[prefix.len..], " \t\r");
        if (value.len == 0) continue;
        if (!wrote_header) {
            try w.print("{s}{s}:\n", .{ title_indent, title });
            wrote_header = true;
        }
        try w.print("{s}{s}\n", .{ value_indent, value });
    }
}

test "version metadata lines" {
    const text =
        \\commit abcdef
        \\ref refs/heads/main
        \\ref refs/remotes/origin/main
        \\tag v1
        \\
    ;
    try std.testing.expectEqualStrings("abcdef", lineValue(text, "commit ").?);
    try std.testing.expect(lineValue(text, "missing ") == null);
    try printSectionExpect(text, "ref ", "refs", "  ", "    ", "  refs:\n    refs/heads/main\n    refs/remotes/origin/main\n");
    try printSectionExpect("commit abcdef\n", "ref ", "refs", "  ", "    ", "");
}

fn printSectionExpect(text: []const u8, prefix: []const u8, title: []const u8, title_indent: []const u8, value_indent: []const u8, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try printSection(&out.writer, text, prefix, title, title_indent, value_indent);
    try std.testing.expectEqualStrings(expected, out.written());
}
