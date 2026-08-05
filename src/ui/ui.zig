const std = @import("std");
const rl = @import("raylib");
const root = @import("comp/root.zig");
const framectx = @import("framectx.zig");
const System = @import("../sys/sys.zig").System;
const WorkTree = @import("../sys/root.zig").WorkTree;

pub const State = struct {
    system: *System,
    worktree: *WorkTree,
    alloc: std.mem.Allocator,
    io: std.Io,
    root_state: root.State,
    state_lock: std.Io.Mutex,
    update_thread: ?std.Thread,
    stop_updates: std.atomic.Value(bool),
    last_gen: ?u64,
};

pub const UI = struct {
    state: State,

    pub fn init(
        system: *System,
        alloc: std.mem.Allocator,
        io: std.Io,
        wd: std.Io.Dir,
    ) !UI {
        const worktree = try system.addDir(wd);
        const root_state = root.State.init(alloc, io, wd, system, worktree) catch |err| {
            std.log.warn("failed to init root: {}", .{err});
            return error.RootFailed;
        };

        var snap = try worktree.view(io, null);
        defer snap.deinit();
        const fs = try snap.exportFS(alloc);

        var state: State = .{
            .system = system,
            .worktree = worktree,
            .alloc = alloc,
            .io = io,
            .root_state = root_state,
            .state_lock = .init,
            .update_thread = null,
            .stop_updates = .init(false),
            .last_gen = snap.gen,
        };
        state.root_state.apply(alloc, io, .{ .update_fs = fs });

        return .{ .state = state };
    }

    pub fn deinit(self: *UI) void {
        self.state.stop_updates.store(true, .release);
        self.state.worktree.cancelPendingViews();
        if (self.state.update_thread) |t| t.join();

        self.state.state_lock.lockUncancelable(self.state.io);
        defer self.state.state_lock.unlock(self.state.io);
        self.state.root_state.deinit(self.state.alloc);
    }

    pub fn run(self: *UI) void {
        defer self.deinit();

        self.state.update_thread = std.Thread.spawn(.{}, updateLoop, .{self}) catch null;

        rl.setTraceLogLevel(.err);
        rl.setConfigFlags(.{ .window_resizable = true });

        const monitor_h = rl.getMonitorHeight(0);
        rl.initWindow(1200, monitor_h, "Want UI");
        defer rl.closeWindow();

        rl.setWindowPosition(0, 0);
        rl.setWindowMinSize(640, 480);
        rl.setExitKey(.null);
        framectx.initFont();
        defer framectx.deinitFont();

        const monitor = rl.getCurrentMonitor();
        const refresh_hz = rl.getMonitorRefreshRate(monitor);
        const target_fps = std.math.clamp(if (refresh_hz > 0) refresh_hz else 60, 24, 1000);
        rl.setTargetFPS(target_fps);

        while (!rl.windowShouldClose()) {
            rl.beginDrawing();
            rl.clearBackground(rl.Color.init(26, 26, 26, 255));

            self.state.state_lock.lockUncancelable(self.state.io);
            self.state.root_state.render(self.state.alloc, self.state.io);
            self.state.state_lock.unlock(self.state.io);

            rl.endDrawing();
        }
    }

    fn updateLoop(self: *UI) void {
        while (!self.state.stop_updates.load(.acquire)) {
            const snap = self.state.worktree.view(self.state.io, self.state.last_gen) catch |err| {
                if (err == error.Canceled) {
                    if (self.state.stop_updates.load(.acquire)) break;
                    continue;
                }
                continue;
            };
            defer {
                var s = snap;
                s.deinit();
            }

            const fs = snap.exportFS(self.state.alloc) catch continue;

            self.state.state_lock.lockUncancelable(self.state.io);
            self.state.root_state.apply(self.state.alloc, self.state.io, .{ .update_fs = fs });
            self.state.last_gen = snap.gen;
            self.state.state_lock.unlock(self.state.io);
        }
    }
};
