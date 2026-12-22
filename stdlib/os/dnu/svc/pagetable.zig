//! pagetable is the page-table service: it mints ptnode capabilities, lets a
//! holder read and write entries in a node run, and flushes translations. It
//! speaks its own request/response protocol over a `dev.Pipe`, alongside the
//! capability and watch services that the kernel aggregates.
//!
//! Every operation names its operands as sealed `Token`s, so the server
//! holds the same secret as the capability server: a token opened here is a
//! `PttNode`, `MemPrefix`, or identity, exactly as the capability server would
//! read it.

const std = @import("std");
const dev = @import("dnu/dev");
const Space = @import("dnu/mach").Space;

const WireUnion = @import("root.zig").WireUnion;
const Fallible = @import("root.zig").Fallible;
const AskProtocol = @import("root.zig").AskProtocol;

const cap = @import("cap.zig");
const Cap = cap.Cap;
const Token = Cap.Token;

/// Prot is the access a leaf mapping grants. It carries only the bits a caller
/// is allowed to set; hardware- and kernel-owned bits (present, accessed,
/// dirty, global, ...) never appear here and are read back through
/// `ptnode_list`.
pub const Prot = packed struct(u8) {
    read: bool = false,
    write: bool = false,
    execute: bool = false,
    _pad: u5 = 0,
};

/// PttNode is the capability plaintext of a page-table-node run. It lives with
/// the capability module; this alias keeps the page-table API naming it here.
pub const PttNode = cap.PttNode;

/// NodeInfo is a page-table node as the service speaks it, before the server
/// seals it into a capability.
pub const NodeInfo = extern struct {
    base: u64,
    count: u16,
    level: u8,
};

/// list_count is how many raw entries `ptnode_list` returns in one reply: one
/// cache line. A request for more is rejected.
pub const list_count = 8;

/// ListResult is a window of raw page-table entries: `entries[0..len]`, with
/// `len` at most `list_count`.
pub const ListResult = extern struct {
    entries: [list_count]u64 = @splat(0),
    len: u32 = 0,
    _pad: u32 = 0,
};

/// EntryInfo is what a `ptnode_get` finds: either a frame mapping or a child
/// node. The server turns it into the matching sealed capability.
pub const EntryInfo = struct {
    kind: enum(u8) { frame, node, _ } = .frame,
    /// phys is the hardware address the entry names: the frame page, or the
    /// child node page.
    phys: u64 = 0,
    /// count and level are meaningful for a node.
    count: u16 = 0,
    level: u8 = 0,
    /// read, write, and execute are the permission bits carried into the
    /// minted capability.
    read: bool = false,
    write: bool = false,
    execute: bool = false,
};

/// Error is what the client reports for a rejected request.
pub const Error = cap.Error;

/// WireError is the on-the-wire error code: `OK` means the request succeeded.
pub const WireError = cap.WireError;

/// Tag names the page-table operation a request asks for. The names match the
/// payload members of `ReqBody`.
pub const Tag = enum(u32) {
    /// ptnode_create turns a frame capability into a page-table-node capability.
    ptnode_create,
    /// ptnode_destroy turns a page-table-node capability back into a frame one.
    ptnode_destroy,
    /// ptnode_put_entry writes a leaf mapping in one node.
    ptnode_put_entry,
    /// ptnode_put_range writes a run of leaf mappings in one node.
    ptnode_put_range,
    /// ptnode_put_block writes a block mapping in one node.
    ptnode_put_block,
    /// ptnode_put_index writes an index entry pointing at another node.
    ptnode_put_index,
    /// ptnode_get reads one entry and mints the capability it names.
    ptnode_get,
    /// ptnode_list reads a window of raw entries from one node.
    ptnode_list,
    /// ptnode_delete clears one entry in one node.
    ptnode_delete,
    /// ptnode_delete_range clears `count` consecutive entries in one node.
    ptnode_delete_range,
    /// tlb_flush invalidates translations for `[addr, addr+len)`.
    tlb_flush,
    /// mem_size reports how many bytes a memory capability covers.
    mem_size,
    /// refcount reports how many mounts a memory capability's frame carries.
    refcount,
    /// getSpan names a contiguous hardware run of the caller's mapped space.
    getSpan,
    /// A tag the peer invented: the server rejects it rather than trapping.
    _,
};

fn Protocol() type {
    return struct {
        pub const ReqBody = WireUnion(extern union {
            /// ptnode_create reinterprets the frames named by `mem` as
            /// `count` page-table nodes at `level`, starting `frame_off` pages
            /// into the run.
            ptnode_create: extern struct {
                mem: Token,
                count: u16,
                level: u8,
                frame_off: u32 = 0,
            },
            /// ptnode_destroy turns a node capability back into a frame one.
            ptnode_destroy: extern struct {
                node: Token,
            },
            /// ptnode_put_entry installs a leaf mapping in node `index`, slot
            /// `slot`, backed by `frame`.
            ptnode_put_entry: extern struct {
                node: Token,
                index: u16,
                slot: u16,
                frame: Token,
                /// frame_off is how many pages into the frame run the mapping
                /// starts.
                frame_off: u32,
                prot: Prot,
            },
            /// ptnode_put_range installs `count` consecutive leaf mappings in
            /// node `index`, starting at slot `slot` and frame page `frame_off`.
            ptnode_put_range: extern struct {
                node: Token,
                index: u16,
                slot: u16,
                frame: Token,
                frame_off: u32,
                count: u16,
                prot: Prot,
            },
            /// ptnode_put_block installs a block mapping at node `index`, slot
            /// `slot`, spanning 2^(9*level) pages of `frame`.
            ptnode_put_block: extern struct {
                node: Token,
                index: u16,
                slot: u16,
                frame: Token,
                frame_off: u32,
                level: u8,
                prot: Prot,
            },
            /// ptnode_put_index installs an index entry in node `index`, slot
            /// `slot`, pointing at another node.
            ptnode_put_index: extern struct {
                node: Token,
                index: u16,
                slot: u16,
                child: Token,
                child_index: u16,
            },
            /// ptnode_get reads node `index`, slot `slot` and mints the
            /// capability it names.
            ptnode_get: extern struct {
                node: Token,
                index: u16,
                slot: u16,
            },
            /// ptnode_list reads a window of raw entries from node `index`.
            ptnode_list: extern struct {
                node: Token,
                index: u16,
                offset: u16,
                count: u16,
            },
            /// ptnode_delete clears node `index`, slot `slot`.
            ptnode_delete: extern struct {
                node: Token,
                index: u16,
                slot: u16,
            },
            /// ptnode_delete_range clears `count` consecutive entries starting
            /// at slot `slot` in node `index`.
            ptnode_delete_range: extern struct {
                node: Token,
                index: u16,
                slot: u16,
                count: u16,
            },
            /// tlb_flush invalidates translations for the virtual range.
            tlb_flush: extern struct {
                addr: u64,
                len: u64,
            },
            /// mem_size names the memory capability whose width is asked for.
            mem_size: extern struct {
                frame: Token,
            },
            /// refcount names the frame whose mount count is asked for.
            refcount: extern struct {
                frame: Token,
            },
            /// getSpan names the caller's virtual range `[addr, addr+len)` and
            /// asks for one capability over the hardware run behind it.
            getSpan: extern struct {
                node: Token,
                addr: u64,
                len: u64,
            },
        }, Tag);

        pub const RespBody = extern union {
            pub const PttNodeCreate = Fallible(Token, WireError);
            pub const PttNodeDestroy = Fallible(Token, WireError);
            pub const PttNodePutEntry = Fallible(void, WireError);
            pub const PttNodePutRange = Fallible(void, WireError);
            pub const PttNodePutBlock = Fallible(void, WireError);
            pub const PttNodePutIndex = Fallible(void, WireError);
            pub const PttNodeGet = Fallible(Token, WireError);
            pub const PttNodeList = Fallible(ListResult, WireError);
            pub const PttNodeDelete = Fallible(void, WireError);
            pub const PttNodeDeleteRange = Fallible(void, WireError);
            pub const TlbFlush = Fallible(void, WireError);
            pub const MemSize = Fallible(u64, WireError);
            pub const Refcount = Fallible(i64, WireError);
            pub const GetSpan = Fallible(Token, WireError);

            ptnode_create: PttNodeCreate,
            ptnode_destroy: PttNodeDestroy,
            ptnode_put_entry: PttNodePutEntry,
            ptnode_put_range: PttNodePutRange,
            ptnode_put_block: PttNodePutBlock,
            ptnode_put_index: PttNodePutIndex,
            ptnode_get: PttNodeGet,
            ptnode_list: PttNodeList,
            ptnode_delete: PttNodeDelete,
            ptnode_delete_range: PttNodeDeleteRange,
            tlb_flush: TlbFlush,
            mem_size: MemSize,
            refcount: Refcount,
            getSpan: GetSpan,
        };

        pub const proto = AskProtocol(@This().ReqBody, @This().RespBody, false);
        pub const Request = @This().proto.Request;
        pub const Response = @This().proto.Response;
    };
}

/// ReqBody, RespBody, proto, Request, and Response are the wire messages this
/// service speaks.
pub const ReqBody = Protocol().ReqBody;
pub const RespBody = Protocol().RespBody;
pub const proto = Protocol().proto;
pub const Request = proto.Request;
pub const Response = proto.Response;

/// SendError is what a client call can report: the transport errors of the
/// protocol, plus the page table's own rejections.
pub const SendError = proto.Error || Error;

/// client_lanes and server_lanes describe the page-table pipe.
pub const client_lanes = proto.client_lanes;
pub const server_lanes = proto.server_lanes;
pub const client_config = proto.client_config;
pub const server_config = proto.server_config;

/// pipe_size is the byte footprint a page-table pipe needs.
pub const pipe_size = proto.pipe_size;

/// serverPipe is the server's view of the pipe in `queue_mem`.
pub fn serverPipe(queue_mem: []const u8) dev.Pipe.InitError!dev.Pipe {
    return dev.Pipe.init(queue_mem, &server_lanes);
}

/// Client is the guest side of the page-table service. It asks over the
/// protocol `Service` it was given, so it works over any transport.
pub const Client = struct {
    /// pipe_config describes the queue memory this client's pipe needs.
    pub const pipe_config = client_config;

    transport: proto.Service,

    /// init wraps a transport for the page-table protocol.
    pub fn init(transport: proto.Service) Client {
        return .{ .transport = transport };
    }

    /// service returns the type-erased transport this client asks over.
    pub fn service(self: *Client) proto.Service {
        return self.transport;
    }

    /// deinit releases the transport behind the service.
    pub fn deinit(self: *Client, io: std.Io) void {
        self.transport.deinit(io);
    }

    /// ptnodeCreate reinterprets the frames named by `mem` as `count`
    /// page-table nodes at `level`, starting `frame_off` pages into `mem`, and
    /// returns a capability naming them. `mem` must name unreferenced frames;
    /// the kernel refuses a page that is still mapped. `frame_off` lets a block
    /// capability back a sub-run of its pages.
    pub fn ptnodeCreate(self: *Client, io: std.Io, mem: Token, count: u16, level: u8, frame_off: u32) SendError!Token {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_create,
            .data = .{ .ptnode_create = .{ .mem = mem, .count = count, .level = level, .frame_off = frame_off } },
        });
        try r.ptnode_create.err.asError();
        return r.ptnode_create.payload;
    }

    /// ptnodeDestroy turns a node capability back into a frame capability. It
    /// fails if any node is still referenced.
    pub fn ptnodeDestroy(self: *Client, io: std.Io, node: Token) SendError!Token {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_destroy,
            .data = .{ .ptnode_destroy = .{ .node = node } },
        });
        try r.ptnode_destroy.err.asError();
        return r.ptnode_destroy.payload;
    }

    /// ptnodePutRange installs `count` consecutive leaf mappings in `node`'s
    /// page `index`, starting at `slot`, backed by `count` pages of `frame`
    /// from page `frame_off`. `slot + count` must not cross the table.
    pub fn ptnodePutRange(self: *Client, io: std.Io, node: Token, index: u16, slot: u16, frame: Token, frame_off: u32, count: u16, prot: Prot) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_put_range,
            .data = .{ .ptnode_put_range = .{ .node = node, .index = index, .slot = slot, .frame = frame, .frame_off = frame_off, .count = count, .prot = prot } },
        });
        try r.ptnode_put_range.err.asError();
    }

    /// ptnodePutBlock installs a block mapping at `node`'s page `index`, entry
    /// `slot`, spanning 2^(9*level) pages of `frame` from page `frame_off`.
    pub fn ptnodePutBlock(self: *Client, io: std.Io, node: Token, index: u16, slot: u16, frame: Token, frame_off: u32, level: u8, prot: Prot) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_put_block,
            .data = .{ .ptnode_put_block = .{ .node = node, .index = index, .slot = slot, .frame = frame, .frame_off = frame_off, .level = level, .prot = prot } },
        });
        try r.ptnode_put_block.err.asError();
    }

    /// ptnodePutEntry installs a leaf mapping in `node`'s page `index`, entry
    /// `slot`, backed by `frame`.
    pub fn ptnodePutEntry(self: *Client, io: std.Io, node: Token, index: u16, slot: u16, frame: Token, frame_off: u32, prot: Prot) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_put_entry,
            .data = .{ .ptnode_put_entry = .{ .node = node, .index = index, .slot = slot, .frame = frame, .frame_off = frame_off, .prot = prot } },
        });
        try r.ptnode_put_entry.err.asError();
    }

    /// ptnodePutIndex installs an index entry in `node`'s page `index`, entry
    /// `slot`, pointing at `child`'s page `child_index`.
    pub fn ptnodePutIndex(self: *Client, io: std.Io, node: Token, index: u16, slot: u16, child: Token, child_index: u16) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_put_index,
            .data = .{ .ptnode_put_index = .{ .node = node, .index = index, .slot = slot, .child = child, .child_index = child_index } },
        });
        try r.ptnode_put_index.err.asError();
    }

    /// ptnodeGet reads `node`'s page `index`, entry `slot`, and returns the
    /// capability the entry names (a frame or a child node).
    pub fn ptnodeGet(self: *Client, io: std.Io, node: Token, index: u16, slot: u16) SendError!Token {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_get,
            .data = .{ .ptnode_get = .{ .node = node, .index = index, .slot = slot } },
        });
        try r.ptnode_get.err.asError();
        return r.ptnode_get.payload;
    }

    /// ptnodeList reads up to `list_count` raw entries from `node`'s page
    /// `index`, starting at entry `offset`. A request for more than
    /// `list_count` is rejected.
    pub fn ptnodeList(self: *Client, io: std.Io, node: Token, index: u16, offset: u16, count: u16) SendError!ListResult {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_list,
            .data = .{ .ptnode_list = .{ .node = node, .index = index, .offset = offset, .count = count } },
        });
        try r.ptnode_list.err.asError();
        return r.ptnode_list.payload;
    }

    /// ptnodeDelete clears `node`'s page `index`, entry `slot`.
    pub fn ptnodeDelete(self: *Client, io: std.Io, node: Token, index: u16, slot: u16) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_delete,
            .data = .{ .ptnode_delete = .{ .node = node, .index = index, .slot = slot } },
        });
        try r.ptnode_delete.err.asError();
    }

    /// ptnodeDeleteRange clears `count` consecutive entries starting at `slot`
    /// in `node`'s page `index`.
    pub fn ptnodeDeleteRange(self: *Client, io: std.Io, node: Token, index: u16, slot: u16, count: u16) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_delete_range,
            .data = .{ .ptnode_delete_range = .{ .node = node, .index = index, .slot = slot, .count = count } },
        });
        try r.ptnode_delete_range.err.asError();
    }

    /// tlbFlush invalidates translations for `[addr, addr + len)` on the
    /// server's core.
    pub fn tlbFlush(self: *Client, io: std.Io, addr: u64, len: u64) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .tlb_flush,
            .data = .{ .tlb_flush = .{ .addr = addr, .len = len } },
        });
        try r.tlb_flush.err.asError();
    }

    /// memSize reports how many bytes the memory capability `frame` covers.
    pub fn memSize(self: *Client, io: std.Io, frame: Token) SendError!u64 {
        const r = try self.transport.ask(io, .{
            .tag = .mem_size,
            .data = .{ .mem_size = .{ .frame = frame } },
        });
        try r.mem_size.err.asError();
        return r.mem_size.payload;
    }

    /// refcount reports how many mounts the memory capability `frame` carries.
    pub fn refcount(self: *Client, io: std.Io, frame: Token) SendError!i64 {
        const r = try self.transport.ask(io, .{
            .tag = .refcount,
            .data = .{ .refcount = .{ .frame = frame } },
        });
        try r.refcount.err.asError();
        return r.refcount.payload;
    }

    /// getSpan names the contiguous hardware run behind the caller's mapped
    /// `[addr, addr + len)` and returns one capability over it. Unlike
    /// `ptnodeGet`, it can name a run the page table holds as leaves, which is
    /// what a launcher needs when it hands a sub-run of its own space on.
    pub fn getSpan(self: *Client, io: std.Io, node: Token, addr: u64, len: u64) SendError!Token {
        const r = try self.transport.ask(io, .{
            .tag = .getSpan,
            .data = .{ .getSpan = .{ .node = node, .addr = addr, .len = len } },
        });
        try r.getSpan.err.asError();
        return r.getSpan.payload;
    }
};

/// vpn is the radix-tree index for `va` at `level`, where level 0 is the leaf
/// level and each level takes 9 bits of the virtual address.
pub fn vpn(va: u64, level: u5) u16 {
    const shift: u6 = @intCast(Space.PAGE_LOG_BYTES + 9 * @as(u6, level));
    return @intCast((va >> shift) & 0x1ff);
}

/// PageTable maps frames into a caller-built page table by walking it with the
/// ptnode primitives. It allocates interior nodes from caller-provided pools,
/// one pool per radix level, so the kernel never keeps a page-table allocator.
///
/// A pool is a ptnode capability naming a run of free nodes at one level. The
/// caller builds it from memory it has minted and unmapped (so the pages have
/// no userspace reference), then hands it over with `setPool`. Nodes are handed
/// out in order; a space that outgrows its pool fails with `OutOfMemory` rather
/// than allocating.
pub const PageTable = struct {
    client: *Client,
    io: std.Io,
    /// root is the capability naming the table's root node.
    root: Token,
    /// levels is how many radix levels the table has (4 on the machines dnu
    /// supports).
    levels: u5,
    /// pools[level] is the node run to draw level-`level` nodes from.
    pools: [max_levels]?Pool = @splat(null),
    /// used[level] is how many nodes have been handed out from that pool.
    used: [max_levels]u16 = @splat(0),

    pub const max_levels = 5;

    /// Pool is a run of free page-table nodes at one level.
    pub const Pool = struct { cap: Token, count: u16 };

    /// NodeRef names one node inside a ptnode run.
    const NodeRef = struct { cap: Token, index: u16 };

    /// init returns a builder over `root`.
    pub fn init(client: *Client, io: std.Io, root: Token, levels: u5) PageTable {
        return .{ .client = client, .io = io, .root = root, .levels = levels };
    }

    /// setPool installs the node run to allocate `level` nodes from.
    pub fn setPool(self: *PageTable, level: u4, cap_token: Token, count: u16) void {
        self.pools[level] = .{ .cap = cap_token, .count = count };
    }

    /// mapRange maps `count` pages of `frame` starting at page `frame_off` at
    /// `va`, choosing the largest aligned block for each chunk. The frame's
    /// size (from `memSize`) bounds the block size, since a block must be
    /// aligned to it. The request count is logarithmic in the run; the kernel
    /// writes one entry per block.
    pub fn mapRange(self: *PageTable, va: u64, frame: Token, frame_off: u32, count: u64, prot: Prot) SendError!void {
        const page_bytes: u64 = 4096;
        const frame_bytes = try self.client.memSize(self.io, frame);
        const max_block: u4 = 2;
        var i: u64 = 0;
        while (i < count) {
            const at = va + i * page_bytes;
            var level: u4 = 0;
            var l: u4 = 1;
            while (l <= max_block) : (l += 1) {
                const pages = @as(u64, 1) << @intCast(9 * @as(u6, l));
                const bytes = pages * page_bytes;
                if (bytes > frame_bytes) break;
                if (count - i < pages) break;
                if (at & (bytes - 1) != 0) break;
                if ((@as(u64, frame_off) + i) & (pages - 1) != 0) break;
                level = l;
            }
            if (level == 0) {
                const in_table = 512 - @as(u64, vpn(at, 0));
                const chunk = @min(count - i, in_table);
                const leaf = try self.ensure(at, 0);
                try self.client.ptnodePutRange(self.io, leaf.cap, leaf.index, vpn(at, 0), frame, frame_off + @as(u32, @intCast(i)), @intCast(chunk), prot);
                i += chunk;
            } else {
                const node = try self.ensure(at, level);
                try self.client.ptnodePutBlock(self.io, node.cap, node.index, vpn(at, level), frame, frame_off + @as(u32, @intCast(i)), @intCast(level), prot);
                i += @as(u64, 1) << @intCast(9 * @as(u6, level));
            }
        }
        try self.client.tlbFlush(self.io, va, count * page_bytes);
    }

    /// ensureRange creates the interior nodes covering every page in
    /// `[at, at + bytes)`, so a later `ptnode` write to any of them finds a
    /// path. It is how a caller pre-builds a region the kernel must reach,
    /// such as the capability pipe.
    pub fn ensureRange(self: *PageTable, at: u64, bytes: u64) SendError!void {
        if (bytes == 0) return;
        const end = std.math.add(u64, at, bytes) catch return error.CapDecryptFailed;
        var p = std.mem.alignBackward(u64, at, 512 * Space.PAGE_BYTES);
        while (p < end) : (p += 512 * Space.PAGE_BYTES) _ = try self.ensure(p, 0);
    }

    /// mapLeaves installs `count` pages of `frame` from page `frame_off` at
    /// `va` using only 4 KiB leaves, so the result is removable with `unmap`
    /// even when it is larger than one table.
    pub fn mapLeaves(self: *PageTable, va: u64, frame: Token, frame_off: u32, count: u64, prot: Prot) SendError!void {
        var i: u64 = 0;
        while (i < count) {
            const at = va + i * Space.PAGE_BYTES;
            const in_table = 512 - @as(u64, vpn(at, 0));
            const chunk = @min(count - i, in_table);
            const leaf = try self.ensure(at, 0);
            try self.client.ptnodePutRange(self.io, leaf.cap, leaf.index, vpn(at, 0), frame, frame_off + @as(u32, @intCast(i)), @intCast(chunk), prot);
            i += chunk;
        }
        try self.client.tlbFlush(self.io, va, count * Space.PAGE_BYTES);
    }

    /// unmapRange clears every entry covering `bytes` from `va`, deleting the
    /// largest aligned block that fits so a mapping made with `mapRange` comes
    /// apart in one entry per block rather than one per page.
    pub fn unmapRange(self: *PageTable, va: u64, bytes: u64) SendError!void {
        if (bytes == 0) return;
        const gb = @as(u64, 1) << 30;
        const mb = @as(u64, 1) << 21;
        const page_bytes = Space.PAGE_BYTES;
        var at = va;
        var rem = bytes;
        while (rem > 0) {
            if (rem >= gb and at % gb == 0 and self.tryDeleteLevel(at, 2)) {
                at += gb;
                rem -= gb;
                continue;
            }
            if (rem >= mb and at % mb == 0 and self.tryDeleteLevel(at, 1)) {
                at += mb;
                rem -= mb;
                continue;
            }
            try self.splitBlock(at);
            const mb_off = at % mb;
            const next_mb = at + (if (mb_off == 0) mb else mb - mb_off);
            const span_bytes = @min(rem, next_mb - at);
            var off: u64 = 0;
            while (off < span_bytes) {
                const cur = at + off;
                const first = vpn(cur, 0);
                const table_bytes = @as(u64, 512 - first) * page_bytes;
                const chunk = @min(span_bytes - off, table_bytes);
                const pages = chunk / page_bytes;
                if (pages == 0) {
                    off = span_bytes;
                    break;
                }
                if (self.ensureNoAlloc(cur, 0)) |leaf| {
                    self.client.ptnodeDeleteRange(self.io, leaf.cap, leaf.index, first, @intCast(pages)) catch {};
                }
                off += pages * page_bytes;
            }
            at += span_bytes;
            rem -= span_bytes;
        }
        try self.client.tlbFlush(self.io, va, bytes);
    }

    /// unmapLeavesRange clears leaf mappings covering `[va, va + bytes)` made
    /// with `mapLeaves`, without interpreting any interior entry as a block.
    /// `unmapRange` can delete whole interior index nodes in one call for
    /// mappings made with `mapRange`; doing that to a leaf-mapped tree orphans
    /// the leaf refcounts underneath. This walks only level-0 entries.
    pub fn unmapLeavesRange(self: *PageTable, va: u64, bytes: u64) SendError!void {
        if (bytes == 0) return;
        const end = std.math.add(u64, va, bytes) catch return error.CapDecryptFailed;
        var at = std.mem.alignBackward(u64, va, Space.PAGE_BYTES);
        while (at < end) {
            const remaining_pages = (end - at) / Space.PAGE_BYTES;
            const first = vpn(at, 0);
            const chunk: u64 = @min(512 - first, remaining_pages);
            const leaf = self.ensureNoAlloc(at, 0) orelse {
                at += chunk * Space.PAGE_BYTES;
                continue;
            };
            self.client.ptnodeDeleteRange(self.io, leaf.cap, leaf.index, first, @intCast(chunk)) catch |e| switch (e) {
                error.NotMounted => {},
                else => return e,
            };
            at += chunk * Space.PAGE_BYTES;
        }
        try self.client.tlbFlush(self.io, va, bytes);
    }

    /// tryDeleteLevel removes the entry naming the whole block at `level`
    /// covering `va`, if one exists.
    fn tryDeleteLevel(self: *PageTable, va: u64, level: u4) bool {
        const node = self.ensureNoAlloc(va, level) orelse return false;
        const tok = self.client.ptnodeGet(self.io, node.cap, node.index, vpn(va, level)) catch return false;
        const size = self.client.memSize(self.io, tok) catch return false;
        const want = @as(u64, 1) << @intCast(Space.PAGE_LOG_BYTES + 9 * @as(u6, level));
        if (size != want) return false;
        self.client.ptnodeDelete(self.io, node.cap, node.index, vpn(va, level)) catch return false;
        return true;
    }

    /// mint reads the page-table entry at `va` at `level` and returns the
    /// capability it names. Level 0 returns the leaf frame (one page); a
    /// higher level returns the block that covers `2^(9*level)` pages, so a
    /// caller picks the level from the run's alignment and size. It never
    /// creates interior nodes: a hole reports `NotMounted`.
    pub fn mint(self: *PageTable, va: u64, level: u4) SendError!Cap.Token {
        const node = self.ensureNoAlloc(va, level) orelse return error.NotMounted;
        return self.client.ptnodeGet(self.io, node.cap, node.index, vpn(va, level));
    }

    /// Run is a minted run of pages: the token, how many pages into the frame
    /// the run starts, and how many pages the caller asked for.
    pub const Run = struct { tok: Token, off: u32, pages: u64 };

    /// mintRun reads the page table for a run of `bytes` starting at `addr` and
    /// returns a capability naming it. It mints the smallest block the table
    /// already holds that covers the run and reports where `addr` sits inside
    /// it, so a block-mapped arena mints one entry; a page-granular mapping
    /// falls back to a single leaf. The pages must already be mapped.
    pub fn mintRun(self: *PageTable, addr: u64, bytes: u64) SendError!Run {
        const page_bytes: u64 = 4096;
        const pages = @max(@as(u64, 1), (bytes + page_bytes - 1) / page_bytes);
        // A span names a contiguous hardware run even when the page table holds
        // it as leaves, which a single `ptnode_get` cannot. Try it first.
        if (self.client.getSpan(self.io, self.root, addr, bytes)) |tok| {
            return .{ .tok = tok, .off = 0, .pages = pages };
        } else |_| {}
        // Probe from the largest block down: a mapping made with `mapRange`
        // uses the biggest aligned block, so only one of these levels is a
        // frame. A node entry seals as a ptnode capability, which `memSize`
        // rejects, so it is skipped. The first frame that covers the run wins;
        // a leaf covers only one page and so never satisfies a larger run.
        var level: u4 = 2;
        while (true) {
            if (self.mint(addr, level)) |tok| {
                if (self.client.memSize(self.io, tok)) |covered| {
                    const block_pages = covered / page_bytes;
                    const block_start = addr & ~((block_pages * page_bytes) - 1);
                    const off: u32 = @intCast((addr - block_start) / page_bytes);
                    if (off + pages <= block_pages) return .{ .tok = tok, .off = off, .pages = pages };
                } else |_| {}
            } else |_| {}
            if (level == 0) break;
            level -= 1;
        }
        return error.NotMounted;
    }

    /// mount maps `count` pages of `frame` at `va`, choosing the largest
    /// aligned block per chunk. It is the client-side mount helper.
    pub fn mount(self: *PageTable, va: u64, frame: Cap.Token, frame_off: u32, count: u64, prot: Prot) SendError!void {
        return self.mapRange(va, frame, frame_off, count, prot);
    }

    /// unmount clears the mappings covering `[va, va + bytes)`, deleting whole
    /// blocks where the mapping has them. It is the client-side unmount helper.
    pub fn unmount(self: *PageTable, va: u64, bytes: u64) SendError!void {
        return self.unmapRange(va, bytes);
    }

    /// ensureNoAlloc is `ensure` without creating missing interior nodes.
    fn ensureNoAlloc(self: *PageTable, va: u64, level: u4) ?NodeRef {
        var node: NodeRef = .{ .cap = self.root, .index = 0 };
        var l: u5 = self.levels - 1;
        while (l > level) : (l -= 1) {
            const existing = self.client.ptnodeGet(self.io, node.cap, node.index, vpn(va, l)) catch return null;
            node = .{ .cap = existing, .index = 0 };
        }
        return node;
    }

    /// unmap clears the leaf at `va`.
    pub fn unmap(self: *PageTable, va: u64) SendError!void {
        // A partial unmap of a range mapped with `mapRange` lands inside a
        // block. Split the block into leaves first, so the rest of it survives
        // and this page can be cleared on its own.
        try self.splitBlock(va);
        const leaf = try self.ensure(va, 0);
        try self.client.ptnodeDelete(self.io, leaf.cap, leaf.index, vpn(va, 0));
        try self.client.tlbFlush(self.io, va, Space.PAGE_BYTES);
    }

    /// splitBlock replaces the block entry covering `va`, if any, with leaves.
    /// It is a no-op for a page that is already leaf-mapped, so a caller can
    /// call it before any operation that needs leaf granularity.
    pub fn splitBlock(self: *PageTable, va: u64) SendError!void {
        var level: u4 = 2;
        while (true) {
            const node = self.ensureNoAlloc(va, level) orelse {
                if (level == 0) return;
                level -= 1;
                continue;
            };
            const tok = self.client.ptnodeGet(self.io, node.cap, node.index, vpn(va, level)) catch {
                if (level == 0) return;
                level -= 1;
                continue;
            };
            // A node entry seals as a ptnode capability, which `memSize`
            // rejects; only a frame capability names a block.
            const size = self.client.memSize(self.io, tok) catch {
                if (level == 0) return;
                level -= 1;
                continue;
            };
            const pages = size / Space.PAGE_BYTES;
            if (pages <= 1 or level == 0) return;
            const base = va & ~(size - 1);
            const fresh = try self.allocNode(@intCast(level - 1));
            try self.client.ptnodePutIndex(self.io, node.cap, node.index, vpn(va, level), fresh.cap, fresh.index);
            try self.mapLeaves(base, tok, 0, pages, .{ .read = true, .write = true, .execute = true });
            return;
        }
    }

    /// ensure returns the node at `level` covering `va`, creating the nodes on
    /// the path that do not exist yet.
    fn ensure(self: *PageTable, va: u64, level: u4) SendError!NodeRef {
        if (self.levels == 0 or level >= self.levels) return error.CapDecryptFailed;
        var node: NodeRef = .{ .cap = self.root, .index = 0 };
        var l: u5 = self.levels - 1;
        while (l > level) : (l -= 1) {
            const existing: ?Token = self.client.ptnodeGet(self.io, node.cap, node.index, vpn(va, l)) catch |e| switch (e) {
                error.NotMounted => null,
                else => return e,
            };
            if (existing) |cap_token| {
                node = .{ .cap = cap_token, .index = 0 };
            } else {
                const fresh = try self.allocNode(@intCast(l - 1));
                try self.client.ptnodePutIndex(self.io, node.cap, node.index, vpn(va, l), fresh.cap, fresh.index);
                node = fresh;
            }
        }
        return node;
    }

    /// allocNode hands out the next node from `level`'s pool.
    fn allocNode(self: *PageTable, level: u4) SendError!NodeRef {
        const pool = self.pools[level] orelse return error.OutOfMemory;
        if (self.used[level] >= pool.count) return error.OutOfMemory;
        const index = self.used[level];
        self.used[level] += 1;
        return .{ .cap = pool.cap, .index = index };
    }
};

/// Mapper builds a page table through the handler `Service`, in plaintext. It
/// is the kernel-side twin of `PageTable`: `launch` uses it to build a child's
/// space without any sealed capability. The pools are runs already created
/// with `ptnode_create`, so a mapping never allocates.
pub const Mapper = struct {
    service: Service,
    root: PttNode,
    levels: u5,
    pools: [PageTable.max_levels]?NodePool = @splat(null),
    used: [PageTable.max_levels]u16 = @splat(0),

    /// NodePool is a run of nodes created by `ptnode_create` at one level.
    pub const NodePool = struct { base: u64, count: u16 };

    /// NodeRef names one node inside a run.
    const NodeRef = struct { node: PttNode, index: u16 };

    pub fn init(service: Service, root: PttNode, levels: u5) Mapper {
        return .{ .service = service, .root = root, .levels = levels };
    }

    /// setPool installs the node run to allocate `level` nodes from.
    pub fn setPool(self: *Mapper, level: u4, base: u64, count: u16) void {
        self.pools[level] = .{ .base = base, .count = count };
    }

    /// allocNode hands out the next node from `level`'s pool.
    fn allocNode(self: *Mapper, level: u4) Error!NodeRef {
        const pool = self.pools[level] orelse return error.OutOfMemory;
        if (self.used[level] >= pool.count) return error.OutOfMemory;
        const index = self.used[level];
        self.used[level] += 1;
        return .{ .node = .{ .base = @intCast(pool.base), .count = pool.count, .level = level }, .index = index };
    }

    /// childNode describes an existing node entry as a `PttNode`.
    fn childNode(entry: EntryInfo) PttNode {
        return .{
            .base = @intCast(entry.phys),
            .count = entry.count,
            .level = @intCast(entry.level),
            .read = entry.read,
            .write = entry.write,
            .execute = entry.execute,
        };
    }

    /// ensure returns the node at `level` covering `va`, creating the nodes on
    /// the path that do not exist yet.
    fn ensure(self: *Mapper, va: u64, level: u4) Error!NodeRef {
        if (self.levels == 0 or level >= self.levels) return error.BadIndex;
        var node: NodeRef = .{ .node = self.root, .index = 0 };
        var l: u5 = self.levels - 1;
        while (l > level) : (l -= 1) {
            const existing: ?EntryInfo = self.service.ptnode_get(node.node, node.index, vpn(va, l)) catch |e| switch (e) {
                error.NotMounted => null,
                else => return e,
            };
            if (existing) |entry| {
                if (entry.kind != .node and entry.kind != .frame) return error.NotMounted;
                node = .{ .node = childNode(entry), .index = 0 };
            } else {
                const fresh = try self.allocNode(@intCast(l - 1));
                try self.service.ptnode_put_index(node.node, node.index, vpn(va, l), fresh.node, fresh.index);
                node = fresh;
            }
        }
        return node;
    }

    /// mapRange maps `count` pages of `frame` from page `off` at `va` using
    /// leaves, so the whole range is reachable through one node at a time.
    pub fn mapRange(self: *Mapper, va: u64, frame: cap.MemPrefix, off: u32, count: u64, prot: Prot) Error!void {
        const frame_bytes = frame.bytes();
        const max_block: u4 = 2;
        var i: u64 = 0;
        while (i < count) {
            const at = va + i * Space.PAGE_BYTES;
            var level: u4 = 0;
            var l: u4 = 1;
            while (l <= max_block) : (l += 1) {
                const pages = @as(u64, 1) << @intCast(9 * @as(u6, l));
                const bytes = pages * Space.PAGE_BYTES;
                if (bytes > frame_bytes) break;
                if (count - i < pages) break;
                if (at & (bytes - 1) != 0) break;
                if ((@as(u64, off) + i) & (pages - 1) != 0) break;
                // The frame's hardware address must be block-aligned too.
                if ((@as(u64, frame.start) + (@as(u64, off) + i) * Space.PAGE_BYTES) & (bytes - 1) != 0) break;
                level = l;
            }
            if (level == 0) {
                const in_table = 512 - @as(u64, vpn(at, 0));
                const chunk = @min(count - i, in_table);
                const leaf = try self.ensure(at, 0);
                try self.service.ptnode_put_range(leaf.node, leaf.index, vpn(at, 0), frame, off + @as(u32, @intCast(i)), @intCast(chunk), prot);
                i += chunk;
            } else {
                const node = try self.ensure(at, level);
                try self.service.ptnode_put_block(node.node, node.index, vpn(at, level), frame, off + @as(u32, @intCast(i)), @intCast(level), prot);
                i += @as(u64, 1) << @intCast(9 * @as(u6, level));
            }
        }
        try self.service.tlb_flush(va, count * Space.PAGE_BYTES);
    }
};

/// Service is the environment's side of the page-table service. It is the
/// same shape as every other handler interface in the service layer: an
/// erased context and a table of function pointers.
pub const Service = struct {
    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// ptnode_create reinterprets the frames named by `mem` as `count`
        /// page-table nodes at `level`, starting `frame_off` pages into the run,
        /// and returns their description.
        ptnode_create: *const fn (ctx: ?*anyopaque, mem: cap.MemPrefix, count: u16, level: u8, frame_off: u32) Error!NodeInfo,
        /// ptnode_destroy turns a node capability back into the frame
        /// prefix it was made from, failing if any node is still referenced.
        ptnode_destroy: *const fn (ctx: ?*anyopaque, node: PttNode) Error!cap.MemPrefix,
        /// ptnode_put_entry installs a leaf mapping in `node`, slot `slot`,
        /// backed by `frame`.
        ptnode_put_entry: *const fn (ctx: ?*anyopaque, node: PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, prot: Prot) Error!void,
        /// ptnode_put_range installs `count` consecutive leaves in `node`.
        ptnode_put_range: *const fn (ctx: ?*anyopaque, node: PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, count: u16, prot: Prot) Error!void,
        /// ptnode_put_block installs a block mapping in `node`.
        ptnode_put_block: *const fn (ctx: ?*anyopaque, node: PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, level: u8, prot: Prot) Error!void,
        /// ptnode_put_index installs an index entry in `node`, slot `slot`,
        /// pointing at `child`.
        ptnode_put_index: *const fn (ctx: ?*anyopaque, node: PttNode, index: u16, slot: u16, child: PttNode, child_index: u16) Error!void,
        /// ptnode_get reads `node`, slot `slot` and describes the entry.
        ptnode_get: *const fn (ctx: ?*anyopaque, node: PttNode, index: u16, slot: u16) Error!EntryInfo,
        /// ptnode_list reads a window of raw entries from `node`.
        ptnode_list: *const fn (ctx: ?*anyopaque, node: PttNode, index: u16, offset: u16, count: u16) Error!ListResult,
        /// ptnode_delete clears `node`, slot `slot`.
        ptnode_delete: *const fn (ctx: ?*anyopaque, node: PttNode, index: u16, slot: u16) Error!void,
        /// ptnode_delete_range clears `count` consecutive entries in `node`.
        ptnode_delete_range: *const fn (ctx: ?*anyopaque, node: PttNode, index: u16, slot: u16, count: u16) Error!void,
        /// tlb_flush invalidates translations for `[addr, addr + len)`.
        tlb_flush: *const fn (ctx: ?*anyopaque, addr: u64, len: u64) Error!void,
        /// refcount reports how many mounts the frame named by `frame` carries.
        refcount: *const fn (ctx: ?*anyopaque, frame: cap.MemPrefix) Error!i64,
        /// getSpan names the hardware run behind the caller's `[addr, addr+len)`.
        getSpan: *const fn (ctx: ?*anyopaque, node: PttNode, addr: u64, len: u64) Error!cap.MemPrefix,
    };

    /// init erases a concrete handler and its context.
    pub fn init(ctx: ?*anyopaque, vtable: *const VTable) Service {
        return .{ .ctx = ctx, .vtable = vtable };
    }

    pub fn ptnode_create(self: Service, mem: cap.MemPrefix, count: u16, level: u8, frame_off: u32) Error!NodeInfo {
        return self.vtable.ptnode_create(self.ctx, mem, count, level, frame_off);
    }
    pub fn ptnode_destroy(self: Service, node: PttNode) Error!cap.MemPrefix {
        return self.vtable.ptnode_destroy(self.ctx, node);
    }
    pub fn ptnode_put_entry(self: Service, node: PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, prot: Prot) Error!void {
        return self.vtable.ptnode_put_entry(self.ctx, node, index, slot, frame, frame_off, prot);
    }
    pub fn ptnode_put_range(self: Service, node: PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, count: u16, prot: Prot) Error!void {
        return self.vtable.ptnode_put_range(self.ctx, node, index, slot, frame, frame_off, count, prot);
    }
    pub fn ptnode_put_block(self: Service, node: PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, level: u8, prot: Prot) Error!void {
        return self.vtable.ptnode_put_block(self.ctx, node, index, slot, frame, frame_off, level, prot);
    }
    pub fn ptnode_put_index(self: Service, node: PttNode, index: u16, slot: u16, child: PttNode, child_index: u16) Error!void {
        return self.vtable.ptnode_put_index(self.ctx, node, index, slot, child, child_index);
    }
    pub fn ptnode_get(self: Service, node: PttNode, index: u16, slot: u16) Error!EntryInfo {
        return self.vtable.ptnode_get(self.ctx, node, index, slot);
    }
    pub fn ptnode_list(self: Service, node: PttNode, index: u16, offset: u16, count: u16) Error!ListResult {
        return self.vtable.ptnode_list(self.ctx, node, index, offset, count);
    }
    pub fn ptnode_delete(self: Service, node: PttNode, index: u16, slot: u16) Error!void {
        return self.vtable.ptnode_delete(self.ctx, node, index, slot);
    }
    pub fn ptnode_delete_range(self: Service, node: PttNode, index: u16, slot: u16, count: u16) Error!void {
        return self.vtable.ptnode_delete_range(self.ctx, node, index, slot, count);
    }
    pub fn tlb_flush(self: Service, addr: u64, len: u64) Error!void {
        return self.vtable.tlb_flush(self.ctx, addr, len);
    }
    pub fn refcount(self: Service, frame: cap.MemPrefix) Error!i64 {
        return self.vtable.refcount(self.ctx, frame);
    }
    pub fn getSpan(self: Service, node: PttNode, addr: u64, len: u64) Error!cap.MemPrefix {
        return self.vtable.getSpan(self.ctx, node, addr, len);
    }
};

/// Server is the trusted side of the page-table service: it holds the secret
/// and the identity, seals and opens the capabilities the operations name, and
/// routes everything that touches an address space to the `Service`.
pub const Server = struct {
    const P = Protocol();

    /// pipe_config describes the queue memory this server's pipe needs.
    pub const pipe_config = server_config;
    /// Request and Response are this server's wire messages.
    pub const Request = proto.Request;
    pub const Response = proto.Response;

    pipe: dev.Pipe,
    secret: *[32]u8,
    id: cap.Identity,
    asker: P.proto.Server,
    service: Service,

    /// initOn returns a Server for a pipe whose request and reply lanes sit at
    /// `base`. Every operation that needs the address space goes to `service`.
    pub fn initOn(secret: *[32]u8, id: cap.Identity, pipe: dev.Pipe, base: usize, service: Service) Server {
        return .{ .secret = secret, .id = id, .service = service, .pipe = pipe, .asker = P.proto.Server.initOn(pipe, base) };
    }

    /// init returns a Server for the pipe in `queue_mem`.
    pub fn init(secret: *[32]u8, id: cap.Identity, queue_mem: []const u8, service: Service) dev.Pipe.InitError!Server {
        const pipe = try dev.Pipe.init(queue_mem, &server_lanes);
        return initOn(secret, id, pipe, 0, service);
    }

    /// serveOne blocks for one request and applies it.
    pub fn serveOne(self: *Server, io: std.Io) !void {
        return self.asker.serveOne(io, self, serveHandle);
    }

    /// serveOneNB serves one pending request without waiting for a request or
    /// `std.Io`, returning whether it made progress.
    pub fn serveOneNB(self: *Server) bool {
        // Do not consume a request we cannot answer: a full reply lane would
        // drop the reply and hang the client.
        if (!self.pipe.lane(self.asker.base + 1).hasRoom(@sizeOf(P.Response))) return false;
        var request: P.Request = undefined;
        if (self.pipe.lane(self.asker.base).tryConsume(std.mem.asBytes(&request)) == null) return false;
        const body = serveHandle(self, request.req_id, request.body) orelse return true;
        const response = P.Response{ .req_id = request.req_id, .body = body };
        _ = self.pipe.lane(self.asker.base + 1).tryProduce(std.mem.asBytes(&response));
        return true;
    }

    /// sealPttNode seals `info` as a ptnode capability.
    fn sealPttNode(self: *const Server, info: NodeInfo) Token {
        const cap_token: Cap = .{ .target = .{ .ptnode = .{
            .base = @intCast(info.base),
            .count = info.count,
            .level = @intCast(info.level),
            .read = true,
            .write = true,
            .execute = true,
        } }, .tag = .ptnode };
        return cap_token.encrypt(&cap.deriveKey(self.secret, self.id));
    }

    /// sealFrame seals a frame prefix as a memory capability.
    fn sealFrame(self: *const Server, prefix: cap.MemPrefix) Token {
        const cap_token: Cap = .{ .target = .{ .shared = .{
            .prefix = prefix,
            .read = true,
            .write = true,
            .execute = false,
            .refcount = true,
        } }, .tag = .mem };
        return cap_token.encrypt(&cap.deriveKey(self.secret, self.id));
    }

    /// open is `Cap.decrypt` for this server's secret and identity.
    fn open(self: *const Server, token: Token) Error!Cap {
        return Cap.decrypt(&cap.deriveKey(self.secret, self.id), token) catch error.CapDecryptFailed;
    }

    /// handle answers one request. It returns the reply body, or an `Error` the
    /// caller turns into that request's error reply.
    fn handle(self: *Server, req: P.ReqBody) Error!P.RespBody {
        switch (req.tag) {
            .ptnode_create => {
                const m = req.data.ptnode_create;
                const mem = try self.open(m.mem);
                if (mem.tag != .mem) return error.CapDecryptFailed;
                const info = try self.service.ptnode_create(mem.target.shared.prefix, m.count, m.level, m.frame_off);
                return .{ .ptnode_create = .{ .payload = self.sealPttNode(info), .err = .OK } };
            },
            .ptnode_destroy => {
                const m = req.data.ptnode_destroy;
                const node = try self.open(m.node);
                if (node.tag != .ptnode) return error.CapDecryptFailed;
                const prefix = try self.service.ptnode_destroy(node.target.ptnode);
                return .{ .ptnode_destroy = .{ .payload = self.sealFrame(prefix), .err = .OK } };
            },
            .ptnode_put_entry => {
                const m = req.data.ptnode_put_entry;
                const node = try self.open(m.node);
                if (node.tag != .ptnode) return error.CapDecryptFailed;
                const frame = try self.open(m.frame);
                if (frame.tag != .mem) return error.CapDecryptFailed;
                try self.service.ptnode_put_entry(node.target.ptnode, m.index, m.slot, frame.target.shared.prefix, m.frame_off, m.prot);
                return .{ .ptnode_put_entry = .{ .payload = {}, .err = .OK } };
            },
            .ptnode_put_range => {
                const m = req.data.ptnode_put_range;
                const node = try self.open(m.node);
                if (node.tag != .ptnode) return error.CapDecryptFailed;
                const frame = try self.open(m.frame);
                if (frame.tag != .mem) return error.CapDecryptFailed;
                try self.service.ptnode_put_range(node.target.ptnode, m.index, m.slot, frame.target.shared.prefix, m.frame_off, m.count, m.prot);
                return .{ .ptnode_put_range = .{ .payload = {}, .err = .OK } };
            },
            .ptnode_put_block => {
                const m = req.data.ptnode_put_block;
                const node = try self.open(m.node);
                if (node.tag != .ptnode) return error.CapDecryptFailed;
                const frame = try self.open(m.frame);
                if (frame.tag != .mem) return error.CapDecryptFailed;
                try self.service.ptnode_put_block(node.target.ptnode, m.index, m.slot, frame.target.shared.prefix, m.frame_off, m.level, m.prot);
                return .{ .ptnode_put_block = .{ .payload = {}, .err = .OK } };
            },
            .ptnode_put_index => {
                const m = req.data.ptnode_put_index;
                const node = try self.open(m.node);
                if (node.tag != .ptnode) return error.CapDecryptFailed;
                const child = try self.open(m.child);
                if (child.tag != .ptnode) return error.CapDecryptFailed;
                try self.service.ptnode_put_index(node.target.ptnode, m.index, m.slot, child.target.ptnode, m.child_index);
                return .{ .ptnode_put_index = .{ .payload = {}, .err = .OK } };
            },
            .ptnode_get => {
                const m = req.data.ptnode_get;
                const node = try self.open(m.node);
                if (node.tag != .ptnode) return error.CapDecryptFailed;
                const info = try self.service.ptnode_get(node.target.ptnode, m.index, m.slot);
                const sealed: Token = switch (info.kind) {
                    .frame => blk: {
                        // A block entry carries its level, so a `ptnode_get` of a
                        // block seals the whole block, not one page of it.
                        const log_size: u6 = @intCast(Space.PAGE_LOG_BYTES + 9 * @as(u32, info.level));
                        const frame_cap: Cap = .{ .target = .{ .shared = .{
                            .prefix = .{ .start = @intCast(info.phys), .log_size = log_size },
                            .read = info.read,
                            .write = info.write,
                            .execute = info.execute,
                        } }, .tag = .mem };
                        break :blk frame_cap.encrypt(&cap.deriveKey(self.secret, self.id));
                    },
                    else => blk: {
                        const node_cap: Cap = .{ .target = .{ .ptnode = .{
                            .base = @intCast(info.phys),
                            .count = info.count,
                            .level = @intCast(info.level),
                            .read = info.read,
                            .write = info.write,
                            .execute = info.execute,
                        } }, .tag = .ptnode };
                        break :blk node_cap.encrypt(&cap.deriveKey(self.secret, self.id));
                    },
                };
                return .{ .ptnode_get = .{ .payload = sealed, .err = .OK } };
            },
            .ptnode_list => {
                const m = req.data.ptnode_list;
                const node = try self.open(m.node);
                if (node.tag != .ptnode) return error.CapDecryptFailed;
                const result = try self.service.ptnode_list(node.target.ptnode, m.index, m.offset, m.count);
                return .{ .ptnode_list = .{ .payload = result, .err = .OK } };
            },
            .ptnode_delete => {
                const m = req.data.ptnode_delete;
                const node = try self.open(m.node);
                if (node.tag != .ptnode) return error.CapDecryptFailed;
                try self.service.ptnode_delete(node.target.ptnode, m.index, m.slot);
                return .{ .ptnode_delete = .{ .payload = {}, .err = .OK } };
            },
            .ptnode_delete_range => {
                const m = req.data.ptnode_delete_range;
                const node = try self.open(m.node);
                if (node.tag != .ptnode) return error.CapDecryptFailed;
                try self.service.ptnode_delete_range(node.target.ptnode, m.index, m.slot, m.count);
                return .{ .ptnode_delete_range = .{ .payload = {}, .err = .OK } };
            },
            .tlb_flush => {
                const m = req.data.tlb_flush;
                try self.service.tlb_flush(m.addr, m.len);
                return .{ .tlb_flush = .{ .payload = {}, .err = .OK } };
            },
            .mem_size => {
                const m = req.data.mem_size;
                const frame = try self.open(m.frame);
                if (frame.tag != .mem) return error.CapDecryptFailed;
                return .{ .mem_size = .{ .payload = frame.target.shared.prefix.bytes(), .err = .OK } };
            },
            .refcount => {
                const m = req.data.refcount;
                const frame = try self.open(m.frame);
                if (frame.tag != .mem) return error.CapDecryptFailed;
                if (!frame.target.shared.refcount) return error.PermissionDenied;
                const count = try self.service.refcount(frame.target.shared.prefix);
                return .{ .refcount = .{ .payload = count, .err = .OK } };
            },
            .getSpan => {
                const m = req.data.getSpan;
                const node = try self.open(m.node);
                if (node.tag != .ptnode) return error.CapDecryptFailed;
                const prefix = try self.service.getSpan(node.target.ptnode, m.addr, m.len);
                return .{ .getSpan = .{ .payload = self.sealFrame(prefix), .err = .OK } };
            },
            else => return error.CapDecryptFailed,
        }
    }

    /// errorBody builds the error reply for `tag`.
    fn errorBody(tag: Tag, err: Error) P.RespBody {
        const wire_err: WireError = WireError.init(err);
        return switch (tag) {
            .ptnode_create => .{ .ptnode_create = .{ .payload = @splat(0), .err = wire_err } },
            .ptnode_destroy => .{ .ptnode_destroy = .{ .payload = @splat(0), .err = wire_err } },
            .ptnode_put_entry => .{ .ptnode_put_entry = .{ .payload = {}, .err = wire_err } },
            .ptnode_put_range => .{ .ptnode_put_range = .{ .payload = {}, .err = wire_err } },
            .ptnode_put_block => .{ .ptnode_put_block = .{ .payload = {}, .err = wire_err } },
            .ptnode_put_index => .{ .ptnode_put_index = .{ .payload = {}, .err = wire_err } },
            .ptnode_get => .{ .ptnode_get = .{ .payload = @splat(0), .err = wire_err } },
            .ptnode_list => .{ .ptnode_list = .{ .payload = .{}, .err = wire_err } },
            .ptnode_delete => .{ .ptnode_delete = .{ .payload = {}, .err = wire_err } },
            .ptnode_delete_range => .{ .ptnode_delete_range = .{ .payload = {}, .err = wire_err } },
            .mem_size => .{ .mem_size = .{ .payload = 0, .err = wire_err } },
            .refcount => .{ .refcount = .{ .payload = 0, .err = wire_err } },
            .getSpan => .{ .getSpan = .{ .payload = @splat(0), .err = wire_err } },
            else => .{ .tlb_flush = .{ .payload = {}, .err = wire_err } },
        };
    }

    /// serveHandle adapts `handle` to the asker's handler.
    fn serveHandle(ctx: *anyopaque, req_id: u64, req: P.ReqBody) ?P.RespBody {
        _ = req_id;
        const self: *Server = @ptrCast(@alignCast(ctx));
        return self.handle(req) catch |err| errorBody(req.tag, err);
    }
};
