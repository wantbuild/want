//! Arena is a thread-safe arena allocator, private to the want executor:
//! allocations are served from an ArenaAllocator under a mutex, so the
//! concurrent tasks of one want.plan / want.build job may share it, and a
//! single deinit releases everything at once. It is the bulk-freeing
//! allocator for a job's transient host data: anything that must outlive the
//! job belongs in a store (marshalled), not here.

const std = @import("std");

pub const Arena = struct {
    io: std.Io,
    lock: std.Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,

    pub fn init(io: std.Io, child: std.mem.Allocator) Arena {
        return .{ .io = io, .arena = std.heap.ArenaAllocator.init(child) };
    }

    /// deinit releases every allocation served through allocator().
    pub fn deinit(self: *Arena) void {
        self.arena.deinit();
    }

    pub fn allocator(self: *Arena) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Arena = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const inner = self.arena.allocator();
        return inner.vtable.alloc(inner.ptr, len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Arena = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const inner = self.arena.allocator();
        return inner.vtable.resize(inner.ptr, memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Arena = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const inner = self.arena.allocator();
        return inner.vtable.remap(inner.ptr, memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Arena = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const inner = self.arena.allocator();
        inner.vtable.free(inner.ptr, memory, alignment, ret_addr);
    }
};

test "arena serves allocations and frees them at once" {
    var arena = Arena.init(std.testing.io, std.testing.allocator);
    defer arena.deinit();

    const a = arena.allocator();
    const one = try a.alloc(u8, 16);
    const two = try a.alloc(u32, 4);
    try std.testing.expectEqual(@as(usize, 16), one.len);
    try std.testing.expectEqual(@as(usize, 4), two.len);
    // The testing allocator sees no leaks when the arena is deinited.
}
