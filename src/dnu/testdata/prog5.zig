//! prog5 drives the MemPool-backed allocator. The host controls the role by
//! setting a0, which `entrypoint` hands to `main` as `init.regs[10]`:
//!   0 - allocate a page, write inside it, then write one byte before it;
//!   1 - allocate a page, write inside it, then write one byte after it;
//!   2 - allocate a page, write inside it, and exit with the value;
//!   3 - allocate a page, write inside it, free it, then write to it again;
//!   6 - allocate a page, grow it in place with `resize`, and write to the new
//!       part;
//!   7 - allocate two pages, then `remap` the first so it can grow; the move
//!       must preserve its contents;
//!   8 - allocate a page and then return an error, which the entry turns into a
//!       non-zero exit status.
//!
//! The before/after writes land on unmapped pages, so the hart faults; the
//! inside write proves the MemPool map took effect.

const std = @import("std");
const user = @import("user");
const svc = @import("svc");

/// mem_pipe and caps_pipe are the addresses the host maps the DynMem and
/// capability pipes at. They are repeated from `test_shared.zig`, which this
/// module cannot import without colliding with the rvm module's own copy.
const mem_pipe: usize = 0x1_0000_4000;
const caps_pipe: usize = 0x1_0000_8000;

/// heap_base is where the page allocator starts handing out memory: above the
/// program's image and stack, and clear of the device mappings.
const heap_base: u64 = 0x4_0000_0000;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn main(init: user.Init) !void {
    const role = init.regs[10];
    const a = init.alloc;
    const block = a.alloc(u8, user.page_size) catch user.exit(0xdead);
    const p = block.ptr;
    p[0] = 1; // inside the mapping: must succeed

    switch (role) {
        0 => (p - 1)[0] = 2, // before the mapping: faults
        1 => p[block.len] = 3, // after the mapping: faults
        6 => {
            // resize extends the block that sits at the bump pointer, so the
            // fresh page can be written immediately.
            if (!a.resize(block, 2 * user.page_size)) user.exit(0xee);
            p[user.page_size] = 7;
            user.exit(0x77);
        },
        7 => {
            // A second allocation means the first block is no longer at the
            // bump pointer, so remap has to relocate it before growing.
            const other = a.alloc(u8, user.page_size) catch user.exit(0xdd);
            other[0] = 9;
            const before = p[0]; // the old address is unmapped by the move
            const moved = a.remap(block, 2 * user.page_size) orelse user.exit(0xcc);
            if (moved[0] != before) user.exit(0xbb); // contents survived the move
            if (other[0] != 9) user.exit(0xaa); // the neighbour is untouched
            moved[user.page_size] = 8; // the grown part is mapped
            user.exit(0x88);
        },
        8 => return error.AllocFailed,
        3 => {
            // free unmounts the pages and returns the capability, so the block
            // is gone and the store faults.
            a.free(block);
            p[0] = 4;
        },
        else => user.exit(p[0]),
    }
    user.exit(0);
}

comptime {
    // Giving both queues lets the entry wire the two service clients and build
    // the PageAllocator that `main` sees as `init.alloc`.
    user.entrypoint(&main, .{
        .caps_queue = @as([*]const u8, @ptrFromInt(caps_pipe))[0..svc.caps.Client.pipe_config.size()],
        .mem_queue = @as([*]const u8, @ptrFromInt(mem_pipe))[0..svc.mem.Client.pipe_config.size()],
        .alloc_base = heap_base,
    });
}
