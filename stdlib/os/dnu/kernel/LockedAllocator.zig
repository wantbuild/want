//! LockedAllocator serializes access to an inner allocator. A bare-metal
//! allocator such as a `FixedBufferAllocator` is not thread-safe, and the
//! kernel shares one allocator across every core. Store it at a stable
//! address: the `Allocator` `allocator()` returns points back at it.

const std = @import("std");
const mach = @import("dnu/mach");

pub const LockedAllocator = struct {
    inner: std.mem.Allocator,
    mu: Mutex = .{},

    pub fn init(inner: std.mem.Allocator) LockedAllocator {
        return .{ .inner = inner };
    }

    pub fn allocator(self: *LockedAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        return self.inner.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        return self.inner.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        return self.inner.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        self.inner.rawFree(memory, alignment, ret_addr);
    }
};

/// Mutex is the small spinlock that serializes the allocator. It is local to
/// this file so the allocator does not depend on the kernel's own lock type.
const Mutex = struct {
    mu: std.atomic.Mutex = .unlocked,

    fn lock(self: *Mutex) void {
        while (!self.mu.tryLock()) {
            mach.serviceTlbShootdown();
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *Mutex) void {
        self.mu.unlock();
    }
};
