//! handoff is the boot-to-userspace ABI: the `Handoff` the launcher hands
//! ID 1, and the `Slice` helper its fields use. The launcher and the `user`
//! library re-export them, so the boot and userspace share one definition.

const std = @import("std");
const dev = @import("dnu/dev");
const svc = @import("dnu/svc");
const cap = svc.cap;
/// cap_token_bytes is the size of one capability token slot.
pub const cap_token_bytes = @sizeOf(cap.Cap.Token);

/// page_bytes is the page size the handoff's memory helpers map at.
const page_bytes: u64 = 4096;

const image = @import("image.zig");
const Slice = image.Slice;

/// max_memory_pieces bounds the tokens a `memory` run may name. A boot
/// decomposes a range into at most `2 * log2(bytes)` aligned power-of-two
/// pieces, so 64 covers any region a machine hands over.
pub const max_memory_pieces = 64;

/// memory_slots is the slot count a boot image declares for the memory
/// capability region: one slot per token the `memory` run may hold.
pub const memory_slots: u32 = max_memory_pieces;

/// ptt_slots is the slot count a boot image declares for the bootstrap
/// page-table pool run: one slot per level (0, 1, 2).
pub const ptt_slots: u32 = 3;

/// max_ptt_pages bounds each bootstrap page-table node pool (levels 0, 1, 2).
/// The launcher sizes the pools to the memory window and records the actual
/// counts in the Handoff; this bound keeps the old 8 GiB supported envelope.
pub const max_ptt_pages: [3]u16 = .{ 4096, 32, 32 };

/// pttPagesFor returns bootstrap page-table node counts for a memory window of
/// `total_bytes`, clamped to `max_ptt_pages`. Each level-0 node covers 512
/// leaves (2 MiB), each level-1 node covers 512 level-0 nodes (1 GiB), and one
/// level-2 node covers the whole supported window. The memory window starts at
/// a 2 MiB- and 1 GiB-aligned address, so no partial leaf table is needed.
pub fn pttPagesFor(total_bytes: u64) [3]u16 {
    const l0_bytes: u64 = 512 * page_bytes;
    const l1_bytes: u64 = 512 * l0_bytes;
    const l0_need = @max(@as(u64, 1), std.math.divCeil(u64, total_bytes, l0_bytes) catch std.math.maxInt(u64));
    const l1_need = @max(@as(u64, 1), std.math.divCeil(u64, total_bytes, l1_bytes) catch std.math.maxInt(u64));
    return .{
        nextPow2U16(l0_need, max_ptt_pages[0]),
        nextPow2U16(l1_need, max_ptt_pages[1]),
        1,
    };
}

fn nextPow2U16(n: u64, limit: u16) u16 {
    var p: u64 = 1;
    while (p < n and p < limit) p <<= 1;
    return @intCast(@min(p, @as(u64, limit)));
}

/// run_header_bytes is the head of a capability run: a u32 live-token count
/// followed by the tokens. The launcher writes runs into the regions the
/// image declares; userspace reads them back with `runTokens`.
pub const run_header_bytes = 8;

/// writeRun writes `tokens` into the head of a capability run.
pub fn writeRun(region: []u8, tokens: []const cap.Cap.Token) void {
    std.mem.writeInt(u32, region[0..4], @intCast(tokens.len), .little);
    const p: [*]cap.Cap.Token = @ptrCast(@alignCast(region.ptr + run_header_bytes));
    @memcpy(p[0..tokens.len], tokens);
}

/// runCount is the number of live tokens `region`'s run holds.
pub fn runCount(region: []const u8) u32 {
    return std.mem.readInt(u32, region[0..4], .little);
}

/// runTokens is the run's live tokens, at offset `run_header_bytes`.
pub fn runTokens(region: []const u8) []const cap.Cap.Token {
    const count = runCount(region);
    const p: [*]const cap.Cap.Token = @ptrCast(@alignCast(region.ptr + run_header_bytes));
    return p[0..count];
}

/// mountMemory mounts every token of a memory run at `base + offset`,
/// concatenated, and returns the total length mapped. The pieces are
/// power-of-two prefixes (a capability names nothing else), but taken together
/// they cover the whole region the boot granted, not just the largest prefix
/// that fits.
pub fn mountMemory(caps: *svc.kernel.Client, io: std.Io, id: cap.Cap.Token, tokens: []const cap.Cap.Token, ptt: []const cap.Cap.Token, ptt_pages: [3]u16, base: u64) !u64 {
    return (try mountMemoryTable(caps, io, id, tokens, ptt, ptt_pages, base)).end;
}

/// MountedMemory is what `mountMemoryTable` returns: the byte length mapped and
/// the page table that did it, so the caller can keep editing it (for example
/// to drop a mapping before handing a page to the kernel).
pub const MountedMemory = struct { end: u64, table: svc.pagetable.PageTable };

/// mountMemoryTable is `mountMemory` but hands back the table it built. `ptt`
/// are the bootstrap page-table node pools (levels 0, 1, 2) the launcher minted
/// for `id`; the table draws its interior nodes from them.
pub fn mountMemoryTable(caps: *svc.kernel.Client, io: std.Io, id: cap.Cap.Token, tokens: []const cap.Cap.Token, ptt: []const cap.Cap.Token, ptt_pages: [3]u16, base: u64) !MountedMemory {
    const root = try caps.getRoot(io, id);
    var table = svc.pagetable.PageTable.init(&caps.page_table, io, root, 4);
    if (ptt.len >= 3) {
        table.setPool(0, ptt[0], ptt_pages[0]);
        table.setPool(1, ptt[1], ptt_pages[1]);
        table.setPool(2, ptt[2], ptt_pages[2]);
    }
    // Map leaves, not blocks: a process unmounts sub-runs of its own memory
    // window to hand pages to the kernel, and a leaf mapping comes apart
    // without needing a page-table node allocator. `mintRun` still names the
    // whole contiguous run via `getSpan`.
    var total: u64 = 0;
    for (tokens) |tok| {
        const size = try caps.cap.memSize(io, tok);
        try table.mapLeaves(base + total, tok, 0, size / page_bytes, .{ .read = true, .write = true, .execute = true });
        total += size;
    }
    return .{ .end = total, .table = table };
}

/// Handoff is the environment a child process sets itself up from: the mounts
/// the launcher installed, tagged with the services on them, and the entropy
/// that seeds the child's random service.
pub const Handoff = extern struct {
    mounts: Slice(Mount),
    entropy: [32]u8,
    /// ptt_pages are the actual node counts the launcher minted for the
    /// bootstrap page-table pools (levels 0, 1, 2).
    ptt_pages: [3]u16,

    /// Mount describes what the child should expect to see.
    /// It does not include hardware addresses or other information only visible to the caller.
    pub const Mount = extern struct {
        /// matches the corresponding image.Mount
        dst: u64,
        /// matches the corresponding field in image.Mount
        /// it is measured in pages.
        len: u32,
        /// protect is the `image.Protect` backing bits.
        protect: u8 = 7,
        /// matches the corresponding field in image.Mount
        tags: Slice(Slice(u8)),

        source: Source,
        source_tag: SourceType,

        /// Source is tagged with SourceType from the image format.
        pub const Source = extern union {
            mem: extern struct {},
            seeded: extern struct {},
            fill: u8,
            dev_pipe: Pipe,
            dev_dynpipe: Pipe,
            dev_virtio: image.Mount.Virtio,
            dev_uart: image.Device.UART,

            pub const Pipe = extern struct {
                lanes: Slice(dev.LaneSpec),
                side: dev.Origin,
            };
        };

        pub const SourceType = image.SourceType;
    };

    /// initSave lays the handoff's wire form down in `a`'s buffer, whose first
    /// byte is `base`. Every pointer the handoff carries is stored as an
    /// offset from `base`, so the bytes are valid in any address space; a
    /// child rebuilds real pointers from its own view of `base` with
    /// `initLoad`. The first allocation is the handoff's own header, so the
    /// caller copies the returned struct to `base` after init.
    pub fn initSave(a: std.mem.Allocator, base: [*]u8, img: image.Image, entropy: [32]u8, ptt_pages: [3]u16) !Handoff {
        _ = try a.alloc(u8, @sizeOf(Handoff));
        const mounts = try a.alloc(Mount, img.mounts.len);
        for (img.mounts, mounts) |src, *dst| dst.* = try mountOf(a, base, src);
        var h = Handoff{ .mounts = Slice(Mount).init(mounts), .entropy = entropy, .ptt_pages = ptt_pages };
        if (h.mounts.ptr) |p| h.mounts.ptr = offsetPtr(base, p);
        return h;
    }

    /// initLoad rebuilds a useable `Handoff` from the wire form at `base`:
    /// every stored slice pointer is an offset from `base`, converted here to
    /// a real pointer in the caller's address space. `base` is where the
    /// caller read the wire form (for ID 1, the last register's value), so
    /// the loaded handoff names memory the caller can actually reach.
    pub fn initLoad(base: [*]u8, src: *const Handoff) Handoff {
        var h = src.*;
        if (h.mounts.ptr) |p| h.mounts.ptr = loadPtr(base, p);
        const mounts: []Mount = if (h.mounts.ptr) |p|
            p[0..@intCast(h.mounts.len)]
        else blk: {
            var empty: [0]Mount = .{};
            break :blk empty[0..0];
        };
        for (mounts, 0..) |_, mi| {
            if (mounts[mi].tags.ptr) |p| _ = p;
            mounts[mi].tags.ptr = loadPtr(base, mounts[mi].tags.ptr);
            const tags: []Slice(u8) = if (mounts[mi].tags.ptr) |p|
                p[0..@intCast(mounts[mi].tags.len)]
            else blk: {
                var empty: [0]Slice(u8) = .{};
                break :blk empty[0..0];
            };
            for (tags, 0..) |_, ti| {
                if (tags[ti].ptr) |p| _ = p;
                tags[ti].ptr = loadPtr(base, tags[ti].ptr);
            }
            switch (mounts[mi].source_tag) {
                .dev_pipe, .dev_dynpipe => mounts[mi].source.dev_pipe.lanes.ptr = loadPtr(base, mounts[mi].source.dev_pipe.lanes.ptr),
                else => {},
            }
        }
        return h;
    }

    /// offsetPtr is `*p - base`, stored in a pointer so it survives the wire
    /// untouched.
    fn offsetPtr(base: [*]u8, p: anytype) @TypeOf(p) {
        return @ptrFromInt(@intFromPtr(p) - @intFromPtr(base));
    }

    /// loadPtr is the inverse of `offsetPtr`: `base + offset`.
    fn loadPtr(base: [*]u8, p: anytype) @TypeOf(p) {
        return @ptrFromInt(@intFromPtr(base) + @intFromPtr(p));
    }

    /// mountOf is one `image.Mount` in its child-visible form. Sources the
    /// launcher materializes (a seeded host blob, a capability region, the
    /// handoff span itself) all read as plain memory at dst; only a fill's
    /// byte and a pipe's lane list and side carry something a child must act
    /// on. The tag is the image's own, so a child can tell the memory kinds
    /// apart even though the payload union carries just the plain cases. All
    /// slices are copied into the handoff and stored as offsets from `base`.
    fn mountOf(a: std.mem.Allocator, base: [*]u8, m: image.Mount) !Mount {
        var tags = Slice(Slice(u8)).empty();
        if (m.tags.len != 0) {
            const tags_buf = try a.alloc(Slice(u8), m.tags.len);
            for (m.tags, tags_buf) |tag, *out| {
                var t = Slice(u8).init(try a.dupe(u8, tag));
                if (t.ptr) |p| t.ptr = offsetPtr(base, p);
                out.* = t;
            }
            tags = Slice(Slice(u8)).init(tags_buf);
            if (tags.ptr) |p| tags.ptr = offsetPtr(base, p);
        }

        var out: Mount = .{
            .dst = m.dst,
            .len = m.len,
            .protect = @intCast(@as(u3, @bitCast(m.protect))),
            .tags = tags,
            .source = .{ .mem = .{} },
            .source_tag = std.meta.activeTag(m.src),
        };
        switch (m.src) {
            .mem, .cap_mem, .cap_compute, .cap_ptt, .handoff => {},
            .seeded => out.source = .{ .seeded = .{} },
            .fill => |f| out.source = .{ .fill = f.byte },
            .dev_virtio => |v| out.source = .{ .dev_virtio = v },
            .dev_pipe => |p| {
                var pipe = pipeOf(try a.dupe(dev.LaneSpec, p.config.slice()), p.side);
                if (pipe.lanes.ptr) |q| pipe.lanes.ptr = offsetPtr(base, q);
                out.source = .{ .dev_pipe = pipe };
            },
            .dev_dynpipe => |p| {
                var pipe = pipeOf(try a.dupe(dev.LaneSpec, p.initial_config.slice()), p.side);
                if (pipe.lanes.ptr) |q| pipe.lanes.ptr = offsetPtr(base, q);
                out.source = .{ .dev_dynpipe = pipe };
            },
        }
        return out;
    }

    fn pipeOf(lanes: []dev.LaneSpec, side: dev.Origin) Mount.Source.Pipe {
        return .{
            .lanes = Slice(dev.LaneSpec).init(lanes),
            .side = side,
        };
    }
};

/// withTag reports whether mount `m` carries `tag`.
pub fn withTag(m: Handoff.Mount, tag: []const u8) bool {
    for (m.tags.slice()) |t| {
        if (std.mem.eql(u8, t.slice(), tag)) return true;
    }
    return false;
}

/// findTag returns the first mount carrying `tag`, or null.
pub fn findTag(h: *const Handoff, tag: []const u8) ?Handoff.Mount {
    for (h.mounts.slice()) |m| {
        if (withTag(m, tag)) return m;
    }
    return null;
}

/// findSource returns the first mount whose image source kind is `kind`, or
/// null. It is how a child finds the memory and compute capability runs.
pub fn findSource(h: *const Handoff, kind: Handoff.Mount.SourceType) ?Handoff.Mount {
    for (h.mounts.slice()) |m| {
        if (m.source_tag == kind) return m;
    }
    return null;
}

/// VirtiofsRegion is one virtio-fs service region found in a handoff: the
/// guest mapping (`dst` and `bytes`) and the device-visible physical base from
/// the service tag.
pub const VirtiofsRegion = struct {
    dst: u64,
    bytes: u64,
    phys: u64,
};

/// virtiofsRegion returns the region `m` describes when it carries a valid
/// virtio-fs service tag, or null.
pub fn virtiofsRegion(m: Handoff.Mount) ?VirtiofsRegion {
    for (m.tags.slice()) |t| {
        const phys = image.parseVirtiofsTag(t.slice()) orelse continue;
        return .{ .dst = m.dst, .bytes = @as(u64, m.len) * page_bytes, .phys = phys };
    }
    return null;
}

/// findVirtiofs returns the first virtio-fs service region in `h`, or null.
pub fn findVirtiofs(h: *const Handoff) ?VirtiofsRegion {
    for (h.mounts.slice()) |m| {
        if (virtiofsRegion(m)) |r| return r;
    }
    return null;
}
