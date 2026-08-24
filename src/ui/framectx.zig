const rl = @import("raylib");
const std = @import("std");
const icons = @import("icons.zig");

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

pub const Col = enum { Text, Header, Border, ChildBg };

pub const U32 = u32;
pub const Vec2 = struct {
    x: f32,
    y: f32,
};

pub const Key = enum {
    up,
    down,
    left,
    right,
    space,
    f,
    c,
    i,
    w,
    o,
    j,
    t,
    d,
    y,
    period,
    escape,
    equal,
    minus,
};

pub const KeyChord = struct {
    key: Key,
    ctrl: bool,
};

pub const Style = struct {
    text: U32,
    header: U32,
    border: U32,
    child_bg: U32,

    pub fn init() Style {
        return .{
            .text = packColor(rl.Color.init(225, 233, 228, 255)),
            .header = packColor(rl.Color.init(70, 92, 110, 168)),
            .border = packColor(rl.Color.init(34, 45, 49, 255)),
            .child_bg = packColor(rl.Color.init(43, 56, 60, 255)),
        };
    }
};

var default_style: Style = Style.init();

var base_font_size: f32 = 30.0;
var window_font_scale: f32 = 1.0;
var ui_font: ?rl.Font = null;
var ui_font_medium: ?rl.Font = null;
var ui_font_large: ?rl.Font = null;
var loaded_font_path: ?[:0]const u8 = null;

const ascii_start: i32 = 32;
const ascii_end: i32 = 126;
const ascii_count: usize = @intCast(ascii_end - ascii_start + 1);
const font_codepoint_count: usize = ascii_count + icons.codepoints.len;
const font_codepoints = blk: {
    var cps: [font_codepoint_count]i32 = undefined;
    var i: usize = 0;
    var cp = ascii_start;
    while (cp <= ascii_end) : (cp += 1) {
        cps[i] = cp;
        i += 1;
    }
    for (icons.codepoints) |icon_cp| {
        cps[i] = icon_cp;
        i += 1;
    }
    break :blk cps;
};

pub fn initFont() void {
    if (ui_font != null) return;

    const candidates = [_][:0]const u8{
        "/usr/share/fonts/TTF/IosevkaNerdFont-Regular.ttf",
        "/usr/share/fonts/TTF/IosevkaNerdFontMono-Regular.ttf",
        "/usr/share/fonts/TTF/IosevkaTermNerdFont-Regular.ttf",
        "/usr/share/fonts/TTF/IosevkaTermNerdFontMono-Regular.ttf",
        "/usr/share/fonts/TTF/IosevkaTermSlabNerdFont-Regular.ttf",
        "/usr/share/fonts/TTF/IosevkaTermSlabNerdFontMono-Regular.ttf",
        "/usr/share/fonts/TTF/Iosevka-Regular.ttf",
        "/usr/share/fonts/truetype/iosevka/Iosevka-Regular.ttf",
        "/usr/share/fonts/TTF/Iosevka-Regular.ttf",
        "/usr/share/fonts/iosevka/Iosevka-Regular.ttf",
        "/usr/local/share/fonts/Iosevka-Regular.ttf",
        "/System/Library/Fonts/Iosevka.ttc",
        "/Library/Fonts/Iosevka-Regular.ttf",
        "C:\\Windows\\Fonts\\Iosevka-Regular.ttf",
        "C:\\Windows\\Fonts\\iosevka-regular.ttf",
    };

    for (candidates) |path| {
        if (!rl.fileExists(path)) continue;
        if (!loadFontSet(path)) continue;
        loaded_font_path = path;
        std.log.info("loaded system font: {s}", .{path});
        return;
    }

    std.log.warn("Iosevka not found on system, using raylib default font", .{});
}

pub fn deinitFont() void {
    if (ui_font_large) |font| {
        font.unload();
        ui_font_large = null;
    }
    if (ui_font_medium) |font| {
        font.unload();
        ui_font_medium = null;
    }
    if (ui_font) |font| {
        font.unload();
        ui_font = null;
    }
    loaded_font_path = null;
}

pub fn getBaseFontSize() f32 {
    return base_font_size;
}

pub fn setBaseFontSize(size: f32) void {
    base_font_size = size;
    window_font_scale = 1.0;

    const path = loaded_font_path orelse return;
    unloadFontSet();
    _ = loadFontSet(path);
}

pub const FrameCtx = struct {
    region: Region,
    mouse: Vec2,
    mouse_state: Mouse,
    time: f64,
    style: *const Style,

    pub fn init() FrameCtx {
        const mouse_state: Mouse = if (rl.isMouseButtonPressed(.left))
            .pressed
        else if (rl.isMouseButtonReleased(.left))
            .released
        else if (rl.isMouseButtonDown(.left))
            .held
        else
            .up;
        const mouse = rl.getMousePosition();

        return .{
            .region = .{
                .x = 0,
                .y = 0,
                .w = @floatFromInt(rl.getScreenWidth()),
                .h = @floatFromInt(rl.getScreenHeight()),
            },
            .mouse = .{ .x = mouse.x, .y = mouse.y },
            .mouse_state = mouse_state,
            .time = rl.getTime(),
            .style = &default_style,
        };
    }

    pub fn withStyle(self: FrameCtx, style: *const Style) FrameCtx {
        var next = self;
        next.style = style;
        return next;
    }

    pub fn transform(self: FrameCtx, offset: Vec2) FrameCtx {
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
            .style = self.style,
        };
    }

    pub fn transformSized(self: FrameCtx, offset: Vec2, dims: Vec2) FrameCtx {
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
            .style = self.style,
        };
    }

    pub fn fontSize(_: FrameCtx) f32 {
        return base_font_size * window_font_scale;
    }

    pub fn lineHeight(self: FrameCtx) f32 {
        if (activeFont(self.fontSize())) |af| {
            const probe = rl.measureTextEx(af.font, "Mg", af.size, 0);
            const extra = @max(2.0, af.size * 0.18);
            return probe.y + extra;
        }
        return self.fontSize() + 2;
    }

    pub fn textSize(self: FrameCtx, txt: []const u8) Vec2 {
        var buf: [MAX_LABEL:0]u8 = undefined;
        const n = @min(txt.len, MAX_LABEL - 1);
        @memcpy(buf[0..n], txt[0..n]);
        buf[n] = 0;

        if (activeFont(self.fontSize())) |af| {
            const m = rl.measureTextEx(af.font, buf[0..n :0], af.size, 0);
            return .{ .x = m.x, .y = m.y };
        }

        const w = rl.measureText(buf[0..n :0], @intFromFloat(self.fontSize()));
        return .{ .x = @floatFromInt(w), .y = self.lineHeight() };
    }

    pub fn setFontScale(_: FrameCtx, scale: f32) void {
        window_font_scale = scale;
    }

    pub fn relativeMouse(self: FrameCtx) Vec2 {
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

    pub fn mouseWheelY(_: FrameCtx) f32 {
        return rl.getMouseWheelMove();
    }

    pub fn isKeyPressed(_: FrameCtx, key: Key, repeat: bool) bool {
        const rl_key = toRlKey(key);
        if (repeat) return rl.isKeyPressedRepeat(rl_key) or rl.isKeyPressed(rl_key);
        return rl.isKeyPressed(rl_key);
    }

    pub fn isChordPressed(_: FrameCtx, chord: KeyChord) bool {
        if (chord.ctrl and !(rl.isKeyDown(.left_control) or rl.isKeyDown(.right_control))) {
            return false;
        }
        return rl.isKeyPressed(toRlKey(chord.key));
    }

    pub fn isShiftDown(_: FrameCtx) bool {
        return rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift);
    }

    pub fn color(self: FrameCtx, idx: Col) U32 {
        return switch (idx) {
            .Text => self.style.text,
            .Header => self.style.header,
            .Border => self.style.border,
            .ChildBg => self.style.child_bg,
        };
    }

    pub fn text(self: FrameCtx, x: f32, y: f32, txt: []const u8) void {
        var buf: [MAX_LABEL:0]u8 = undefined;
        const n = @min(txt.len, MAX_LABEL - 1);
        @memcpy(buf[0..n], txt[0..n]);
        buf[n] = 0;
        if (activeFont(self.fontSize())) |af| {
            rl.drawTextEx(af.font, buf[0..n :0], .{ .x = self.region.x + x, .y = self.region.y + y }, af.size, 0, unpackColor(self.color(.Text)));
            return;
        }
        rl.drawText(buf[0..n :0], @intFromFloat(self.region.x + x), @intFromFloat(self.region.y + y), @intFromFloat(self.fontSize()), unpackColor(self.color(.Text)));
    }

    pub fn textCstr(self: FrameCtx, x: f32, y: f32, txt: [*c]const u8) void {
        const s = @as([*:0]const u8, @ptrCast(txt));
        const n = cStringLen(s);
        if (activeFont(self.fontSize())) |af| {
            rl.drawTextEx(af.font, s[0..n :0], .{ .x = self.region.x + x, .y = self.region.y + y }, af.size, 0, unpackColor(self.color(.Text)));
            return;
        }
        rl.drawText(s[0..n :0], @intFromFloat(self.region.x + x), @intFromFloat(self.region.y + y), @intFromFloat(self.fontSize()), unpackColor(self.color(.Text)));
    }

    pub fn textAlpha(self: FrameCtx, x: f32, y: f32, txt: []const u8, alpha: f32) void {
        var buf: [MAX_LABEL:0]u8 = undefined;
        const n = @min(txt.len, MAX_LABEL - 1);
        @memcpy(buf[0..n], txt[0..n]);
        buf[n] = 0;

        const a = @as(u8, @intFromFloat(@max(0, @min(255, alpha * 255.0))));
        if (activeFont(self.fontSize())) |af| {
            rl.drawTextEx(af.font, buf[0..n :0], .{ .x = self.region.x + x, .y = self.region.y + y }, af.size, 0, rl.Color.init(128, 128, 128, a));
            return;
        }
        rl.drawText(buf[0..n :0], @intFromFloat(self.region.x + x), @intFromFloat(self.region.y + y), @intFromFloat(self.fontSize()), rl.Color.init(128, 128, 128, a));
    }

    pub fn textEx(self: FrameCtx, x: f32, y: f32, txt: []const u8) void {
        var buf: [MAX_LABEL:0]u8 = undefined;
        const n = @min(txt.len, MAX_LABEL - 1);
        @memcpy(buf[0..n], txt[0..n]);
        buf[n] = 0;
        if (activeFont(self.fontSize())) |af| {
            rl.drawTextEx(af.font, buf[0..n :0], .{ .x = self.region.x + x, .y = self.region.y + y }, af.size, 0, unpackColor(self.color(.Text)));
            return;
        }
        rl.drawText(buf[0..n :0], @intFromFloat(self.region.x + x), @intFromFloat(self.region.y + y), @intFromFloat(self.fontSize()), unpackColor(self.color(.Text)));
    }

    pub fn rectFilled(self: FrameCtx, x: f32, y: f32, w: f32, h: f32, col: U32) void {
        rl.drawRectangleRec(
            .{ .x = self.region.x + x, .y = self.region.y + y, .width = w, .height = h },
            unpackColor(col),
        );
    }

    pub fn rectFilledGradient(self: FrameCtx, x: f32, y: f32, w: f32, h: f32, col_tl: U32, col_tr: U32, col_br: U32, col_bl: U32) void {
        rl.drawRectangleGradientEx(
            .{ .x = self.region.x + x, .y = self.region.y + y, .width = w, .height = h },
            unpackColor(col_tl),
            unpackColor(col_bl),
            unpackColor(col_br),
            unpackColor(col_tr),
        );
    }

    pub fn triangleFilled(self: FrameCtx, p1: Vec2, p2: Vec2, p3: Vec2, col: U32) void {
        rl.drawTriangle(
            .{ .x = self.region.x + p1.x, .y = self.region.y + p1.y },
            .{ .x = self.region.x + p2.x, .y = self.region.y + p2.y },
            .{ .x = self.region.x + p3.x, .y = self.region.y + p3.y },
            unpackColor(col),
        );
    }

    pub fn line(self: FrameCtx, p1: Vec2, p2: Vec2, col: U32) void {
        rl.drawLineEx(
            .{ .x = self.region.x + p1.x, .y = self.region.y + p1.y },
            .{ .x = self.region.x + p2.x, .y = self.region.y + p2.y },
            1,
            unpackColor(col),
        );
    }

    pub fn beginClip(self: FrameCtx, r: Region) void {
        var next: ClipRect = .{
            .x = @as(i32, @intFromFloat(@floor(self.region.x + r.x))),
            .y = @as(i32, @intFromFloat(@floor(self.region.y + r.y))),
            .w = @max(0, @as(i32, @intFromFloat(@floor(r.w)))),
            .h = @max(0, @as(i32, @intFromFloat(@floor(r.h)))),
        };

        if (clip_depth > 0) {
            next = intersectClipRects(next, clip_stack[clip_depth - 1]);
        }

        if (clip_depth < clip_stack.len) {
            clip_stack[clip_depth] = next;
            clip_depth += 1;
        } else {
            clip_stack[clip_stack.len - 1] = next;
        }

        applyClipStack();
    }

    pub fn endClip(_: FrameCtx) void {
        if (clip_depth > 0) {
            clip_depth -= 1;
        }
        applyClipStack();
    }
};

const ClipRect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
};

var clip_stack: [64]ClipRect = undefined;
var clip_depth: usize = 0;
var clip_active = false;

fn applyClipStack() void {
    if (clip_active) {
        rl.endScissorMode();
        clip_active = false;
    }

    if (clip_depth == 0) return;

    const top = clip_stack[clip_depth - 1];
    rl.beginScissorMode(top.x, top.y, top.w, top.h);
    clip_active = true;
}

fn intersectClipRects(a: ClipRect, b: ClipRect) ClipRect {
    const ax1 = a.x + a.w;
    const ay1 = a.y + a.h;
    const bx1 = b.x + b.w;
    const by1 = b.y + b.h;

    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(ax1, bx1);
    const y1 = @min(ay1, by1);

    return .{
        .x = x0,
        .y = y0,
        .w = @max(0, x1 - x0),
        .h = @max(0, y1 - y0),
    };
}

fn toRlKey(key: Key) rl.KeyboardKey {
    return switch (key) {
        .up => .up,
        .down => .down,
        .left => .left,
        .right => .right,
        .space => .space,
        .f => .f,
        .c => .c,
        .i => .i,
        .w => .w,
        .o => .o,
        .j => .j,
        .t => .t,
        .d => .d,
        .y => .y,
        .period => .period,
        .escape => .escape,
        .equal => .equal,
        .minus => .minus,
    };
}

fn packColor(c: rl.Color) U32 {
    return (@as(u32, c.a) << 24) | (@as(u32, c.b) << 16) | (@as(u32, c.g) << 8) | @as(u32, c.r);
}

fn unpackColor(col: U32) rl.Color {
    return rl.Color.init(
        @intCast(col & 0xFF),
        @intCast((col >> 8) & 0xFF),
        @intCast((col >> 16) & 0xFF),
        @intCast((col >> 24) & 0xFF),
    );
}

pub fn selectionFlicker(base: U32, t: f64, speed: f32, amplitude: f32) U32 {
    const phase = @as(f32, @floatCast(t * speed));
    const pulse = std.math.sin(phase);
    const shade = 1.0 + pulse * amplitude;
    return shadeColor(base, shade);
}

fn shadeColor(col: U32, brightness: f32) U32 {
    const b = std.math.clamp(brightness, 0.2, 1.8);

    const r0: f32 = @floatFromInt(col & 0xFF);
    const g0: f32 = @floatFromInt((col >> 8) & 0xFF);
    const bl0: f32 = @floatFromInt((col >> 16) & 0xFF);
    const a: u32 = (col >> 24) & 0xFF;

    const r: u32 = @intFromFloat(std.math.clamp(r0 * b, 0, 255));
    const g: u32 = @intFromFloat(std.math.clamp(g0 * b, 0, 255));
    const bl: u32 = @intFromFloat(std.math.clamp(bl0 * b, 0, 255));

    return (a << 24) | (bl << 16) | (g << 8) | r;
}

fn unloadFontSet() void {
    if (ui_font_large) |font| {
        font.unload();
        ui_font_large = null;
    }
    if (ui_font_medium) |font| {
        font.unload();
        ui_font_medium = null;
    }
    if (ui_font) |font| {
        font.unload();
        ui_font = null;
    }
}

fn loadFontSet(path: [:0]const u8) bool {
    const cps = @constCast(font_codepoints[0..]);
    const font = rl.Font.initEx(path, @intFromFloat(base_font_size), cps) catch return false;
    rl.setTextureFilter(font.texture, .point);
    ui_font = font;
    ui_font_medium = rl.Font.initEx(path, @intFromFloat(base_font_size * 1.5), cps) catch null;
    if (ui_font_medium) |medium| {
        rl.setTextureFilter(medium.texture, .point);
    }
    ui_font_large = rl.Font.initEx(path, @intFromFloat(base_font_size * 2.0), cps) catch null;
    if (ui_font_large) |large| {
        rl.setTextureFilter(large.texture, .point);
    }
    return true;
}

const ActiveFont = struct {
    font: rl.Font,
    size: f32,
};

fn activeFont(size: f32) ?ActiveFont {
    if (ui_font) |font| {
        if (window_font_scale >= 1.95) {
            if (ui_font_large) |large| {
                return .{ .font = large, .size = base_font_size * 2.0 };
            }
        }
        if (window_font_scale >= 1.45 and window_font_scale < 1.95) {
            if (ui_font_medium) |medium| {
                return .{ .font = medium, .size = base_font_size * 1.5 };
            }
        }
        return .{ .font = font, .size = size };
    }
    return null;
}

fn cStringLen(s: [*:0]const u8) usize {
    var n: usize = 0;
    while (s[n] != 0) : (n += 1) {}
    return n;
}
