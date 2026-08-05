const std = @import("std");
const framectx = @import("framectx.zig");

pub const State = struct {
    offset_y: f32 = 0,
    velocity_y: f32 = 0,
    last_t: ?f64 = null,

    pub fn begin(self: *State, ctx: framectx.FrameCtx, region: framectx.Region, content_h: f32) Session {
        const max_scroll = @max(0, content_h - region.h);
        return .{
            .state = self,
            .ctx = ctx,
            .region = region,
            .max_scroll = max_scroll,
        };
    }
};

pub const Session = struct {
    state: *State,
    ctx: framectx.FrameCtx,
    region: framectx.Region,
    max_scroll: f32,

    const overscroll: f32 = 72;

    // Attack = motion away from rest (more time/slower build-up)
    const attack_impulse_pos: f32 = 0.35;
    const attack_impulse_vel: f32 = 16;
    const attack_spring_k: f32 = 70;
    const attack_spring_damping: f32 = 20;
    const attack_friction: f32 = 10;

    // Release = motion toward rest (faster settle)
    const release_spring_k: f32 = 240;
    const release_spring_damping: f32 = 24;
    const release_friction: f32 = 6;

    pub fn consumeWheel(self: *Session, step_px: f32) bool {
        const wheel = self.ctx.mouseWheelY();
        if (wheel == 0) return false;
        if (!self.ctx.mouseOver(self.region)) return false;

        const delta = -wheel * step_px;
        self.state.offset_y += delta * attack_impulse_pos;
        self.state.velocity_y += delta * attack_impulse_vel;
        return true;
    }

    pub fn tick(self: *Session) void {
        const t = self.ctx.time;
        if (self.state.last_t == null) {
            self.state.last_t = t;
            self.state.offset_y = std.math.clamp(self.state.offset_y, -overscroll, self.max_scroll + overscroll);
            return;
        }

        const dt_raw = t - self.state.last_t.?;
        self.state.last_t = t;
        const dt = std.math.clamp(@as(f32, @floatCast(dt_raw)), 0.0, 0.05);
        if (dt <= 0) return;

        self.state.offset_y += self.state.velocity_y * dt;

        const target = std.math.clamp(self.state.offset_y, 0, self.max_scroll);
        const displacement = self.state.offset_y - target;

        const moving_away = if (displacement > 0)
            self.state.velocity_y > 0
        else if (displacement < 0)
            self.state.velocity_y < 0
        else
            false;

        const k = if (moving_away) attack_spring_k else release_spring_k;
        const damping = if (moving_away) attack_spring_damping else release_spring_damping;
        const friction = if (moving_away) attack_friction else release_friction;

        const accel = -k * displacement - damping * self.state.velocity_y;
        self.state.velocity_y += accel * dt;

        self.state.velocity_y *= @exp(-friction * dt);

        self.state.offset_y = std.math.clamp(self.state.offset_y, -overscroll, self.max_scroll + overscroll);
        if (@abs(self.state.velocity_y) < 0.01 and @abs(displacement) < 0.25) {
            self.state.velocity_y = 0;
            self.state.offset_y = target;
        }
    }

    pub fn beginClip(self: Session) void {
        self.ctx.beginClip(self.region);
    }

    pub fn endClip(self: Session) void {
        self.ctx.endClip();
    }

    pub fn offsetY(self: Session) f32 {
        return self.state.offset_y;
    }

    pub fn contentCtx(self: Session) framectx.FrameCtx {
        return self.ctx.transformSized(
            .{ .x = self.region.x, .y = self.region.y },
            .{ .x = self.region.w, .y = self.region.h },
        );
    }
};
