const c = @import("c");
const window = @import("window.zig");
const livefs = @import("livefs.zig");
const root = @import("comp/root.zig");
const System = @import("../want/sys.zig").System;
const std = @import("std");

pub const State = struct {
    system: *System,
    alloc: std.mem.Allocator,
    io: std.Io,
    wd: std.Io.Dir,
    livefs: livefs.LiveFS,
    root_state: root.State,
};

pub const UI = struct {
    state: State,

    pub fn init(
        system: *System,
        alloc: std.mem.Allocator,
        io: std.Io,
        wd: std.Io.Dir,
    ) !UI {
        var fs = livefs.LiveFS.init(alloc, io, wd) catch |err| {
            std.log.warn("failed to start livefs: {}", .{err});
            return error.LiveFSFailed;
        };

        const root_state = root.State.init(alloc, io, wd) catch |err| {
            std.log.warn("failed to init root: {}", .{err});
            fs.deinit();
            return error.RootFailed;
        };

        return .{ .state = .{
            .system = system,
            .alloc = alloc,
            .io = io,
            .wd = wd,
            .livefs = fs,
            .root_state = root_state,
        } };
    }

    pub fn deinit(self: *UI) void {
        self.state.root_state.deinit();
        self.state.livefs.deinit();
    }

    pub fn run(self: *UI) void {
        defer self.deinit();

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

        var event_buf: [std.fs.max_path_bytes]u8 = undefined;
        var rebuild_needed = false;

        while (c.glfwWindowShouldClose(win) == c.GLFW_FALSE) {
            c.glfwPollEvents();

            while (self.state.livefs.poll(&event_buf)) |_| {
                rebuild_needed = true;
            }

            if (rebuild_needed) {
                self.state.root_state.apply(.files_changed);
                rebuild_needed = false;
            }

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
                self.state.root_state.render();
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
};