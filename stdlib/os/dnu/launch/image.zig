const std = @import("std");
const dev = @import("dnu/dev");
const svc = @import("dnu/svc");

/// TAG_SVC_CAP is the tag that marks a pipe mount as the capability service's
/// queue; the launcher attaches ID 1's capability server at its `dst`.
pub const TAG_SVC_CAP = "dnu/svc/cap";
/// TAG_SVC_VIRTIOFS marks a mount whose region is a virtio-fs service. The
/// tag carries the device-visible physical base after a colon, in hex:
/// `dnu/svc/virtiofs:<phys>`. The mount's `dst` and `len` name the guest
/// mapping, so the tag carries only what the handoff source does not already
/// expose to the service side. The parser and formatter live beside this
/// definition so both ends agree on the wire form.
pub const TAG_SVC_VIRTIOFS = "dnu/svc/virtiofs";

/// parseVirtiofsTag returns the physical base encoded in a virtio-fs service
/// tag, or null when `tag` is not a virtio-fs tag or is malformed.
pub fn parseVirtiofsTag(tag: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, tag, TAG_SVC_VIRTIOFS)) return null;
    const rest = tag[TAG_SVC_VIRTIOFS.len..];
    if (rest.len < 2 or rest[0] != ':') return null;
    var hex = rest[1..];
    if (hex.len >= 2 and hex[0] == '0' and (hex[1] == 'x' or hex[1] == 'X')) hex = hex[2..];
    if (hex.len == 0 or hex.len > 16) return null;
    return std.fmt.parseInt(u64, hex, 16) catch null;
}

/// virtiofsTag allocates the canonical service tag carrying `phys`.
pub fn virtiofsTag(a: std.mem.Allocator, phys: u64) ![]u8 {
    return std.fmt.allocPrint(a, "{s}:{x}", .{ TAG_SVC_VIRTIOFS, phys });
}
/// TAG_CAP_MEM and TAG_CAP_COMPUTE tag the capability runs the launcher fills: the
/// memory the first process owns and the per-core compute slices. A child
/// filters its handoff mounts by these to find its raw resources.
pub const TAG_CAP_MEMORY = "cap/memory";
pub const TAG_CAP_COMPUTE = "cap/compute";
/// TAG_CAP_IRQS tags the run of device interrupt capabilities the launcher mints.
pub const TAG_CAP_IRQ = "cap/irq";
/// TAG_CAP_PTT tags the run of bootstrap page-table node capabilities the
/// launcher mints for the first process.
pub const TAG_CAP_PTT = "cap/ptt";

/// Protect is a mount's page protection: the read, write, and execute bits.
pub const Protect = packed struct(u3) {
    read: bool = false,
    write: bool = false,
    execute: bool = false,
};

/// DeviceKind tags which member of a `Device`'s data union is live. A bare
/// extern union cannot be switched on, so the kind rides beside the payload.
pub const DeviceType = enum(u32) { pipe, dynpipe, uart, virtio };

/// Device is one machine device the launcher sets up for the first process,
/// in an extern form a separately-compiled boot and launcher agree on.
pub const Device = extern struct {
    data: Data,
    /// kind selects the live member of `data`.
    kind: DeviceType,

    /// Data is one device's payload; `kind` names the live member.
    pub const Data = extern union {
        pipe: Pipe,
        dynpipe: DynPipe,
        uart: UART,
        virtio: Virtio,
    };

    pub const Pipe = extern struct {
        phys: LocalAddr,
        config: Slice(dev.LaneSpec),
        /// side is which side of this pipe is mounted from the user's perspective, not the launcher
        side: dev.Origin,
    };

    pub const DynPipe = extern struct {
        phys: LocalAddr,
        initial_config: Slice(dev.LaneSpec),
        side: dev.Origin,
    };

    pub const UART = extern struct {
        phys: LocalAddr,
    };

    pub const Virtio = extern struct {
        /// phys is the first virtio-mmio device's register window.
        phys: HWAddr,
        /// pages is the total size of the virtio-mmio window.
        pages: u32,
        /// irq_base and irq_count name the device interrupt lines each
        /// virtio device's slot is wired to.
        irq_base: u32,
        irq_count: u32,
    };
};

/// LocalAddr is an address in the launcher's own (current) address space:
/// something the launcher can dereference right now. `Mount.Source` and the
/// machine devices name resources this way, so a userspace launcher can pass
/// its own memory through page-table mappings or capabilities.
pub const LocalAddr = u64;

/// HWAddr is a hardware (device-visible) address, the kind a device model or a
/// separately-addressed agent needs. Only the device that is not reached by a
/// local mapping carries one.
pub const HWAddr = u64;

pub const TokenRun = extern struct {
    max_len: u32,
};

/// Mount is one thing the launcher makes appear at `dst` in the new
/// environment. Everything is carried in the data; the launcher assumes no
/// userspace address.
pub const Mount = struct {
    /// Virtio describes a region served out-of-process; `phys` is its hardware
    /// address.
    pub const Virtio = extern struct { phys: HWAddr, pages: u32 };

    dst: u64,
    /// len is the number of pages the mount occupies.
    len: u32,
    /// protect is the page protection the mount is installed with.
    protect: Protect = .{ .read = true, .write = true, .execute = true },
    src: Source,
    /// tags are strings that annotate the mount.
    tags: []const []const u8 = &.{},

    pub const Source = union(SourceType) {
        /// Host-seeded bytes: `data` is loaded at physical `phys` before the
        /// machine starts, then the mount's pages from `phys` appear at dst.
        seeded: struct { phys: LocalAddr, data: []const u8 },
        /// Hardware memory that is already populated, with no host seed.
        mem: struct { phys: LocalAddr },
        /// Kernel-provided pages filled with `byte`. A zero byte means zeroed
        /// pages.
        fill: struct { byte: u8 },
        /// The launcher fills this region with capability tokens for the
        /// remaining hardware memory: `cap_mem` slots, each
        /// `@sizeOf(cap.Cap.Token)` bytes. Any leftover bytes are zeroed.
        cap_mem: TokenRun,
        /// The launcher fills this region with one compute capability token per
        /// hardware core, zeroing any leftover bytes. `cap_compute` is the region's
        /// slot count.
        cap_compute: TokenRun,
        /// The launcher builds a `Handoff` at dst over the resources it owns:
        /// the free arena tail, compute slices, and the like.
        handoff: void,

        /// dev_pipe is a region of memory containing a Pipe device.
        dev_pipe: Device.Pipe,
        dev_dynpipe: Device.DynPipe,

        /// The launcher fills this region with bootstrap page-table node
        /// capabilities (levels 0, 1, 2), zeroing any leftover bytes. The first
        /// process maps its own scratch from them with `getRoot` + `ptnode`.
        cap_ptt: TokenRun,

        /// dev_virtio is a region a device outside the launcher serves. Unlike
        /// the others its address is a hardware one (`HWAddr`), because the
        /// serving device names it that way; the child reads it to address the
        /// device's descriptors.
        dev_virtio: Virtio,
    };
};

/// SourceType is the tag of `Mount.Source`, used as the on-image discriminant
/// and in the child-visible handoff. Its value order matches the union
/// members, so `@backingInt(m.src)` and `@enumFromInt` agree.
pub const SourceType = enum(u32) { seeded, mem, fill, cap_mem, cap_compute, handoff, dev_pipe, dev_dynpipe, cap_ptt, dev_virtio };

/// Image is a user-mode image.
/// It precisely describes all the usermode visible state including
/// page table mappings and registers.
pub const Image = struct {
    /// thread is its exact initial `mach.Thread`, as raw bytes.
    thread: []const u8,
    /// mounts are applied in order. A `seeded` mount also carries the host
    /// bytes QEMU loads at its physical address before the machine starts.
    mounts: []const Mount,
};

/// magic identifies the boot image descriptor, so a misloaded or stale blob is
/// caught before the first process runs.
pub const magic: u32 = 0x32425044; // "DPB2"

/// Header is the fixed descriptor at the start of the image blob. It is private
/// to this file; callers use the accessor functions below.
const Header = extern struct {
    magic: u32 = magic,
    reserved: u32 = 0,
    /// thread_len is the live prefix of the initial `mach.Thread` bytes.
    thread_len: u32 = 0,
    /// num_mounts is the live mount count.
    num_mounts: u32 = 0,
    /// thread_off and mounts_off are blob offsets of the thread bytes and the
    /// mount records.
    thread_off: u64 = 0,
    mounts_off: u64 = 0,
    /// blob_len is the whole encoded blob's length.
    blob_len: u64 = 0,
};

/// Record is one `Mount` as it appears on the image. It is private to this
/// file; `encode` and `decode` are its only users.
const Record = extern struct {
    dst: u64,
    len: u32,
    /// protect is the `Protect` backing bits.
    protect: u8 = 0,
    reserved: u8 = 0,
    /// tag is `Mount.SourceTag`'s integer value.
    tag: u32,
    /// phys is the physical address for `mem`, `seeded`, and the pipes.
    phys: u64 = 0,
    /// slots is the fill byte or the capability slot count.
    slots: u32 = 0,
    /// side is the pipe's `dev.Origin` backing value.
    side: u32 = 0,
    /// lanes_off and lanes_len name the pipe's `WireLane` list in the blob.
    lanes_off: u64 = 0,
    lanes_len: u32 = 0,
    /// tags_off is the blob offset of a u32 count followed by
    /// u32-length-prefixed tag strings.
    tags_off: u64 = 0,
    tags_len: u32 = 0,
    /// data_off and data_len name a seeded mount's bytes in the blob.
    data_off: u64 = 0,
    data_len: u32 = 0,
};

/// WireLane is one `dev.LaneSpec` as it appears on the image.
const WireLane = extern struct {
    /// direction is `dev.Direction`'s backing value.
    direction: u32 = 0,
    log_size: u8 = 0,
    reserved: [3]u8 = .{ 0, 0, 0 },
    element: i32 = 0,
};

/// Tags iterates the tag strings a mount carries in the image blob. Each tag is
/// a u32 length followed by its bytes.
pub const Tags = struct {
    base: [*]const u8,
    remaining: u32,
    at: usize,

    pub fn next(self: *Tags) ?[]const u8 {
        if (self.remaining == 0) return null;
        self.remaining -= 1;
        const len = std.mem.readInt(u32, self.base[self.at..][0..4], .little);
        self.at += 4;
        const tag = self.base[self.at..][0..len];
        self.at += len;
        return tag;
    }
};

/// headerMagic returns the image magic at `plan`.
pub fn headerMagic(plan: [*]const u8) u32 {
    const hdr: *const Header = @ptrCast(@alignCast(plan));
    return hdr.magic;
}

/// headerNumMounts returns the live mount count.
pub fn headerNumMounts(plan: [*]const u8) u32 {
    const hdr: *const Header = @ptrCast(@alignCast(plan));
    return hdr.num_mounts;
}

/// headerLen returns the whole encoded blob's length.
pub fn headerLen(plan: [*]const u8) u64 {
    const hdr: *const Header = @ptrCast(@alignCast(plan));
    return hdr.blob_len;
}

/// mountTags returns an iterator over mount `i`'s tags in the image at `plan`.
pub fn mountTags(plan: [*]const u8, i: usize) Tags {
    const hdr: *const Header = @ptrCast(@alignCast(plan));
    const rec: *const Record = @ptrCast(@alignCast(plan + hdr.mounts_off + i * @sizeOf(Record)));
    if (rec.tags_off == 0) return .{ .base = undefined, .remaining = 0, .at = 0 };
    const p: [*]const u8 = plan + rec.tags_off;
    const count = std.mem.readInt(u32, p[0..4], .little);
    return .{ .base = p + 4, .remaining = count, .at = 0 };
}

/// wireLane is `lane` in its on-image form.
fn wireLane(lane: dev.LaneSpec) WireLane {
    return .{
        .direction = @backingInt(lane.direction),
        .log_size = lane.log_size,
        .element = lane.element,
    };
}

/// encode writes `image` into a freshly allocated blob, including the bytes
/// of `.seeded` mounts. Machine facts (page size, cores, arena) live in
/// `launch.Config`, not here.
pub fn encode(a: std.mem.Allocator, image: Image) ![]u8 {
    return encodeImpl(a, image, true);
}

/// encodeLayout is `encode` without seeded mount payloads. The boot image
/// descriptor uses it because the host loads seeded blobs separately with
/// `-device loader` and the fixed plan region is small; decode still returns
/// the full layout, with empty `.seeded.data` slices.
pub fn encodeLayout(a: std.mem.Allocator, image: Image) ![]u8 {
    return encodeImpl(a, image, false);
}

fn encodeImpl(a: std.mem.Allocator, image: Image, include_data: bool) ![]u8 {
    var blob: std.ArrayListUnmanaged(u8) = .empty;
    errdefer blob.deinit(a);

    try blob.appendNTimes(a, 0, @sizeOf(Header));
    const thread_off: u64 = blob.items.len;
    try blob.appendSlice(a, image.thread);
    while (blob.items.len % 8 != 0) try blob.append(a, 0);
    const mounts_off: u64 = blob.items.len;
    try blob.appendNTimes(a, 0, image.mounts.len * @sizeOf(Record));

    for (image.mounts, 0..) |m, i| {
        var rec = Record{
            .dst = m.dst,
            .len = m.len,
            .protect = @intCast(@as(u3, @bitCast(m.protect))),
            .tag = @backingInt(m.src),
        };
        switch (m.src) {
            .seeded => |s| {
                rec.phys = s.phys;
                if (include_data and s.data.len != 0) {
                    rec.data_off = @intCast(blob.items.len);
                    rec.data_len = @intCast(s.data.len);
                    try blob.appendSlice(a, s.data);
                }
            },
            .mem => |s| rec.phys = s.phys,
            .fill => |f| rec.slots = f.byte,
            .cap_mem => |run| rec.slots = run.max_len,
            .cap_compute => |run| rec.slots = run.max_len,
            .cap_ptt => |run| rec.slots = run.max_len,
            .dev_virtio => |v| {
                rec.phys = v.phys;
                rec.slots = v.pages;
            },
            .dev_pipe => |p| {
                rec.phys = p.phys;
                rec.side = @backingInt(p.side);
                rec.lanes_off = @intCast(blob.items.len);
                rec.lanes_len = @intCast(p.config.len);
                for (p.config.slice()) |lane| try blob.appendSlice(a, std.mem.asBytes(&wireLane(lane)));
            },
            .dev_dynpipe => |p| {
                rec.phys = p.phys;
                rec.side = @backingInt(p.side);
                rec.lanes_off = @intCast(blob.items.len);
                rec.lanes_len = @intCast(p.initial_config.len);
                for (p.initial_config.slice()) |lane| try blob.appendSlice(a, std.mem.asBytes(&wireLane(lane)));
            },
            .handoff => {},
        }
        if (m.tags.len != 0) {
            rec.tags_off = @intCast(blob.items.len);
            rec.tags_len = @intCast(m.tags.len);
            try blob.appendSlice(a, std.mem.asBytes(&@as(u32, @intCast(m.tags.len))));
            for (m.tags) |tag| {
                try blob.appendSlice(a, std.mem.asBytes(&@as(u32, @intCast(tag.len))));
                try blob.appendSlice(a, tag);
            }
        }
        const at: usize = @intCast(mounts_off + @as(u64, i) * @sizeOf(Record));
        @memcpy(blob.items[at..][0..@sizeOf(Record)], std.mem.asBytes(&rec));
    }

    const hdr = Header{
        .thread_len = @intCast(image.thread.len),
        .num_mounts = @intCast(image.mounts.len),
        .thread_off = thread_off,
        .mounts_off = mounts_off,
        .blob_len = blob.items.len,
    };
    @memcpy(blob.items[0..@sizeOf(Header)], std.mem.asBytes(&hdr));
    return blob.toOwnedSlice(a);
}

/// decode reads the image at `data` into `mounts`, a caller-provided array with
/// room for every mount. The returned `Image`, the slices it names, and the
/// tag and lane lists it allocates come from `a` or point into `data`, so both
/// must outlive the mount array.
///
/// A blob that is too short for its header or whose magic or offsets name
/// bytes past its own end is rejected; the launcher then fails rather than
/// mounting garbage.
pub fn decode(a: std.mem.Allocator, data: []const u8, mounts: []Mount) !Image {
    if (data.len < @sizeOf(Header)) return error.TruncatedImage;
    const hdr: *const Header = @ptrCast(@alignCast(data.ptr));
    if (hdr.magic != magic) return error.InvalidImage;
    if (hdr.blob_len > data.len) return error.TruncatedImage;

    const num = hdr.num_mounts;
    if (num > mounts.len) return error.TooManyMounts;
    const thread_end = std.math.add(u64, hdr.thread_off, hdr.thread_len) catch return error.TruncatedImage;
    if (thread_end > data.len) return error.TruncatedImage;

    const mounts_slice = mounts[0..num];
    for (0..num) |i| mounts_slice[i] = try decodeMount(a, data, i);
    return .{
        .thread = data[@intCast(hdr.thread_off)..@intCast(thread_end)],
        .mounts = mounts_slice,
    };
}

fn decodeMount(a: std.mem.Allocator, data: []const u8, i: usize) !Mount {
    const hdr: *const Header = @ptrCast(@alignCast(data.ptr));
    const off = std.math.add(u64, hdr.mounts_off, @as(u64, i) * @sizeOf(Record)) catch return error.TruncatedImage;
    const end = std.math.add(u64, off, @sizeOf(Record)) catch return error.TruncatedImage;
    if (end > data.len) return error.TruncatedImage;
    const rec: *const Record = @ptrCast(@alignCast(data.ptr + @as(usize, @intCast(off))));
    const tag: SourceType = @fromBackingInt(@intCast(rec.tag));
    const tags = if (rec.tags_off != 0) try decodeTags(a, data, rec) else &.{};
    const src: Mount.Source = switch (tag) {
        .seeded => blk: {
            if (rec.data_len == 0) break :blk .{ .seeded = .{ .phys = rec.phys, .data = &.{} } };
            const data_end = std.math.add(u64, rec.data_off, rec.data_len) catch return error.TruncatedImage;
            if (data_end > data.len) return error.TruncatedImage;
            const at: usize = @intCast(rec.data_off);
            const len: usize = @intCast(rec.data_len);
            break :blk .{ .seeded = .{ .phys = rec.phys, .data = data[at..][0..len] } };
        },
        .mem => .{ .mem = .{ .phys = rec.phys } },
        .fill => .{ .fill = .{ .byte = @intCast(rec.slots) } },
        .cap_mem => .{ .cap_mem = .{ .max_len = rec.slots } },
        .cap_compute => .{ .cap_compute = .{ .max_len = rec.slots } },
        .cap_ptt => .{ .cap_ptt = .{ .max_len = rec.slots } },
        .dev_virtio => .{ .dev_virtio = .{ .phys = rec.phys, .pages = rec.slots } },
        .dev_pipe => .{ .dev_pipe = .{
            .phys = rec.phys,
            .config = Slice(dev.LaneSpec).init(@constCast(try decodeLanes(a, data, rec))),
            .side = @fromBackingInt(@intCast(rec.side)),
        } },
        .dev_dynpipe => .{ .dev_dynpipe = .{
            .phys = rec.phys,
            .initial_config = Slice(dev.LaneSpec).init(@constCast(try decodeLanes(a, data, rec))),
            .side = @fromBackingInt(@intCast(rec.side)),
        } },
        .handoff => .handoff,
    };
    return .{
        .dst = rec.dst,
        .len = rec.len,
        .protect = @bitCast(@as(u3, @intCast(rec.protect))),
        .src = src,
        .tags = tags,
    };
}

/// decodeTags allocates the mount's tag strings; each string points into
/// `data`.
fn decodeTags(a: std.mem.Allocator, data: []const u8, rec: *const Record) ![]const []const u8 {
    const table_end = std.math.add(u64, rec.tags_off, 4) catch return error.TruncatedImage;
    if (table_end > data.len) return error.TruncatedImage;
    const at0: usize = @intCast(rec.tags_off);
    const count = std.mem.readInt(u32, data[at0..][0..4], .little);
    const tags = try a.alloc([]const u8, count);
    var at = at0 + 4;
    for (tags) |*tag| {
        const len_end = std.math.add(u64, at, 4) catch return error.TruncatedImage;
        if (len_end > data.len) return error.TruncatedImage;
        const len = std.mem.readInt(u32, data[at..][0..4], .little);
        at += 4;
        const str_end = std.math.add(u64, at, len) catch return error.TruncatedImage;
        if (str_end > data.len) return error.TruncatedImage;
        tag.* = data[at..][0..len];
        at += len;
    }
    return tags;
}

/// decodeLanes allocates a pipe's lane list from its `WireLane` entries.
fn decodeLanes(a: std.mem.Allocator, data: []const u8, rec: *const Record) ![]const dev.LaneSpec {
    const end = std.math.add(u64, rec.lanes_off, @as(u64, rec.lanes_len) * @sizeOf(WireLane)) catch return error.TruncatedImage;
    if (end > data.len) return error.TruncatedImage;
    const base: usize = @intCast(rec.lanes_off);
    const lanes = try a.alloc(dev.LaneSpec, rec.lanes_len);
    for (lanes, 0..) |*lane, k| {
        const at = base + k * @sizeOf(WireLane);
        lane.direction = switch (std.mem.readInt(u32, data[at..][0..4], .little)) {
            @backingInt(dev.Direction.consumer) => .consumer,
            @backingInt(dev.Direction.producer) => .producer,
            else => return error.InvalidImage,
        };
        lane.log_size = @intCast(data[at + 4]);
        lane.element = std.mem.readInt(i32, data[at + 8 ..][0..4], .little);
    }
    return lanes;
}

/// Slice is a stable ABI slice: a pointer and a length. It is `extern` so a
/// parent that is compiled separately still agrees on the layout.
pub fn Slice(comptime T: type) type {
    return extern struct {
        ptr: ?[*]T,
        len: u64,

        pub fn init(x: []T) @This() {
            return .{ .ptr = x.ptr, .len = @intCast(x.len) };
        }

        pub fn empty() @This() {
            return .{ .ptr = null, .len = 0 };
        }

        pub fn present(self: @This()) bool {
            return self.ptr != null;
        }

        pub fn slice(self: @This()) []T {
            const p = self.ptr orelse return &.{};
            return p[0..@intCast(self.len)];
        }
    };
}

pub const TokenSlice = Slice(svc.cap.Cap.Token);
