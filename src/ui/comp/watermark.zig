const c = @import("c");
const framectx = @import("../framectx.zig");

pub fn draw(ctx: framectx.FrameCtx, r: framectx.Region, text: [*c]const u8, alpha: f32) void {
    c.ImGui_SetWindowFontScale(2.0);
    const text_size = c.ImGui_CalcTextSize(text);
    const cx = r.x + (r.w - text_size.x) * 0.5;
    const cy = r.y + (r.h - text_size.y) * 0.5;
    ctx.textAlpha(cx, cy, text, alpha);
    c.ImGui_SetWindowFontScale(1.0);
}