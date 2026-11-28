//! mach.zig is the per-architecture machine state: the registers a hart keeps
//! so a thread can be suspended and resumed.
//!
//! The definitions are duplicated here rather than imported, so a service can
//! hold a thread's state without depending on any one machine. The target picks
//! the definition, and this file exposes only `Thread`.
const std = @import("std");
const builtin = @import("builtin");

pub const Mach = switch (builtin.cpu.arch) {
    .riscv64 => @import("riscv64.zig"),
    .x86_64 => @import("amd64.zig"),
    .aarch64 => @import("arm64.zig"),
    else => @compileError("mach: no Thread for " ++ @tagName(builtin.cpu.arch)),
};

/// The machines by name, so a server can be told which machine its peer uses
/// even when that is not the machine this code is compiled for.
pub const riscv64 = @import("riscv64.zig");
pub const amd64 = @import("amd64.zig");
pub const arm64 = @import("arm64.zig");

pub const Thread = Mach.Thread;
pub const Space = Mach.Space;

/// elf loads a static riscv64 userspace image into a `Space`.
pub const elf = @import("elf.zig");
