const dnu = @import("dnu.zig");
const kernel = dnu.kernel;

const Manifest = @This();

pub const Pipe = struct {
    size: u64,
};

/// Contents are the contents of memory.
pub const Contents = union(enum) {
    // ro: is a read-only segment
    ro: []const u8,
    rw_bytes: u64,
    timer,
    /// pipe is a ring mounted in two places.
    pipe: packed struct(u32) { index: u31, chiral: bool },
    dynmem: packed struct(u64) { max_pages: u64 },
};

pub const Mount = struct {
    addr: usize,
    contents: Contents,
};
pub const ThreadSpec = struct {
    state: rvm.ThreadState,
    mounts: []const Mount,
};

threads: []ThreadSpec,
pipes: []Pipe,

// apply applys the manifest to the hypervisor
pub fn apply(self: Manifest, hv: *kernel.Kernel) !ID {
    const id = try hv.create();
    return id;
}

const std = @import("std");

pub fn initHV(self: Manifest, io: std.Io, a: std.mem.Allocator) !Hypervisor {
    var hv = Hypervisor.init(io, a);
    const id = try self.apply(&hv);
    std.debug.assert(id == 1);
    return hv;
}
