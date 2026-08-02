pub const Component = struct {
    ptr: *anyopaque,
    renderFn: *const fn (ctx: *anyopaque) void,

    pub fn render(self: Component) void {
        self.renderFn(self.ptr);
    }
};