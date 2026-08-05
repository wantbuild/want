const std = @import("std");
const framectx = @import("../framectx.zig");
const job = @import("job.zig");
const wantfs = @import("../../wantfs.zig");
const sys = @import("../../sys/root.zig");

const Output = @This();

pub fn draw(
    _: *Output,
    alloc: std.mem.Allocator,
    io: std.Io,
    pipelines: *const std.AutoHashMapUnmanaged(*sys.WorkTree, *sys.Pipeline),
    ctx: framectx.FrameCtx,
) void {
    var y: f32 = 8;
    const line_h = ctx.lineHeight();
    const pad: f32 = 10;
    const section_gap: f32 = 8;
    const row_gap: f32 = 4;
    const label_x: f32 = 10;
    const value_x: f32 = 180;

    var it = pipelines.iterator();
    while (it.next()) |entry| {
        const wt = entry.key_ptr.*;
        const pipeline = entry.value_ptr.*;

        var query = pipeline.getQuery(alloc) catch continue;
        defer query.deinit(alloc);

        var query_writer: std.Io.Writer.Allocating = .init(alloc);
        defer query_writer.deinit();
        writePathSetPretty(&query_writer.writer, query, 0) catch continue;
        const query_text = query_writer.written();

        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const wt_path = blk: {
            const n = std.Io.Dir.realPath(wt.dir, io, &path_buf) catch break :blk "<unknown>";
            break :blk path_buf[0..n];
        };

        const last_spawned = pipeline.latest_spawned_job();
        const last_done = pipeline.latest_done_job();
        const last_successful = pipeline.latest_job();

        const query_line_count = lineCount(query_text);

        const title_y = y + pad;
        const row1_y = title_y + line_h + section_gap;
        const row2_y = row1_y + line_h + row_gap;
        const row3_y = row2_y + line_h + row_gap;
        const query_label_y = row3_y + line_h + section_gap;
        const header_h = (query_label_y - y) + line_h + 6;

        const query_start_y = y + header_h + 6;
        const body_h = @as(f32, @floatFromInt(query_line_count)) * line_h + 12;
        const card_h = header_h + body_h;

        const card_x: f32 = 8;
        const card_w = @max(ctx.size().x - 16, 120);
        const card_bg: framectx.U32 = 0xFF2B2B2B;
        const header_bg: framectx.U32 = 0xFF3A3A3A;

        ctx.rectFilled(card_x, y, card_w, card_h, card_bg);
        ctx.rectFilled(card_x, y, card_w, header_h, header_bg);

        ctx.textEx(card_x + label_x, title_y, wt_path);

        ctx.text(card_x + label_x, row1_y, "Last spawned:");
        if (last_spawned) |id| {
            const spawned_ctx = ctx.transform(.{ .x = card_x + value_x, .y = row1_y });
            job.drawRootJobID(spawned_ctx, io, id);
        } else {
            ctx.text(card_x + value_x, row1_y, "<none>");
        }

        ctx.text(card_x + label_x, row2_y, "Last done:");
        if (last_done) |id| {
            const done_ctx = ctx.transform(.{ .x = card_x + value_x, .y = row2_y });
            job.drawRootJobID(done_ctx, io, id);
        } else {
            ctx.text(card_x + value_x, row2_y, "<none>");
        }

        ctx.text(card_x + label_x, row3_y, "Last success:");
        if (last_successful) |id| {
            const success_ctx = ctx.transform(.{ .x = card_x + value_x, .y = row3_y });
            job.drawRootJobID(success_ctx, io, id);
        } else {
            ctx.text(card_x + value_x, row3_y, "<none>");
        }

        ctx.text(card_x + label_x, query_label_y, "Query:");

        var line_it = std.mem.splitScalar(u8, query_text, '\n');
        var row: usize = 0;
        while (line_it.next()) |line| {
            ctx.textEx(
                card_x + label_x,
                query_start_y + @as(f32, @floatFromInt(row)) * line_h,
                line,
            );
            row += 1;
        }

        y += card_h + 10;
    }
}

fn lineCount(s: []const u8) usize {
    if (s.len == 0) return 1;
    var n: usize = 1;
    for (s) |ch| {
        if (ch == '\n') n += 1;
    }
    return n;
}

fn writeIndent(writer: *std.Io.Writer, n: usize) !void {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        try writer.writeByte(' ');
    }
}

fn writePathSetPretty(writer: *std.Io.Writer, set: wantfs.PathSet, indent: usize) anyerror!void {
    switch (set) {
        .empty => try writer.writeAll("(empty)"),
        .unit => |p| try writer.print("(unit \"{s}\")", .{p}),
        .prefix => |p| try writer.print("(prefix \"{s}\")", .{p}),
        .suffix => |p| try writer.print("(suffix \"{s}\")", .{p}),
        .NOT => |child| {
            try writer.writeAll("(NOT\n");
            try writeIndent(writer, indent + 2);
            try writePathSetPretty(writer, child.*, indent + 2);
            try writer.writeByte('\n');
            try writeIndent(writer, indent);
            try writer.writeByte(')');
        },
        .AND => |children| try writePathSetList(writer, "AND", children, indent),
        .OR => |children| try writePathSetList(writer, "OR", children, indent),
    }
}

fn writePathSetList(writer: *std.Io.Writer, label: []const u8, children: []const wantfs.PathSet, indent: usize) anyerror!void {
    try writer.print("({s} [", .{label});
    if (children.len == 0) {
        try writer.writeAll("])");
        return;
    }
    try writer.writeByte('\n');
    for (children, 0..) |child, i| {
        try writeIndent(writer, indent + 2);
        try writePathSetPretty(writer, child, indent + 2);
        if (i + 1 < children.len) try writer.writeByte(',');
        try writer.writeByte('\n');
    }
    try writeIndent(writer, indent);
    try writer.writeAll("])");
}
