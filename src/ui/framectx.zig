const c = @import("c");

const MAX_LABEL = 4096;

pub const Region = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Region, px: f32, py: f32) bool {
        return px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
    }
};

pub const Mouse = enum { up, pressed, held, released };

pub const Col = struct {
    pub const Text = c.ImGuiCol_Text;
    pub const Header = c.ImGuiCol_Header;
    pub const Border = c.ImGuiCol_Border;
    pub const ChildBg = c.ImGuiCol_ChildBg;
};
pub const U32 = c.ImU32;
pub const Vec2 = c.ImVec2;

pub const FrameCtx = struct {
    region: Region,
    mouse: c.ImVec2,
    mouse_state: Mouse,
    time: f64,
    draw_list: *c.ImDrawList,
    style: *c.ImGuiStyle,

    pub fn init() FrameCtx {
        const pos = c.ImGui_GetWindowPos();
        const win_size = c.ImGui_GetWindowSize();
        const mouse_state: Mouse = if (c.ImGui_IsMouseClicked(c.ImGuiMouseButton_Left))
            .pressed
        else if (c.ImGui_IsMouseDown(c.ImGuiMouseButton_Left))
            .held
        else
            .up;
        return .{
            .region = .{ .x = pos.x, .y = pos.y, .w = win_size.x, .h = win_size.y },
            .mouse = c.ImGui_GetMousePos(),
            .mouse_state = mouse_state,
            .time = c.ImGui_GetTime(),
            .draw_list = c.ImGui_GetWindowDrawList(),
            .style = c.ImGui_GetStyle(),
        };
    }

    pub fn transform(self: FrameCtx, offset: c.ImVec2) FrameCtx {
        return .{
            .region = .{
                .x = self.region.x + offset.x,
                .y = self.region.y + offset.y,
                .w = self.region.w,
                .h = self.region.h,
            },
            .mouse = self.mouse,
            .mouse_state = self.mouse_state,
            .time = self.time,
            .draw_list = self.draw_list,
            .style = self.style,
        };
    }

    pub fn transformSized(self: FrameCtx, offset: c.ImVec2, dims: c.ImVec2) FrameCtx {
        return .{
            .region = .{
                .x = self.region.x + offset.x,
                .y = self.region.y + offset.y,
                .w = dims.x,
                .h = dims.y,
            },
            .mouse = self.mouse,
            .mouse_state = self.mouse_state,
            .time = self.time,
            .draw_list = self.draw_list,
            .style = self.style,
        };
    }

    pub fn fontSize(_: FrameCtx) f32 {
        return c.ImGui_GetFontSize();
    }

    pub fn lineHeight(_: FrameCtx) f32 {
        return c.ImGui_GetTextLineHeight();
    }

    pub fn textSize(_: FrameCtx, txt: [*c]const u8) c.ImVec2 {
        return c.ImGui_CalcTextSize(txt);
    }

    pub fn setFontScale(_: FrameCtx, scale: f32) void {
        c.ImGui_SetWindowFontScale(scale);
    }

    pub fn relativeMouse(self: FrameCtx) c.ImVec2 {
        return .{ .x = self.mouse.x - self.region.x, .y = self.mouse.y - self.region.y };
    }

    pub fn size(self: FrameCtx) Vec2 {
        return .{ .x = self.region.w, .y = self.region.h };
    }

    pub fn mouseIn(self: FrameCtx, r: Region) bool {
        if (self.mouse_state != .pressed) return false;
        const rm = self.relativeMouse();
        return r.contains(rm.x, rm.y);
    }

    pub fn mouseOver(self: FrameCtx, r: Region) bool {
        const rm = self.relativeMouse();
        return r.contains(rm.x, rm.y);
    }

    pub fn isKeyPressed(_: FrameCtx, key: c.ImGuiKey, repeat: bool) bool {
        return c.ImGui_IsKeyPressedEx(key, repeat);
    }

    pub fn isChordPressed(_: FrameCtx, chord: c.ImGuiKeyChord) bool {
        return c.ImGui_IsKeyChordPressed(chord);
    }

    pub fn color(_: FrameCtx, idx: c.ImGuiCol) c.ImU32 {
        return c.ImGui_GetColorU32(idx);
    }

    pub fn text(self: FrameCtx, x: f32, y: f32, txt: []const u8) void {
        var buf: [MAX_LABEL]u8 = undefined;
        @memcpy(buf[0..txt.len], txt);
        buf[txt.len] = 0;
        c.ImGui_SetCursorScreenPos(.{ .x = self.region.x + x, .y = self.region.y + y });
        c.ImGui_TextUnformatted(@ptrCast(&buf));
    }

    pub fn textCstr(self: FrameCtx, x: f32, y: f32, txt: [*c]const u8) void {
        c.ImGui_SetCursorScreenPos(.{ .x = self.region.x + x, .y = self.region.y + y });
        c.ImGui_TextUnformatted(txt);
    }

    pub fn textAlpha(self: FrameCtx, x: f32, y: f32, txt: [*c]const u8, alpha: f32) void {
        c.ImGui_PushStyleColorImVec4(c.ImGuiCol_Text, .{ .x = 0.5, .y = 0.5, .z = 0.5, .w = alpha });
        c.ImGui_SetCursorScreenPos(.{ .x = self.region.x + x, .y = self.region.y + y });
        c.ImGui_TextUnformatted(txt);
        c.ImGui_PopStyleColor();
    }

    pub fn textEx(self: FrameCtx, x: f32, y: f32, txt: []const u8) void {
        c.ImGui_SetCursorScreenPos(.{ .x = self.region.x + x, .y = self.region.y + y });
        c.ImGui_TextUnformattedEx(@ptrCast(txt.ptr), @as([*c]const u8, @ptrCast(txt.ptr + txt.len)));
    }

    pub fn rectFilled(self: FrameCtx, x: f32, y: f32, w: f32, h: f32, col: c.ImU32) void {
        c.ImDrawList_AddRectFilled(self.draw_list,
            .{ .x = self.region.x + x, .y = self.region.y + y },
            .{ .x = self.region.x + x + w, .y = self.region.y + y + h },
            col,
        );
    }

    pub fn rectFilledGradient(self: FrameCtx, x: f32, y: f32, w: f32, h: f32, col_tl: c.ImU32, col_tr: c.ImU32, col_br: c.ImU32, col_bl: c.ImU32) void {
        c.ImDrawList_AddRectFilledMultiColor(
            self.draw_list,
            .{ .x = self.region.x + x, .y = self.region.y + y },
            .{ .x = self.region.x + x + w, .y = self.region.y + y + h },
            col_tl,
            col_tr,
            col_br,
            col_bl,
        );
    }

    pub fn triangleFilled(self: FrameCtx, p1: c.ImVec2, p2: c.ImVec2, p3: c.ImVec2, col: c.ImU32) void {
        c.ImDrawList_AddTriangleFilled(self.draw_list,
            .{ .x = self.region.x + p1.x, .y = self.region.y + p1.y },
            .{ .x = self.region.x + p2.x, .y = self.region.y + p2.y },
            .{ .x = self.region.x + p3.x, .y = self.region.y + p3.y },
            col,
        );
    }

    pub fn line(self: FrameCtx, p1: c.ImVec2, p2: c.ImVec2, col: c.ImU32) void {
        c.ImDrawList_AddLine(self.draw_list,
            .{ .x = self.region.x + p1.x, .y = self.region.y + p1.y },
            .{ .x = self.region.x + p2.x, .y = self.region.y + p2.y },
            col,
        );
    }
};
