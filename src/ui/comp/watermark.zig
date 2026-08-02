const c = @import("c");
const region = @import("../region.zig");

pub fn render(r: region.Region, text: [*c]const u8, alpha: f32) void {
    c.ImGui_SetWindowFontScale(2.0);
    const text_size = c.ImGui_CalcTextSize(text);
    const cx = r.x + (r.w - text_size.x) * 0.5;
    const cy = r.y + (r.h - text_size.y) * 0.5;
    c.ImGui_SetCursorScreenPos(.{ .x = cx, .y = cy });
    c.ImGui_PushStyleColorImVec4(c.ImGuiCol_Text, .{ .x = 0.5, .y = 0.5, .z = 0.5, .w = alpha });
    c.ImGui_TextUnformatted(text);
    c.ImGui_PopStyleColor();
    c.ImGui_SetWindowFontScale(1.0);
}