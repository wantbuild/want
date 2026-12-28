//! root.zig is the vm executor module's public surface. The machine-mode task
//! API lives in `mtasks.zig`, the usermode task API in `utasks.zig`, and the
//! QEMU implementation in `Executor.zig`; everything is re-exported here so the
//! op surface reads from one place.
const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const qemu = @import("qemu");

const utasks = @import("utasks.zig");
/// Mount, MemPrefix, and the usermode task shapes live in `utasks.zig`.
pub const Mount = utasks.Mount;
pub const MemPrefix = utasks.MemPrefix;
/// AMD64UTask, RISCV64UTask, and ARM64UTask are the `vm.<arch>_u` inputs. The
/// guest architecture is the op name, not the task: the same shape runs an
/// amd64 or riscv64 usermode image under dnu with the host serving its queues.
pub const AMD64UTask = utasks.AMD64UTask;
pub const RISCV64UTask = utasks.RISCV64UTask;
pub const ARM64UTask = utasks.ARM64UTask;
/// AMD64UOutcome and RISCV64UOutcome are what `vm.<arch>_u` returns: the final
/// CPU state and the collected filesystems.
pub const AMD64UOutcome = utasks.UOutcome(@FieldType(utasks.AMD64UTask, "thread"));
pub const RISCV64UOutcome = utasks.UOutcome(@FieldType(utasks.RISCV64UTask, "thread"));
/// OP_AMD64_U, OP_RISCV64_U, and OP_LOAD_ELF are the usermode ops: their task
/// and result shapes live in `utasks.zig`.
pub const OP_AMD64_U = utasks.OP_AMD64_U;
pub const OP_RISCV64_U = utasks.OP_RISCV64_U;
pub const OP_LOAD_ELF = utasks.OP_LOAD_ELF;
pub const LoadElfTask = utasks.LoadElfTask;
pub const LoadElfResult = utasks.LoadElfResult;

/// The wire (mycelium) shape of each usermode task, derived from the data
/// model in `utasks.zig`. These live at the boundary, not in the data model.
pub const MycAMD64UTask = zigcelium.typeOfMarshal(AMD64UTask);
pub const MycRISCV64UTask = zigcelium.typeOfMarshal(RISCV64UTask);
pub const MycARM64UTask = zigcelium.typeOfMarshal(ARM64UTask);

const mtasks = @import("mtasks.zig");
/// The machine-mode task API lives in `mtasks.zig`. `MachineTask` is the input
/// to every vm.<arch> operator; the device and result types it names are
/// re-exported alongside it. A device's variants carry their own backend types
/// (`Device.Network`, `Device.Block`, ...); the aliases below are the handles
/// callers reach for most often.
pub const Device = mtasks.Device;
pub const DeviceMount = mtasks.DeviceMount;
pub const CharDevice = mtasks.CharDevice;
pub const ShmRegion = mtasks.ShmRegion;
pub const MachineTask = mtasks.MachineTask;
/// NetBackend is the backend of one `Device.Network`.
pub const NetBackend = mtasks.Device.Network.Backend;
pub const LogSink = mtasks.MachineTask.LogSink;
pub const Output = mtasks.VmResult.Output;
pub const VmResult = mtasks.VmResult;
pub const OP_AMD64 = mtasks.OP_AMD64;
pub const OP_ARM64 = mtasks.OP_ARM64;
pub const OP_RISCV64 = mtasks.OP_RISCV64;

/// ENV_QEMU names the directory holding the QEMU system emulators.
pub const ENV_QEMU = qemu.ENV_QEMU;

/// Executor is the QEMU-backed VM executor. Its implementation lives in
/// `Executor.zig`; it is re-exported here so the module's public surface reads
/// from one place.
pub const Executor = @import("Executor.zig").Executor;

/// fsUsesCache reports whether an FS spec includes a persistent cache layer,
/// including through recursive overlay layers.
fn fsUsesCache(fs: FS) bool {
    return switch (fs) {
        .cache => true,
        .overlay => |o| fsUsesCache(o.write.*) or fsUsesCache(o.read.*),
        else => false,
    };
}

/// usermodeMountsUseCache reports whether a usermode mount table includes a
/// persistent cache filesystem.
fn usermodeMountsUseCache(mounts: []const utasks.Mount) bool {
    for (mounts) |m| switch (m.src) {
        .virtiofs => |fs| if (fsUsesCache(fs)) return true,
        else => {},
    };
    return false;
}

/// taskUsesCache reports whether a vm.<arch> task is non-hermetic: it declares
/// a `cache` share (state that persists across runs) or any network interface
/// (traffic that is not a function of the task). Such a result must not be
/// served from (or stored in) the executor's result cache. The input is
/// decoded into a scratch arena; an input that cannot be decoded is reported
/// as using a cache so a malformed task is never cached. A `drive` is
/// different: it is fresh per run, so it does not make the task non-hermetic.
pub fn taskUsesCache(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, task: sys.Task) bool {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const t = sys.unmarshalTask(
        .{
            .{ "amd64", OP_AMD64, MachineTask },
            .{ "arm64", OP_ARM64, MachineTask },
            .{ "riscv64", OP_RISCV64, MachineTask },

            .{ "amd64_u", OP_AMD64_U, AMD64UTask },
            .{ "riscv64_u", OP_RISCV64_U, RISCV64UTask },
        },
        exec_root.task_marshaller,
        arena.allocator(),
        io,
        ro,
        task,
    ) catch return true;
    switch (t) {
        .amd64, .arm64, .riscv64 => |vm_task| {
            for (vm_task.devices) |d| switch (d.backend) {
                // A persistent named cache is state shared across runs.
                .virtiofs => |v| if (fsUsesCache(v.fs)) return true,
                .net => return true,
                else => {},
            };
        },
        .amd64_u => |u_task| {
            if (usermodeMountsUseCache(u_task.mounts)) return true;
        },
        .riscv64_u => |u_task| {
            if (usermodeMountsUseCache(u_task.mounts)) return true;
        },
    }
    return false;
}

/// FSRef is the recursive edge of FS: a Ref to the enclosing FS Tree.
const FSRef = myc.SelfRef();

/// FSShape is the annotation shape of FS with recursive edges replaced by
/// FSRef. Its auto-marshaled type is the node of the FS Tree descriptor.
const FSShape = union(enum) {
    scratch: u64,
    snapshot: wantfs.Segment,
    overlay: Overlay,
    port: sys.System.MycPort,
    cache: Cache,

    pub const Overlay = struct {
        write: FSRef,
        read: FSRef,
    };

    pub const Cache = struct {
        port: sys.System.MycPort,
        max_size: u64,
    };
};

const fs_shape_marshaller: zigcelium.Marshaller = .{ .marshalRefOpaque = wantfs.ref_opaque };
const FSWire = myc.Tree(fs_shape_marshaller.typeOfMarshal(FSShape));

// FS is a spec for a filesystem to provide to a guest.
pub const FS = union(enum) {
    // scratch is the maximum size of a writable filesystem
    scratch: u64,
    // snapshot must be a full file segment, it must remain read-only
    snapshot: wantfs.Segment,
    overlay: Overlay,
    /// port serves the host directory (read-only or writable) with
    /// permission mapping, as one entry in the mount table.
    /// If this port is not for an fs type object, then an error is returned.
    port: sys.System.MycPort,

    cache: Cache, // named cache provided by build system

    /// Overlay is a writable upper over a read-only lower, each itself an
    /// FS spec. The layers are boxed as Refs into the recursive FS Tree.
    pub const Overlay = struct {
        write: *const FS,
        read: *const FS,
    };

    pub const Cache = struct {
        /// port is a cache capability obtained from the System port's cache
        /// method; the executor resolves its name under its own state dir.
        port: sys.System.MycPort,
        max_size: u64,
    };

    pub const myceliumWire = FSWire;

    pub fn myceliumMarshal(self: FS, io: std.Io, wo: stores.WO) anyerror!FSWire {
        const shape: FSShape = switch (self) {
            .scratch => |v| .{ .scratch = v },
            .snapshot => |seg| .{ .snapshot = seg },
            .overlay => |o| blk: {
                const w = try FS.myceliumMarshal(o.write.*, io, wo);
                const r = try FS.myceliumMarshal(o.read.*, io, wo);
                const w_ref = try myc.post(FSWire, io, wo, w);
                const r_ref = try myc.post(FSWire, io, wo, r);
                break :blk .{ .overlay = .{
                    .write = .{ .cid = w_ref.cid },
                    .read = .{ .cid = r_ref.cid },
                } };
            },
            .port => |p| .{ .port = p },
            .cache => |c| .{ .cache = .{ .port = c.port, .max_size = c.max_size } },
        };
        const node = try fs_shape_marshaller.marshal(FSShape, io, wo, shape);
        return .{ .node = node };
    }

    pub fn myceliumUnmarshal(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wire: FSWire) anyerror!FS {
        const shape = try fs_shape_marshaller.unmarshal(FSShape, alloc, io, ro, wire.node);
        return switch (shape) {
            .scratch => |v| .{ .scratch = v },
            .snapshot => |seg| .{ .snapshot = seg },
            .overlay => |o| blk: {
                const w_wire = try myc.load(FSWire, io, ro, .{ .cid = o.write.cid });
                const w = try alloc.create(FS);
                errdefer alloc.destroy(w);
                w.* = try FS.myceliumUnmarshal(io, alloc, ro, w_wire);
                const r_wire = try myc.load(FSWire, io, ro, .{ .cid = o.read.cid });
                const r = try alloc.create(FS);
                errdefer alloc.destroy(r);
                r.* = try FS.myceliumUnmarshal(io, alloc, ro, r_wire);
                break :blk .{ .overlay = .{ .write = w, .read = r } };
            },
            .port => |p| .{ .port = p },
            .cache => |c| .{ .cache = .{ .port = c.port, .max_size = c.max_size } },
        };
    }
};

test {
    _ = @import("root_test.zig");
    _ = @import("native_test.zig");
    _ = @import("vhost_net.zig");
    _ = @import("fs.zig");
}
