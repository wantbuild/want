const std = @import("std");
const sys = @import("../../sys/root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const wantfs = @import("../../wantfs.zig");
const zigcelium = @import("zigcelium");

const MountConfig = @import("config.zig").MountConfig;
const NetworkConfig = @import("config.zig").NetworkConfig;
const ContainerConfig = @import("config.zig").ContainerConfig;
const SpawnConfig = @import("spawn.zig").SpawnConfig;
const spawn_mod = @import("spawn.zig");

pub const Executor = struct {
    pub fn init() Executor {
        .{};
    }

    pub const op_names = [_][]const u8{
        "linux.cspawn", // cspawn runs a container.
    };

    /// ops writes all the supported operations to out
    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myc.String)) !void {
        for (op_names) |name| {
            try out.append(try zigcelium.marshal([]const u8, io, s, name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !myc.AnyValue {
        _ = self;
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{.{ "cspawn", "linux.cspawn", CSpawnTask }},
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .cspawn => |t| try Executor.cspawn(jc, alloc, t),
        };
    }

    fn cspawn(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: CSpawnTask) !myc.AnyValue {
        const io = jc.io;
        const ro = jc.store.ro();

        // Read the binary from the wantfs root.
        const binary = try wantfs.readFile(alloc, io, ro, task.init);

        // Create a rootfs directory within the job dir.
        try jc.job.dir.createDirPath(io, "rootfs");
        var rootfs_dir = try jc.job.dir.openDir(io, "rootfs", .{ .iterate = true });
        defer rootfs_dir.close(io);

        // Convert mounts.
        var mounts: std.ArrayList(MountConfig) = .empty;
        defer mounts.deinit(alloc);
        for (task.mounts) |m| {
            const cfg: MountConfig = switch (m.src) {
                .empty_dir => .{ .dst = m.dst, .src = .empty_dir },
                .procfs => .{ .dst = m.dst, .src = .procfs },
                .sysfs => .{ .dst = m.dst, .src = .sysfs },
                .cgroup2fs => .{ .dst = m.dst, .src = .cgroup2fs },
                .devpts => .{ .dst = m.dst, .src = .devpts },
                .snapshot => return error.SnapshotMountsNotImplemented,
                .port => |p| blk: {
                    const port = jc.job.system.get_port(p) orelse return error.UnknownPort;
                    break :blk switch (port) {
                        .host_ro => |path| .{ .dst = m.dst, .src = .{ .host_ro = path } },
                        .host_rw => |path| .{ .dst = m.dst, .src = .{ .host_rw = path } },
                        .wt_ro => return error.WorkTreeMountsNotImplemented,
                        .wt_rw => return error.WorkTreeMountsNotImplemented,
                        .sys => return error.SysPortNotImplemented,
                        .stdin => return error.StdinPortNotForMounts,
                    };
                },
            };
            try mounts.append(alloc, cfg);
        }

        const cfg = SpawnConfig{
            .binary = binary,
            .args = task.args,
            .env = task.env,
            .root = rootfs_dir,
            .mounts = mounts.items,
            .network = &.{},
            .stdin = switch (task.stdin) {
                .closed => .closed,
                .attach => |p| blk: {
                    const port = jc.job.system.get_port(p) orelse return error.UnknownPort;
                    break :blk switch (port) {
                        .stdin => .inherit,
                        else => return error.InvalidStdinPort,
                    };
                },
            },
            .stdout = switch (task.stdout) {
                .closed => .closed,
                .log => .{ .file = jc.job.openLog("stdout").file_writer.file },
            },
            .stderr = switch (task.stderr) {
                .closed => .closed,
                .log => .{ .file = jc.job.openLog("stderr").file_writer.file },
            },
        };

        var child = try spawn_mod.spawn(io, alloc, cfg);
        const term = try child.wait(io);

        const exit_code: u8 = switch (term) {
            .exited => |code| code,
            .signal => 255,
            else => return error.UnexpectedExit,
        };
        return try zigcelium.makeAnyValue(u8, io, jc.store.wo(), exit_code);
    }
};

// CSpawn is a task for the linux executor
// it contains data and resources used to launch an init process in linux.
pub const CSpawnTask = struct {
    pub const Mount = struct {
        pub const Src = union(enum) {
            snapshot: wantfs.Root,
            port: myc.Port(void, void, myc.AnyValue, myc.AnyValue),
            empty_dir,
            procfs,
            sysfs,
            cgroup2fs,
            devpts,
        };

        dst: []const u8,
        src: Src,
    };
    pub const Input = union(enum) {
        closed,
        attach: sys.System.MycPort,
    };
    pub const Output = union(enum) {
        closed,
        log,
    };
    /// binary is a wantfs.Root with the binary at the root.
    init: wantfs.Root,
    args: []const []const u8,
    env: []const []const u8,
    /// wd is the working directory within the root.
    /// the shim will set this after entring the root before execing the child process.
    wd: []const u8,
    mounts: []Mount,
    stdin: Input,
    stderr: Output,
    stdout: Output,
};

// cspawn spawns a container
pub fn cspawn(io: std.Io, bsys: *sys.System, s: stores.RW, x: CSpawnTask) !struct { sys.FQJobID, *sys.Job } {
    const wo = s.wo();
    const task = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, wo, "linux.cspawn"),
        .input = try zigcelium.makeAnyValue(CSpawnTask, io, wo, x),
    };
    return try bsys.spawn(s.ro(), task);
}

pub fn createWorkTreeMountSrc(s: *sys.System, wt: *sys.WorkTree, perm: enum { wtrw, wtro }) !CSpawnTask.Mount.Src {
    const mport = try s.add_port(switch (perm) {
        .wtro => .{ .wt_ro = wt },
        .wtrw => .{ .wt_rw = wt },
    });
    return .{ .port = mport };
}

pub fn createHostPathMountSrc(s: *sys.System, p: []const u8, perm: enum { host_rw, host_ro }) !CSpawnTask.Mount.Src {
    const mport = try s.add_port(switch (perm) {
        .host_ro => .{ .host_ro = p },
        .host_rw => .{ .host_rw = p },
    });
    return .{ .port = mport };
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("spawn_test.zig");
}
