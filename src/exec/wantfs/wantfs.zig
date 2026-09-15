const std = @import("std");
const sys = @import("../../sys/root.zig");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");

/// PickTask selects a path within a wantfs filesystem and re-roots it: the
/// entries at or below `path` are shifted to the root of a new filesystem.
/// Picking a file yields a flat single-file Root (the shape linux.cspawn's
/// executable and wantfs.readFile expect); picking a directory yields that
/// directory's subtree at the new root.
pub const PickTask = struct {
    root: wantfs.Root,
    path: []const u8,
};

pub const Executor = struct {
    pub const op_names = [_][]const u8{
        "wantfs.pick",
    };

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myc.String)) !void {
        for (op_names) |name| {
            try out.append(try zigcelium.marshal([]const u8, io, s, name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !sys.Result {
        _ = self;
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{.{ "pick", "wantfs.pick", PickTask }},
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .pick => |t| try execPick(jc, alloc, t),
        };
    }

    /// execPick shifts the selected path to the root of a new filesystem. It
    /// iterates the source Root once, keeping every entry whose path is the
    /// target or lies strictly beneath it, and rewrites its path by stripping
    /// the target prefix. Extent blobs are already content-addressed in the
    /// store, so their references are reused unchanged (no data is re-read or
    /// re-posted); only the entry paths are re-encoded.
    pub fn execPick(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: PickTask) !sys.Result {
        const io = jc.io;
        const ro = jc.store.ro();

        const target = std.mem.trimStart(u8, task.path, "/");

        var entries: std.ArrayList(wantfs.Entry) = .empty;
        defer entries.deinit(alloc);
        var byte_count: u64 = 0;

        var it = try wantfs.Iter.init(io, alloc, ro, task.root, .{});
        defer it.deinit();

        while (try it.next(io)) |entry| {
            const p = entry.key.path;
            const new_path: []const u8 = if (std.mem.eql(u8, p, target))
                ""
            else if (std.mem.startsWith(u8, p, target) and p.len > target.len and p[target.len] == '/')
                p[target.len + 1 ..]
            else
                continue;

            const owned = try alloc.dupe(u8, new_path);
            try entries.append(alloc, .{
                .key = .{ .path = owned, .end_at = entry.key.end_at },
                .value = entry.value,
            });

            switch (entry.value) {
                .extent => |ext| byte_count += ext.len,
                .info => {},
            }
        }

        if (entries.items.len == 0) return error.FileNotFound;

        const root = try wantfs.rootFromEntries(io, jc.store.wo(), &entries, byte_count);
        return .{ .ok = try zigcelium.makeAnyValue(wantfs.Root, io, jc.store.wo(), root) };
    }
};

test {
    std.testing.refAllDecls(@This());
    _ = @import("wantfs_test.zig");
}
