const c = @import("c");
const std = @import("std");
const window = @import("window.zig");
const root = @import("comp/root.zig");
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

        if (c.glfwInit() == c.GLFW_FALSE) return;
        defer c.glfwTerminate();

        const win = window.createWindow() orelse {
            c.glfwTerminate();
            return;
        };
        defer c.glfwDestroyWindow(win);

        _ = c.ImGui_CreateContext(null);
        defer c.ImGui_DestroyContext(null);

        _ = c.cImGui_ImplGlfw_InitForOpenGL(win, true);
        _ = c.cImGui_ImplOpenGL3_Init();

        c.ImGui_StyleColorsDark(null);
        const scale_factor: f32 = 1.5;
        const style = c.ImGui_GetStyle();
        style.*.FontScaleMain = scale_factor;
        c.ImGuiStyle_ScaleAllSizes(style, scale_factor);

        c.glClearColor(0.1, 0.1, 0.1, 1.0);

        while (c.glfwWindowShouldClose(win) == c.GLFW_FALSE) {
            c.glfwPollEvents();

            c.cImGui_ImplOpenGL3_NewFrame();
            c.cImGui_ImplGlfw_NewFrame();
            c.ImGui_NewFrame();

            const viewport = c.ImGui_GetMainViewport();
            c.ImGui_SetNextWindowPos(viewport.*.Pos, c.ImGuiCond_Always);
            c.ImGui_SetNextWindowSize(viewport.*.Size, c.ImGuiCond_Always);

            const main_flags: c_int = c.ImGuiWindowFlags_NoTitleBar |
                c.ImGuiWindowFlags_NoResize |
                c.ImGuiWindowFlags_NoMove |
                c.ImGuiWindowFlags_NoBringToFrontOnFocus;
            c.ImGui_SetNextWindowFocus();
            if (c.ImGui_Begin("main", null, main_flags)) {
                defer c.ImGui_End();
                self.state.state_lock.lockUncancelable(self.state.io);
                self.state.root_state.render(self.state.alloc, self.state.io);
                self.state.state_lock.unlock(self.state.io);
            }

            c.ImGui_Render();

            var display_w: c_int = undefined;
            var display_h: c_int = undefined;
            c.glfwGetFramebufferSize(win, &display_w, &display_h);
            c.glViewport(0, 0, display_w, display_h);
            c.glClear(c.GL_COLOR_BUFFER_BIT);
            c.cImGui_ImplOpenGL3_RenderDrawData(c.ImGui_GetDrawData());

            c.glfwSwapBuffers(win);
        }

        c.cImGui_ImplOpenGL3_Shutdown();
        c.cImGui_ImplGlfw_Shutdown();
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
