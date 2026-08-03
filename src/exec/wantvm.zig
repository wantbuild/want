const std = @import("std");
const wantfs = @import("../wantfs.zig");

pub const ModuleFile = struct {
    source: []const u8,
};

pub const File = ModuleFile;

pub const Module = struct {
    fs: wantfs.FS,
    modfile: ModuleFile,
};

pub const BuildModuleTask = struct {
    fs: wantfs.FS,
    modfile: ModuleFile,
};

pub const Task = union(enum) {
    BuildModule: BuildModuleTask,
};

pub const Executor = struct {
    pub fn exec(self: *Executor, ctx: anytype, dst: *anyopaque) !void {
        _ = self;
        _ = ctx;
        _ = dst;
        return error.NotImplemented;
    }
};

pub fn printFS(writer: *std.Io.Writer, fs: wantfs.FS) !void {
    for (fs.entries) |entry| {
        switch (entry.value) {
            .info => |info| {
                try writer.print("{s} end_at={d} info mode={o}\n", .{ entry.key.path, entry.key.end_at, info.mode });
            },
            .extent => |extent| {
                try writer.print("{s} end_at={d} extent ref=@{d} len={d}\n", .{ entry.key.path, entry.key.end_at, extent.ref.cid, extent.len });
            },
        }
    }
}
