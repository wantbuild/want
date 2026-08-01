const std = @import("std");
const spore = @import("../spore/root.zig");
const exec = @import("../exec/root.zig");
const wantvm = @import("../exec/wantvm.zig");
const mycelium = @import("../mycelium.zig");
const Job = @import("job.zig").Job;

pub const FS = wantvm.FS;
pub const Task = exec.Task;

// System manages all the jobs running in the build system.
pub const System = struct {
    execs: exec.Executors = .{},
    allocator: std.mem.Allocator = undefined,
    io: std.Io = undefined,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) System {
        return .{
            .execs = .{},
            .allocator = allocator,
            .io = io,
        };
    }

    // import is the first step in the build, it loads the directory into the system
    // and returns an FS.
    // memory referenced by FS is owned by the System.
    pub fn import(self: *System, dir: std.Io.Dir) !FS {
        return try self.importDirectory(dir);
    }

    pub fn spawn_root(self: *System, task: Task) !mycelium.AnyValue {
        var root_job = Job.init(self, task, .{ .max_mem_bytes = 1024 * 1024 });
        defer root_job.deinit();

        try root_job.start();
        return try root_job.await();
    }

    pub fn importModfile(self: *System, dir: std.Io.Dir) !wantvm.ModuleFile {
        const source = try dir.readFileAlloc(self.io, "WANT", self.allocator, .unlimited);
        return .{ .source = source };
    }

    fn importDirectory(self: *System, dir: std.Io.Dir) !wantvm.FS {
        var entries = std.ArrayList(wantvm.Entry).empty;
        defer entries.deinit(self.allocator);

        var iter = dir.iterate();
        while (try iter.next(self.io)) |entry| {
            if (entry.name.len > 0 and entry.name[0] == '.') continue;
            if (std.mem.eql(u8, entry.name, "WANT")) continue;

            const mode: u32 = switch (entry.kind) {
                .directory => 0o040000,
                .file => 0o100644,
                else => continue,
            };

            const child_fs: wantvm.FS = switch (entry.kind) {
                .directory => blk: {
                    var child_dir = try dir.openDir(self.io, entry.name, .{ .iterate = true });
                    defer child_dir.close(self.io);
                    break :blk try self.importDirectory(child_dir);
                },
                .file => blk: {
                    const data = try dir.readFileAlloc(self.io, entry.name, self.allocator, .unlimited);
                    var h: [32]u8 = undefined;
                    std.crypto.hash.Blake3.hash(data, &h, .{});
                    break :blk .{ .Blob = @bitCast(h) };
                },
                else => unreachable,
            };

            const name_copy = try self.allocator.dupe(u8, entry.name);
            try entries.append(self.allocator, .{
                .mode = mode,
                .name = name_copy,
                .value = child_fs,
            });
        }

        const owned_entries = try entries.toOwnedSlice(self.allocator);
        return .{ .Tree = .{ .nodes = owned_entries } };
    }
};
