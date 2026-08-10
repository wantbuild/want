const std = @import("std");
const rl = @import("raylib");
const framectx = @import("../framectx.zig");
const root = @import("root.zig");

pub const Entry = struct {
    key: framectx.Key,
    description: []const u8,
    action: root.Action,
};

pub const State = struct {
    to_close: []const u8,
    entries: []const Entry,

    pub fn init(to_close: []const u8, entries: []const Entry) State {
        return .{
            .to_close = to_close,
            .entries = entries,
        };
    }

    pub fn deinit(self: *State) void {
        _ = self;
    }

    pub fn draw(self: *State, ctx: framectx.FrameCtx) void {
        const size = ctx.size();
        const pw = size.x * 0.6;
        const ph = size.y * 0.6;
        const px = (size.x - pw) * 0.5;
        const py = (size.y - ph) * 0.5;

        const rec = rl.Rectangle{
            .x = px,
            .y = py,
            .width = pw,
            .height = ph,
        };

        // Semi-transparent black background
        rl.drawRectangleRounded(rec, 0.1, 16, rl.Color.init(0, 0, 0, 170)); // 170 is approx 0xAA

        // Animated alpha for text and border
        const alpha = @as(f32, @floatCast(0.50 + 0.30 * @sin(ctx.time * 1.25)));
        const alpha_u8: u8 = @intFromFloat(alpha * 255.0);
        const anim_color = rl.Color.init(255, 255, 255, alpha_u8);

        // White border
        rl.drawRectangleRoundedLinesEx(rec, 0.1, 16, 2.0, anim_color);

        ctx.setFontScale(1.5);
        const line_h = ctx.lineHeight();
        
        // Draw entries
        const total_entries_h = @as(f32, @floatFromInt(self.entries.len)) * line_h;
        const start_y = py + (ph - total_entries_h) * 0.5 - 20.0; // Slightly above center

        for (self.entries, 0..) |entry, i| {
            var buf: [128]u8 = undefined;
            const key_name = @tagName(entry.key);
            
            var key_upper: [32]u8 = undefined;
            const key_upper_len = @min(key_name.len, key_upper.len);
            for (key_name[0..key_upper_len], 0..) |c, j| {
                key_upper[j] = std.ascii.toUpper(c);
            }

            const text = std.fmt.bufPrint(&buf, "{s} - {s}", .{ key_upper[0..key_upper_len], entry.description }) catch "Error";
            const text_size = ctx.textSize(text);
            const text_x = px + (pw - text_size.x) * 0.5;
            const text_y = start_y + @as(f32, @floatFromInt(i)) * line_h;
            ctx.textAlpha(text_x, text_y, text, 1.0);
        }
        ctx.setFontScale(1.0);

        // Draw close instruction at bottom
        var close_buf: [128]u8 = undefined;
        const close_text = std.fmt.bufPrint(&close_buf, "press {s} to close", .{self.to_close}) catch "press to close";
        const close_size = ctx.textSize(close_text);
        const close_x = px + (pw - close_size.x) * 0.5;
        const close_y = py + ph - close_size.y - 20.0;
        ctx.textAlpha(close_x, close_y, close_text, alpha);
    }
};
