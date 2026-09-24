const std = @import("std");
const rl = @import("raylib");
const root = @import("comp/root.zig");
const framectx = @import("framectx.zig");
const git = @import("git");
const System = @import("sys").System;
const WorkTree = @import("pipeline").WorkTree;

pub const State = struct {
    system: *System,
    repo: git.Repo,
    worktrees: []const *WorkTree,
    alloc: std.mem.Allocator,
    io: std.Io,
    root_state: root.State,
    state_lock: *std.Io.Mutex,
    update_futures: []std.Io.Future(void),
    stop_updates: std.atomic.Value(bool),
};

const UpdateCtx = struct {
    ui: *UI,
    wt: *WorkTree,
};

pub const UI = struct {
    state: State,

    pub fn init(
        system: *System,
        alloc: std.mem.Allocator,
        io: std.Io,
        repo: git.Repo,
    ) !UI {
        const git_wts = try repo.listWorktrees(alloc, io);
        defer {
            for (git_wts) |gwt| {
                if (gwt.cached_ignore) |ci| alloc.free(ci.patterns);
            }
            alloc.free(git_wts);
        }

        var wts = try alloc.alloc(*WorkTree, git_wts.len);
        errdefer alloc.free(wts);

        var created: usize = 0;
        errdefer for (wts[0..created]) |wt| {
            wt.destroy(alloc);
        };
        for (git_wts, 0..) |gwt, i| {
            wts[i] = try WorkTree.createOn(system, gwt.dir);
            created = i + 1;
        }

        const state_lock = try alloc.create(std.Io.Mutex);
        errdefer alloc.destroy(state_lock);
        state_lock.* = .init;

        const root_state = root.State.init(alloc, io, repo, system, wts, state_lock) catch |err| {
            std.log.warn("failed to init root: {}", .{err});
            return error.RootFailed;
        };

        var state: State = .{
            .system = system,
            .repo = repo,
            .worktrees = wts,
            .alloc = alloc,
            .io = io,
            .root_state = root_state,
            .state_lock = state_lock,
            .update_futures = &.{},
            .stop_updates = .init(false),
        };

        for (wts) |wt| {
            if (wt.view(io, null)) |snap| {
                if (snap.exportFS(alloc)) |fs| {
                    state.root_state.apply(alloc, io, .{ .update_fs = .{ .wt = wt, .fs = fs } });
                } else |_| {}
                var mut_snap = snap;
                mut_snap.deinit();
            } else |_| {}
        }

        return .{ .state = state };
    }

    pub fn deinit(self: *UI) void {
        self.state.stop_updates.store(true, .release);
        for (self.state.worktrees) |wt| {
            wt.cancelPendingViews();
        }
        for (self.state.update_futures) |*f| {
            f.await(self.state.io);
        }
        self.state.alloc.free(self.state.update_futures);

        // Join any telemetry read fibers before taking the lock, so the join
        // (which awaits a worker-thread fiber) never happens while holding it.
        self.state.root_state.telemStop();

        self.state.state_lock.*.lockUncancelable(self.state.io);
        self.state.root_state.deinit(self.state.alloc);
        for (self.state.worktrees) |wt| {
            wt.destroy(self.state.alloc);
        }
        self.state.alloc.free(self.state.worktrees);
        self.state.state_lock.*.unlock(self.state.io);
        self.state.alloc.destroy(self.state.state_lock);
    }

    pub fn run(self: *UI) void {
        defer self.deinit();

        var futures = self.state.alloc.alloc(std.Io.Future(void), self.state.worktrees.len) catch return;
        self.state.update_futures = futures;

        for (self.state.worktrees, 0..) |wt, i| {
            const ctx = self.state.alloc.create(UpdateCtx) catch continue;
            ctx.* = .{ .ui = self, .wt = wt };
            futures[i] = std.Io.async(self.state.io, updateLoop, .{ctx});
        }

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

            self.state.state_lock.*.lockUncancelable(self.state.io);
            self.state.root_state.render(self.state.alloc, self.state.io);
            self.state.state_lock.*.unlock(self.state.io);

            rl.endDrawing();
        }
    }

    fn updateLoop(ctx: *UpdateCtx) void {
        const self = ctx.ui;
        const wt = ctx.wt;
        self.state.alloc.destroy(ctx);

        var last_gen: ?u64 = null;
        while (!self.state.stop_updates.load(.acquire)) {
            const snap = wt.view(self.state.io, last_gen) catch |err| {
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

            // Advance the consumed generation before doing fallible work, so the
            // next `view` blocks until a genuinely newer snapshot exists (avoiding
            // a hot loop if export/apply fails).
            last_gen = snap.gen;

            const fs = snap.exportFS(self.state.alloc) catch continue;

            self.state.state_lock.*.lockUncancelable(self.state.io);
            self.state.root_state.apply(self.state.alloc, self.state.io, .{ .update_fs = .{ .wt = wt, .fs = fs } });
            self.state.state_lock.*.unlock(self.state.io);
        }
    }
};
