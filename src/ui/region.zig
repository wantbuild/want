const c = @import("c");

pub const Region = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn fromChild() Region {
        const pos = c.ImGui_GetWindowPos();
        const size = c.ImGui_GetWindowSize();
        return .{ .x = pos.x, .y = pos.y, .w = size.x, .h = size.y };
    }
};