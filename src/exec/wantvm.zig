const std = @import("std");
const wantfs = @import("../wantfs.zig");
const sys = @import("../sys/sys.zig");
const stores = @import("../stores.zig");
const myc = @import("../mycelium.zig");

pub const ModuleFile = struct {
    source: []const u8,
};

pub const File = ModuleFile;

pub const Module = struct {
    fs: wantfs.MemFS,
    modfile: ModuleFile,
};

pub const BuildModuleTask = struct {
    fs: wantfs.MemFS,
    modfile: ModuleFile,
};

pub const Task = sys.Task;

pub const Executor = struct {
    pub fn exec(self: *Executor, ro: stores.RO, task: Task) !myc.AnyValue {
        _ = self;
        _ = task;
        _ = ro;
        return error.NotImplemented;
    }
};

pub fn printFS(writer: *std.Io.Writer, fs: wantfs.MemFS) !void {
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
