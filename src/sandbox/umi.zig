//! A user-mode image (UMI): the initial memory regions and entry state a guest
//! starts from.
//!
//! A UMI is run in image mode: the child maps the regions into its own address
//! space (they are ordinary `mmap`s, not filesystem mounts), parks under
//! `ptrace`, and the tracer points its program counter and stack pointer at
//! `entry`/`stack` before releasing it. There is no `execve` in image mode,
//! because `execve` replaces the whole address space and would discard exactly
//! the regions the image describes.
//!
//! The image defines code and data only; the initial thread's stack contents
//! (`argc`/`argv`/`envp`/auxiliary vector) are not built yet, so a UMI guest
//! must not rely on them. Building that stack, and serving regions from the
//! handler instead of real memory, are future work.

/// UMI describes the memory a guest starts with.
pub const UMI = struct {
    /// Guest virtual address the guest starts executing at.
    entry: u64,
    /// Guest stack pointer. The sandbox maps `stack_size` bytes ending here.
    stack: u64,
    /// Size of the initial stack mapping.
    stack_size: usize = 1 << 20,
    /// Regions mapped before the guest runs.
    regions: []const Region = &.{},

    /// Region is one mapped span. `contents` is copied to `addr` after the map,
    /// so the mapping is at least `contents.len` bytes.
    pub const Region = struct {
        addr: u64,
        contents: []const u8 = "",
        perm: Perm = .{ .read = true, .execute = true },
    };

    /// Perm is the protection a region is mapped with.
    pub const Perm = struct {
        read: bool = true,
        write: bool = false,
        execute: bool = false,
    };
};
