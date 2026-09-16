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
    runtime_dir: std.Io.Dir,

    pub fn init(runtime_dir: std.Io.Dir) Executor {
        return .{ .runtime_dir = runtime_dir };
    }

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

    /// execPick shifts the selected path to the root of a new filesystem by
    /// manipulating only the root metadata of the source tree: the subtree
    /// occupies a contiguous run of the delta-encoded entries, and within a
    /// run every delta survives the strip unchanged (only the run's first
    /// entries are re-encoded). Extent blobs are content-addressed and shared
    /// by reference — no data is re-read or re-posted.
    pub fn execPick(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: PickTask) !sys.Result {
        const root = try task.root.pick(jc.io, alloc, jc.store.ro(), jc.store.wo(), task.path);
        return .{ .ok = try zigcelium.makeAnyValue(wantfs.Root, jc.io, jc.store.wo(), root) };
    }
};

test {
    std.testing.refAllDecls(@This());
    _ = @import("wantfs_test.zig");
}
