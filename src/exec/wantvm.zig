const std = @import("std");
const mycelium = @import("../mycelium.zig");

// FS is a filesystem, the implementation is like Git.
pub const FS = union(enum) {
    Tree: Tree,
    Blob: Blob,
};

pub const Tree = struct {
    nodes: []const Entry,
};

pub const Entry = struct {
    name: []const u8,
    mode: u32,
    value: FS,
};

pub const Blob = mycelium.CID;

pub const ModuleFile = struct {
    source: []const u8,
};

pub const File = ModuleFile;

pub const Module = struct {
    fs: FS,
    modfile: ModuleFile,
};

pub const BuildModuleTask = struct {
    fs: FS,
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

pub fn printFS(writer: *std.Io.Writer, fs: FS) !void {
    try printFSWithPrefix(writer, fs, "");
}

fn printFSWithPrefix(writer: *std.Io.Writer, fs: FS, prefix: []const u8) !void {
    switch (fs) {
        .Blob => |blob| {
            try writer.print("{s}(blob @{d})\n", .{ prefix, blob });
        },
        .Tree => |tree| {
            try writer.print("{s}(tree)\n", .{prefix});
            for (tree.nodes) |entry| {
                try writer.print("{s}- {s} mode={o}\n", .{ prefix, entry.name, entry.mode });
                var child_prefix_buf: [256]u8 = undefined;
                const child_prefix = try std.fmt.bufPrint(&child_prefix_buf, "{s}  ", .{prefix});
                try printFSWithPrefix(writer, entry.value, child_prefix);
            }
        },
    }
}