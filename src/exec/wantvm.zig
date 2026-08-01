const Tree = @import("../want/sys.zig").Tree;
const JobCtx = @import("../want/sys.zig").JobCtx;
const Blob = @import("../spore/root.zig").VMRef;

pub const FS = union(enum) {
    Tree: Tree,
    Blob: Blob,
};

pub const Task = struct {
    root_module: FS,
};

pub const Executor = struct {
    pub fn exec(self: *Executor, ctx: JobCtx) !void {
        _ = self;
        _ = ctx;
    }
};
