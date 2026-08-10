const std = @import("std");
const rl = @import("raylib");
const root = @import("comp/root.zig");
const framectx = @import("framectx.zig");
const git = @import("../git.zig");
const System = @import("../sys/sys.zig").System;
const WorkTree = @import("../sys/root.zig").WorkTree;

pub const State = struct {
    system: *System,
    repo: git.Repo,
    worktrees: []const *WorkTree,
    alloc: std.mem.Allocator,
    io: std.Io,
    root_state: root.State,
    state_lock: std.Io.Mutex,
    update_threads: []std.Thread,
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
        
        for (git_wts, 0..) |gwt, i| {
            wts[i] = try system.addDir(gwt.dir);
        }

        const root_state = root.State.init(alloc, io, repo, system, wts) catch |err| {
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
            .state_lock = .init,
            .update_threads = &.{},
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
        for (self.state.update_threads) |t| {
            t.join();
        }
        self.state.alloc.free(self.state.update_threads);

        self.state.state_lock.lockUncancelable(self.state.io);
        defer self.state.state_lock.unlock(self.state.io);
        self.state.root_state.deinit(self.state.alloc);
        self.state.alloc.free(self.state.worktrees);
    }

    pub fn run(self: *UI) void {
        defer self.deinit();

        var threads = self.state.alloc.alloc(std.Thread, self.state.worktrees.len) catch return;
        self.state.update_threads = threads;

        for (self.state.worktrees, 0..) |wt, i| {
            const ctx = self.state.alloc.create(UpdateCtx) catch continue;
            ctx.* = .{ .ui = self, .wt = wt };
            threads[i] = std.Thread.spawn(.{}, updateLoop, .{ctx}) catch continue;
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

            self.state.state_lock.lockUncancelable(self.state.io);
            self.state.root_state.render(self.state.alloc, self.state.io);
            self.state.state_lock.unlock(self.state.io);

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

            const fs = snap.exportFS(self.state.alloc) catch continue;

            self.state.state_lock.lockUncancelable(self.state.io);
            self.state.root_state.apply(self.state.alloc, self.state.io, .{ .update_fs = .{ .wt = wt, .fs = fs } });
            last_gen = snap.gen;
            self.state.state_lock.unlock(self.state.io);
        }
    }
};
