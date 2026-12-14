//! root.zig is the vm executor module's public surface. The machine-mode task
//! API lives in `mtasks.zig`, the usermode task API in `utasks.zig`, and the
//! QEMU implementation in `Executor.zig`; everything is re-exported here so the
//! op surface reads from one place.
const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const zigcelium = @import("zigcelium");

const mtasks = @import("mtasks.zig");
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

/// The wire (mycelium) shape of each usermode task, derived from the data
/// model in `utasks.zig`. These live at the boundary, not in the data model.
pub const MycAMD64UTask = zigcelium.typeOfMarshal(AMD64UTask);
pub const MycRISCV64UTask = zigcelium.typeOfMarshal(RISCV64UTask);
pub const MycARM64UTask = zigcelium.typeOfMarshal(ARM64UTask);

/// The machine-mode task API lives in `mtasks.zig`. `MachineTask` is the input
/// to every vm.<arch> operator; the device, stdio, and result types it names
/// are re-exported alongside it.
pub const NetBackend = mtasks.NetBackend;
pub const NetworkConfig = mtasks.NetworkConfig;
pub const FSSource = mtasks.FSSource;
pub const FSMount = mtasks.FSMount;
pub const FSBackend = mtasks.FSBackend;
pub const ShmRegion = mtasks.ShmRegion;
pub const DeviceBackend = mtasks.DeviceBackend;
pub const DeviceMount = mtasks.DeviceMount;
pub const StdioIn = mtasks.StdioIn;
pub const StdioOut = mtasks.StdioOut;
pub const Stdio = mtasks.Stdio;
pub const MachineTask = mtasks.MachineTask;
pub const BlockDev = mtasks.BlockDev;
pub const LoadElfTask = mtasks.LoadElfTask;
pub const LoadElfResult = mtasks.LoadElfResult;
pub const OP_AMD64 = mtasks.OP_AMD64;
pub const OP_ARM64 = mtasks.OP_ARM64;
pub const OP_RISCV64 = mtasks.OP_RISCV64;
pub const OP_AMD64_U = mtasks.OP_AMD64_U;
pub const OP_RISCV64_U = mtasks.OP_RISCV64_U;
pub const ENV_QEMU = mtasks.ENV_QEMU;
pub const Output = mtasks.Output;
pub const VmResult = mtasks.VmResult;

/// Executor is the QEMU-backed VM executor. Its implementation lives in
/// `Executor.zig`; it is re-exported here so the module's public surface reads
/// from one place.
pub const Executor = @import("Executor.zig").Executor;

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
                .fs => |f| for (f.mounts) |m| switch (m.src) {
                    .cache => return true,
                    else => {},
                },
                .net => return true,
                else => {},
            };
        },
        .amd64_u, .riscv64_u => {
            // The `utasks.Mount` shape has no networking variant and no
            // persistent cache, so a usermode task is hermetic.
        },
    }
    return false;
}

test {
    _ = @import("root_test.zig");
    _ = @import("vhost_net.zig");
    _ = @import("fs.zig");
}
