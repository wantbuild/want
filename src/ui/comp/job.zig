const std = @import("std");
const framectx = @import("../framectx.zig");
const sys = @import("../../sys/root.zig");

const JobStatus = enum { queued, running, done, failed };

const JobInfo = struct {
    id: sys.RootJobID,
    state: JobStatus,
    queue: []const u8,
    task_count: u32,
    elapsed_ms: u32,
};

pub const JobTree = struct {
    info: JobInfo,
    expanded: bool,

    fn height(self: JobTree, ctx: framectx.FrameCtx) f32 {
        const line_h = ctx.lineHeight();
        const title_h = line_h + 10;
        if (!self.expanded) return title_h;
        return title_h + (line_h * 3) + 22;
    }

    pub fn draw(self: JobTree, ctx: framectx.FrameCtx, io: std.Io, is_selected: bool) void {
        const size = ctx.size();
        const card_x: f32 = 8;
        const card_y: f32 = 0;
        const card_w = @max(size.x - 16, 80);
        const title_h: f32 = ctx.lineHeight() + 10;
        const card_h = self.height(ctx);

        const card_bg: framectx.U32 = 0xFF343434;
        const title_bg: framectx.U32 = 0xFF454545;
        const selection_col: framectx.U32 = 0xFFFFFFFF;
        const selection_left_w: f32 = 6;

        ctx.rectFilled(card_x, card_y, card_w, card_h, card_bg);
        ctx.rectFilled(card_x, card_y, card_w, title_h, title_bg);
        if (is_selected) {
            ctx.rectFilled(card_x, card_y, selection_left_w, card_h, selection_col);
            ctx.rectFilled(card_x + selection_left_w, card_y, card_w - selection_left_w, 1, selection_col);
            ctx.rectFilled(card_x + card_w - 1, card_y, 1, card_h, selection_col);
            ctx.rectFilled(card_x + selection_left_w, card_y + card_h - 1, card_w - selection_left_w, 1, selection_col);
        }

        if (self.info.state == .running) {
            const stripe_w: f32 = card_w;
            const travel = card_w + stripe_w;
            const phase = @as(f32, @floatCast(@mod(ctx.time * 560.0, travel)));
            const stripe_x0 = card_x - stripe_w + phase;
            const stripe_x1 = stripe_x0 + stripe_w;
            const card_x0 = card_x;
            const card_x1 = card_x + card_w;
            const peak_x = stripe_x0 + stripe_w * 0.86;

            const col_zero: framectx.U32 = 0x00005A00;
            const col_hi: framectx.U32 = 0xE8F4FFF4;

            drawClippedGradientSegment(ctx, card_x0, card_x1, card_y, title_h, stripe_x0, peak_x, col_zero, col_hi);
            drawClippedGradientSegment(ctx, card_x0, card_x1, card_y, title_h, peak_x, stripe_x1, col_hi, col_zero);
        }

        const id_ctx = ctx.transform(.{ .x = card_x + 10, .y = card_y + 6 });
        drawRootJobID(id_ctx, io, self.info.id);

        if (!self.expanded) return;

        var line1_buf: [96]u8 = undefined;
        const line1 = std.fmt.bufPrint(&line1_buf, "state: {s}   queue: {s}", .{ stateLabel(self.info.state), self.info.queue }) catch "state";
        ctx.text(card_x + 10, card_y + 40, line1);

        var line2_buf: [96]u8 = undefined;
        const line2 = std.fmt.bufPrint(&line2_buf, "tasks: {d}   elapsed: {d}ms", .{ self.info.task_count, self.info.elapsed_ms }) catch "tasks";
        ctx.text(card_x + 10, card_y + 62, line2);

        const line3: []const u8 = "worker: linux-amd64   retry: off";
        ctx.text(card_x + 10, card_y + 84, line3);
    }
};

pub const JobForrest = struct {
    trees: [4]JobTree,
    cursor: ?sys.RootJobID,

    pub const Action = enum {
        cursor_up,
        cursor_down,
        cursor_left,
        cursor_right,
        cursor_toggle,
    };

    pub fn init() JobForrest {
        return .{ .trees = .{
            .{
                .info = .{
                    .id = .{ .created_at = 0x018F_A112_55EE_0901, .random = 0x30D7_BAFE_7721_1001 },
                    .state = .running,
                    .queue = "build",
                    .task_count = 6,
                    .elapsed_ms = 1842,
                },
                .expanded = true,
            },
            .{
                .info = .{
                    .id = .{ .created_at = 0x018F_A112_5601_AA10, .random = 0x4141_1100_7721_2002 },
                    .state = .queued,
                    .queue = "lint",
                    .task_count = 3,
                    .elapsed_ms = 0,
                },
                .expanded = false,
            },
            .{
                .info = .{
                    .id = .{ .created_at = 0x018F_A112_5609_CC20, .random = 0x51A7_2B00_7721_3003 },
                    .state = .done,
                    .queue = "test",
                    .task_count = 12,
                    .elapsed_ms = 7294,
                },
                .expanded = true,
            },
            .{
                .info = .{
                    .id = .{ .created_at = 0x018F_A112_5611_4E31, .random = 0x62BD_1900_7721_4004 },
                    .state = .failed,
                    .queue = "package",
                    .task_count = 4,
                    .elapsed_ms = 901,
                },
                .expanded = false,
            },
        }, .cursor = null };
    }

    pub fn apply(self: *JobForrest, action: Action) void {
        if (self.trees.len == 0) {
            self.cursor = null;
            return;
        }
        if (self.cursor == null) {
            self.cursor = self.trees[0].info.id;
            return;
        }

        const idx = self.cursorIndex() orelse {
            self.cursor = self.trees[0].info.id;
            return;
        };

        switch (action) {
            .cursor_up => {
                if (idx > 0) self.cursor = self.trees[idx - 1].info.id;
            },
            .cursor_down => {
                if (idx + 1 < self.trees.len) self.cursor = self.trees[idx + 1].info.id;
            },
            .cursor_left => {
                self.trees[idx].expanded = false;
            },
            .cursor_right => {
                self.trees[idx].expanded = true;
            },
            .cursor_toggle => {
                self.trees[idx].expanded = !self.trees[idx].expanded;
            },
        }
    }

    pub fn draw(self: *const JobForrest, ctx: framectx.FrameCtx, io: std.Io) void {
        const pad_y: f32 = 8;
        const spacing: f32 = 10;
        const size = ctx.size();
        var y: f32 = pad_y;
        const max_y = size.y - pad_y;
        for (self.trees) |tree| {
            const card_h = tree.height(ctx);
            if (y + card_h > max_y) break;
            const tree_ctx = ctx.transform(.{ .x = 0, .y = y });
            const is_selected = if (self.cursor) |cur| rootJobIDEql(cur, tree.info.id) else false;
            tree.draw(tree_ctx, io, is_selected);
            y += card_h + spacing;
        }
    }

    fn cursorIndex(self: *const JobForrest) ?usize {
        const cur = self.cursor orelse return null;
        for (self.trees, 0..) |tree, i| {
            if (rootJobIDEql(cur, tree.info.id)) return i;
        }
        return null;
    }
};

fn rootJobIDEql(a: sys.RootJobID, b: sys.RootJobID) bool {
    return a.created_at == b.created_at and a.random == b.random;
}

pub fn drawRootJobID(ctx: framectx.FrameCtx, io: std.Io, id: sys.RootJobID) void {
    var buf: [192]u8 = undefined;
    const txt = formatRootJobID(&buf, io, id);
    ctx.textEx(0, 0, txt);
}

fn formatRootJobID(buf: []u8, io: std.Io, id: sys.RootJobID) []const u8 {
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = @intCast(@divTrunc(id.created_at, 1000)) };
    const epoch_day = epoch_seconds.getEpochDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    const year = year_day.year;
    const month = month_day.month.numeric();
    const day = month_day.day_index + 1;
    const hour = day_seconds.getHoursIntoDay();
    const minute = day_seconds.getMinutesIntoHour();
    const second = day_seconds.getSecondsIntoMinute();
    const millisecond = @as(u16, @intCast(@mod(id.created_at, 1000)));

    const now_ms: i128 = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const then_ms: i128 = @intCast(id.created_at);
    const ago_seconds: u64 = if (now_ms > then_ms)
        @intCast(@divTrunc(now_ms - then_ms, 1000))
    else
        0;

    var ago_buf: [48]u8 = undefined;
    const ago = formatTimeAgo(&ago_buf, ago_seconds);

    return std.fmt.bufPrint(
        buf,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3} {x:0>16} ({s})",
        .{ year, month, day, hour, minute, second, millisecond, id.random, ago },
    ) catch "<invalid root job id>";
}

fn formatTimeAgo(buf: []u8, ago_seconds: u64) []const u8 {
    if (ago_seconds < 60) {
        return std.fmt.bufPrint(buf, "{d} seconds ago", .{ago_seconds}) catch "time ago";
    }

    const minutes = @divTrunc(ago_seconds, 60);
    const seconds = @mod(ago_seconds, 60);

    if (ago_seconds < 10 * 60) {
        return std.fmt.bufPrint(buf, "{d} minutes {d} seconds ago", .{ minutes, seconds }) catch "time ago";
    }

    return std.fmt.bufPrint(buf, "{d} minutes ago", .{minutes}) catch "time ago";
}

fn stateLabel(state: JobStatus) []const u8 {
    return switch (state) {
        .queued => "queued",
        .running => "running",
        .done => "done",
        .failed => "failed",
    };
}

fn lerpColor(a: framectx.U32, b: framectx.U32, t_raw: f32) framectx.U32 {
    const t = std.math.clamp(t_raw, 0, 1);

    const a_r: f32 = @floatFromInt((a >> 0) & 0xFF);
    const a_g: f32 = @floatFromInt((a >> 8) & 0xFF);
    const a_b: f32 = @floatFromInt((a >> 16) & 0xFF);
    const a_a: f32 = @floatFromInt((a >> 24) & 0xFF);

    const b_r: f32 = @floatFromInt((b >> 0) & 0xFF);
    const b_g: f32 = @floatFromInt((b >> 8) & 0xFF);
    const b_b: f32 = @floatFromInt((b >> 16) & 0xFF);
    const b_a: f32 = @floatFromInt((b >> 24) & 0xFF);

    const r: u32 = @intFromFloat(a_r + (b_r - a_r) * t);
    const g: u32 = @intFromFloat(a_g + (b_g - a_g) * t);
    const bl: u32 = @intFromFloat(a_b + (b_b - a_b) * t);
    const al: u32 = @intFromFloat(a_a + (b_a - a_a) * t);

    return (al << 24) | (bl << 16) | (g << 8) | r;
}

fn drawClippedGradientSegment(ctx: framectx.FrameCtx, clip_x0: f32, clip_x1: f32, y: f32, h: f32, seg_x0: f32, seg_x1: f32, col0: framectx.U32, col1: framectx.U32) void {
    if (seg_x1 <= seg_x0) return;

    const x0 = @max(clip_x0, seg_x0);
    const x1 = @min(clip_x1, seg_x1);
    if (x1 <= x0) return;

    const t0 = (x0 - seg_x0) / (seg_x1 - seg_x0);
    const t1 = (x1 - seg_x0) / (seg_x1 - seg_x0);
    const c0 = lerpColor(col0, col1, t0);
    const c1 = lerpColor(col0, col1, t1);
    ctx.rectFilledGradient(x0, y, x1 - x0, h, c0, c1, c1, c0);
}
