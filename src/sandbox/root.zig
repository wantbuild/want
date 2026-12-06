//! sandbox is the host side of the usermode sandbox: the QEMU driver that boots
//! a dnu guest with the want process serving its service queues
//! (`src/sandbox/user.zig`), the virtio-fs service it hosts
//! (`src/sandbox/fs.zig`), and the host helper-process plumbing it shares with
//! the vm executor (`src/sandbox/proc.zig`). It is Linux-only.

/// spawnChild and Proc are the host helper-process plumbing (QEMU) shared with
/// the vm executor: the child leads its own process group and dies with want.
pub const spawnChild = @import("proc.zig").spawnChild;
pub const Proc = @import("proc.zig").Proc;

/// user is the QEMU usermode driver behind the `vm.*_u` ops: it boots the dnu
/// kernel with the task's ELF as PID 1 and serves the task's service queues.
pub const user = @import("user.zig");
pub const runUser = user.runUser;
pub const UserTask = user.UserTask;
pub const Mount = user.Mount;
pub const MountKind = user.MountKind;
pub const UserOutcome = user.Outcome;

/// fs is the host side of the usermode sandbox's virtio-fs service.
pub const fs = @import("fs.zig");

test {
    _ = @import("fs.zig");
}
