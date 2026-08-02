const c = @import("c");

pub fn createWindow() ?*c.GLFWwindow {
    const monitor = c.glfwGetPrimaryMonitor();
    const height: c_int = if (monitor != null) b: {
        const video_mode = c.glfwGetVideoMode(monitor);
        break :b if (video_mode != null) video_mode.*.height else @as(c_int, 600);
    } else 600;

    const window = c.glfwCreateWindow(320, height, "Want UI", null, null) orelse return null;
    c.glfwSetWindowPos(window, 0, 0);
    c.glfwMakeContextCurrent(window);
    c.glfwSwapInterval(1);
    return window;
}