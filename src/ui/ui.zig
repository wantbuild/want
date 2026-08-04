const c = @import("c");
const window = @import("window.zig");
const root = @import("comp/root.zig");
const System = @import("../sys/sys.zig").System;
const TxnFS = @import("../sys/root.zig").TxnFS;
const std = @import("std");

const task_queue_capacity = 64;

const TaskFuture = struct {
    done: std.atomic.Value(bool) = .init(false),
    ok: std.atomic.Value(bool) = .init(false),

    fn complete(self: *TaskFuture, success: bool) void {
        self.ok.store(success, .release);
        self.done.store(true, .release);
    }
};

const UITask = union(enum) {
    set_pipeline: root.State.OwnedPipelineQuery,
};

const TaskRequest = struct {
    task: UITask,
    future: *TaskFuture,
};

pub const State = struct {
    system: *System,
    txnfs: *TxnFS,
    alloc: std.mem.Allocator,
    io: std.Io,
    root_state: root.State,
    state_lock: std.Io.Mutex,
    update_thread: ?std.Thread,
    task_thread: ?std.Thread,
    task_queue: std.Io.Queue(TaskRequest),
    task_queue_buf: [task_queue_capacity]TaskRequest,
    pipeline_sync_future: ?*TaskFuture,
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
        const txnfs = try system.addDir(wd);
        const root_state = root.State.init(alloc, io, wd) catch |err| {
            std.log.warn("failed to init root: {}", .{err});
            return error.RootFailed;
        };

        var last_gen: ?u64 = null;
        var snap = try txnfs.view(io, null);
        defer snap.deinit();
        const fs = try snap.exportFS(alloc);

        var state: State = .{
            .system = system,
            .txnfs = txnfs,
            .alloc = alloc,
            .io = io,
            .root_state = root_state,
            .state_lock = .init,
            .update_thread = null,
            .task_thread = null,
            .task_queue = undefined,
            .task_queue_buf = undefined,
            .pipeline_sync_future = null,
            .stop_updates = .init(false),
            .last_gen = null,
        };
        state.task_queue = std.Io.Queue(TaskRequest).init(&state.task_queue_buf);
        state.root_state.apply(alloc, io, .{ .update_fs = fs });
        last_gen = snap.gen;
        state.last_gen = last_gen;

        return .{ .state = state };
    }

    pub fn deinit(self: *UI) void {
        self.state.stop_updates.store(true, .release);
        self.state.txnfs.cancelPendingViews();
        if (self.state.update_thread) |t| t.join();
        if (self.state.task_thread) |t| t.join();

        var pending: [task_queue_capacity]TaskRequest = undefined;
        const n = self.state.task_queue.get(self.state.io, &pending, 0) catch 0;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            var req = pending[i];
            switch (req.task) {
                .set_pipeline => |owned| {
                    var o = owned;
                    o.deinit(self.state.alloc);
                },
            }
            req.future.complete(false);
        }

        self.state.state_lock.lockUncancelable(self.state.io);
        defer self.state.state_lock.unlock(self.state.io);
        self.state.root_state.deinit(self.state.alloc);
    }

    pub fn run(self: *UI) void {
        defer self.deinit();

        self.state.update_thread = std.Thread.spawn(.{}, updateLoop, .{self}) catch null;
        self.state.task_thread = std.Thread.spawn(.{}, taskLoop, .{self}) catch null;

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
                var maybe_query: ?root.State.OwnedPipelineQuery = null;
                if (self.state.root_state.takeWatchlistDirty()) {
                    maybe_query = self.state.root_state.buildPipelineQuery(self.state.alloc) catch null;
                }
                self.state.state_lock.unlock(self.state.io);

                if (maybe_query) |query| {
                    self.state.pipeline_sync_future = self.enqueue(.{ .set_pipeline = query });
                }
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
            const snap = self.state.txnfs.view(self.state.io, self.state.last_gen) catch |err| {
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

    fn enqueue(self: *UI, task: UITask) ?*TaskFuture {
        const future = self.state.alloc.create(TaskFuture) catch return null;
        future.* = .{};
        _ = self.state.task_queue.putUncancelable(self.state.io, &.{.{ .task = task, .future = future }}, 0) catch {
            switch (task) {
                .set_pipeline => |owned| {
                    var o = owned;
                    o.deinit(self.state.alloc);
                },
            }
            future.complete(false);
            return future;
        };
        return future;
    }

    fn taskLoop(self: *UI) void {
        while (!self.state.stop_updates.load(.acquire)) {
            var one: [1]TaskRequest = undefined;
            const n = self.state.task_queue.get(self.state.io, &one, 0) catch {
                sleepMs(5);
                continue;
            };
            if (n == 0) {
                sleepMs(5);
                continue;
            }

            var req = one[0];
            switch (req.task) {
                .set_pipeline => |*owned| {
                    self.state.system.set_pipeline(self.state.txnfs, owned.query) catch {
                        req.future.complete(false);
                        owned.deinit(self.state.alloc);
                        continue;
                    };
                    req.future.complete(true);
                    owned.deinit(self.state.alloc);
                },
            }
        }
    }
};

fn sleepMs(ms: u64) void {
    const ns_total = ms * std.time.ns_per_ms;
    const sec: isize = @intCast(ns_total / std.time.ns_per_s);
    const nsec: isize = @intCast(ns_total % std.time.ns_per_s);
    var ts = std.os.linux.timespec{ .sec = sec, .nsec = nsec };
    _ = std.os.linux.nanosleep(&ts, null);
}
