//! save reproduces a running environment's user-visible state as an `Image`.
//!
//! The caller must first unschedule the identity: save walks its page table
//! and reads its hart state without taking any lock that would stop a running
//! identity. The walk uses `ptnodeList` to enumerate entries and `ptnodeGet`
//! to descend into child nodes and obtain frame capabilities; page contents are
//! copied through a scratch window mapped by the saver's own page table.
//!
//! Phase one saves ordinary RAM mappings as private `.seeded` copies. A later
//! phase will take a device list so shared and device-backed regions can be
//! identified and preserved instead of copied.

const std = @import("std");
const mach = @import("dnu/mach");
const svc = @import("dnu/svc");
const cap = svc.cap;
const image = @import("image.zig");

const Space = mach.Space;
const page_bytes: u64 = Space.PAGE_BYTES;

/// Saver is the context `save` needs: a capability client for the saver's own
/// identity, an allocator that owns the returned image's bytes, and a page
/// table over the saver's own root with a scratch window `save` can map frames
/// into while copying them.
pub const Saver = struct {
    caps: *cap.Client,
    io: std.Io,
    a: std.mem.Allocator,
    /// table is the saver's own page-table builder. It must be able to map
    /// `scratch_va` (either the path already exists or its node pools can
    /// allocate it).
    table: *cap.PageTable,
    /// scratch_va is a page-aligned virtual address in the saver's own space
    /// reserved for temporary frame mappings.
    scratch_va: u64,
    /// scratch_bytes is the size of the scratch window, at least one page.
    scratch_bytes: u64,
    /// place optionally chooses the physical address recorded in each saved
    /// mount. When null, the copied buffer's own address is used, which is
    /// suitable for in-process restore through `load`.
    place: ?*const fn (ctx: ?*anyopaque, len: usize) anyerror!image.LocalAddr = null,
    place_ctx: ?*anyopaque = null,

    /// save captures `id` into an Image; see the free function `save`.
    pub fn save(self: Saver, id: cap.IdentityCap) !image.Image {
        return saveImpl(self, id);
    }
};

/// Run is one leaf or block mapping found in the page table.
const Run = struct {
    va: u64,
    pages: u32,
    prot: image.Protect,
    /// node and slot name the entry the run came from, so its frame capability
    /// can be minted when the contents are copied.
    node: cap.Cap.Token,
    slot: u16,
};

/// save captures `id`'s state and memory into a self-contained `Image`.
/// The identity must already be unscheduled and quiesced by the caller.
pub fn saveImpl(s: Saver, id: cap.IdentityCap) !image.Image {
    if (s.scratch_bytes < page_bytes or s.scratch_va & (page_bytes - 1) != 0) return error.InvalidConfig;

    const state = try s.caps.getState(s.io, id.cap);
    const thread_bytes = try s.a.dupe(u8, std.mem.asBytes(&state));
    errdefer s.a.free(thread_bytes);

    const root = try s.caps.getRoot(s.io, id.cap);

    var runs: std.ArrayListUnmanaged(Run) = .empty;
    defer runs.deinit(s.a);

    try walk(&runs, s, root, Space.radix_levels - 1, 0);

    const mounts = try s.a.alloc(image.Mount, runs.items.len);
    errdefer s.a.free(mounts);

    var owned: std.ArrayListUnmanaged([]u8) = .empty;
    defer owned.deinit(s.a);
    errdefer for (owned.items) |data| s.a.free(data);

    for (runs.items, mounts) |run, *out| {
        const bytes_u64 = @as(u64, run.pages) * page_bytes;
        const bytes: usize = @intCast(bytes_u64);
        const data = try s.a.alloc(u8, bytes);
        try owned.append(s.a, data);
        try copyRun(s, run, data);

        const phys = if (s.place) |place|
            try place(s.place_ctx, bytes)
        else
            @intFromPtr(data.ptr);

        out.* = .{
            .dst = run.va,
            .len = run.pages,
            .protect = run.prot,
            .src = .{ .seeded = .{ .phys = phys, .data = data } },
        };
    }

    return .{ .thread = thread_bytes, .mounts = mounts };
}

/// save is the free-function form of `Saver.save`.
pub const save = saveImpl;

/// deinit releases everything a `save`-produced Image owns. It is safe only on
/// an Image produced by `save` (its mounts carry `.seeded` copies and no tags
/// or pipe lane lists).
pub fn deinit(a: std.mem.Allocator, img: image.Image) void {
    for (img.mounts) |m| switch (m.src) {
        .seeded => |s| a.free(s.data),
        else => {},
    };
    a.free(img.mounts);
    a.free(img.thread);
}

/// walk recursively enumerates the page-table node rooted at `node`, which
/// covers virtual addresses starting at `va_base` at radix `level`.
fn walk(runs: *std.ArrayListUnmanaged(Run), s: Saver, node: cap.Cap.Token, level: u4, va_base: u64) !void {
    var slot: u16 = 0;
    while (slot < 512) {
        const count: u16 = @min(cap.list_count, 512 - slot);
        const result = try s.caps.ptnodeList(s.io, node, 0, slot, count);
        if (result.len != count) return error.BadPageTable;
        for (result.entries[0..count], 0..) |raw, i| {
            const entry: Space.Entry = raw;
            if (!Space.entryPresent(entry)) continue;
            const at_slot: u16 = slot + @as(u16, @intCast(i));
            const shift: u6 = @intCast(Space.PAGE_LOG_BYTES + 9 * @as(u6, level));
            const va = va_base + (@as(u64, at_slot) << shift);
            if (Space.isKernelEntry(level, va, entry)) continue;

            if (level == 0 or Space.entryIsBlock(entry, level)) {
                const prot = Space.entryProt(entry);
                const pages: u32 = @as(u32, 1) << @intCast(9 * @as(u32, level));
                try runs.append(s.a, .{
                    .va = va,
                    .pages = pages,
                    .prot = .{ .read = prot.read, .write = prot.write, .execute = prot.execute },
                    .node = node,
                    .slot = at_slot,
                });
            } else {
                const child = try s.caps.ptnodeGet(s.io, node, 0, at_slot);
                if (child.info.kind != .node) return error.BadPageTable;
                try walk(runs, s, child.token, level - 1, va);
            }
        }
        slot += count;
    }
}

/// copyRun copies a mapping's frame contents into `dst`, mapping the frame in
/// bounded chunks through the saver's scratch window.
fn copyRun(s: Saver, run: Run, dst: []u8) !void {
    const entry = try s.caps.ptnodeGet(s.io, run.node, 0, run.slot);
    if (entry.info.kind != .frame) return error.BadPageTable;
    const frame = entry.token;

    const chunk_pages: u32 = @intCast(s.scratch_bytes / page_bytes);
    var done: u32 = 0;
    while (done < run.pages) {
        const n = @min(chunk_pages, run.pages - done);
        try s.table.mapLeaves(s.scratch_va, frame, done, n, .{ .read = true, .write = true, .execute = true });
        const src = @as([*]const u8, @ptrFromInt(s.scratch_va))[0 .. @as(usize, n) * @as(usize, @intCast(page_bytes))];
        const off: usize = @as(usize, done) * @as(usize, @intCast(page_bytes));
        @memcpy(dst[off..][0..src.len], src);
        s.table.unmapRange(s.scratch_va, @as(u64, n) * page_bytes) catch {};
        done += n;
    }
}
