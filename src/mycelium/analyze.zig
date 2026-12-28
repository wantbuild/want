const std = @import("std");
const stores = @import("stores");

const myc = @import("mycelium.zig");

/// ProgKey identifies one program's analysis: the program blob plus the
/// context it is analyzed under. The context matters because INPUT nodes are
/// typed by the proc's declared input descriptor and SELF nodes are typed by
/// the whole Proc/Lazy (both its in and out), so a program whose bytes are
/// otherwise identical analyzes differently under a different out. A lazy has
/// no input, so its key uses cid 0 for in.
pub const ProgKey = struct {
    prog: stores.CID,
    in: stores.CID,
    out: stores.CID,
};

pub const ProgInfo = struct {
    key: ProgKey,
    input: Prog,
    nodes: []const NodeInfo,
    /// calls_into are all the programs referenced by this program. They are
    /// the callees discovered in the program's constant data; the reverse
    /// edges (which callers reference a callee) live in Lyzer.rcs so an
    /// eviction can walk back up the call graph.
    calls_into: []const stores.CID,
    /// callees are the programs calls_into names, each with the context it
    /// was analyzed under. check walks them so the whole call graph is
    /// validated before anything is lowered.
    callees: []const Callee = &.{},
    /// checked is set once checkGraph has validated this entry and everything
    /// it calls into (transitively).
    checked: bool = false,
    /// checking guards checkGraph against cycles in the call graph.
    checking: bool = false,
    /// arena owns this analysis: input.nodes, nodes, calls_into, and every
    /// transient allocation made while analyzing. It is deinitialized by
    /// Lyzer.evict (or deinit).
    arena: std.heap.ArenaAllocator,
};

// Prog is the data and instruction stream for a program, loaded into memory.
const Prog = struct {
    ctx: ProgCtx,
    data: ?myc.AnyValue,
    nodes: []const myc.I,
};

const outer = @This();

/// progIn returns the cid that identifies a context's input side: the proc's
/// declared input descriptor, or 0 for a lazy (which has no input).
fn progIn(ctx: ProgCtx) stores.CID {
    return switch (ctx) {
        .proc => |p| p.in.ref.cid,
        .lazy => 0,
    };
}

/// progOut returns the cid of a context's declared output. SELF's type carries
/// the whole Proc/Lazy, so two programs that share bytes and input but declare
/// different outputs are distinct analyses and must not share a cache entry.
fn progOut(ctx: ProgCtx) stores.CID {
    return switch (ctx) {
        .proc => |p| p.out.ref.cid,
        .lazy => |l| l.out.ref.cid,
    };
}

/// Callee is a program referenced by another program, together with the
/// context its Proc/Lazy value declares it should be analyzed under.
pub const Callee = struct {
    aprog: myc.AnyProg,
    ctx: ProgCtx,
};

/// Lyzer is a cache of mycelium program analyses. It owns the memory for every
/// analysis it produces and a private store for the descriptors minted while
/// analyzing, so a cached ProgInfo stays valid for the analyzer's lifetime
/// regardless of what happens to the store the program came from.
///
/// Analysis is recursive: analyzing a program also analyzes the programs its
/// constant data references, so the whole statically-visible call graph is
/// cached in one pass. `rcs` (reverse calls) maps each callee program to the
/// cached programs that call into it, which is what lets evict remove a
/// callee and everything that depends on it without leaving stale edges.
pub const Lyzer = struct {
    a: std.mem.Allocator,
    /// mem is the descriptor store this analyzer owns and mints into, unless
    /// `shared` is set.
    mem: stores.Mem = undefined,
    /// shared, when set, is the descriptor store this analyzer mints and reads
    /// through. Shards of one Translator share a single store, so a descriptor
    /// minted by one shard is visible to every other. The owner outlives this
    /// analyzer.
    shared: ?*stores.Mem = null,
    cache: std.AutoHashMapUnmanaged(ProgKey, *ProgInfo),
    /// rcs maps a callee program's cid to the caller keys that reference it.
    rcs: std.AutoHashMapUnmanaged(stores.CID, std.ArrayListUnmanaged(ProgKey)),
    /// rw_overlay backs readStore; it must live at a stable address because
    /// the RO/RW values it hands out point back at it.
    rw_overlay: stores.OverlayRW = undefined,
    /// mutex makes one analyzer safe for concurrent callers. The public entry
    /// points take it; the internal *Locked functions assume it is held.
    mutex: std.Io.Mutex = .init,

    pub fn init(a: std.mem.Allocator) Lyzer {
        return .{
            .a = a,
            .mem = stores.Mem.init(a),
            .cache = .{},
            .rcs = .{},
        };
    }

    /// initShared creates an analyzer that mints and reads descriptors through
    /// `mem` instead of a store of its own. The caller owns `mem` and must
    /// outlive this analyzer.
    pub fn initShared(a: std.mem.Allocator, mem: *stores.Mem) Lyzer {
        return .{
            .a = a,
            .shared = mem,
            .cache = .{},
            .rcs = .{},
        };
    }

    /// store returns the descriptor store this analyzer reads and writes.
    fn store(self: *Lyzer) *stores.Mem {
        return self.shared orelse &self.mem;
    }

    pub fn deinit(self: *Lyzer) void {
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            const info = entry.value_ptr.*;
            info.arena.deinit();
            self.a.destroy(info);
        }
        self.cache.deinit(self.a);

        var rit = self.rcs.iterator();
        while (rit.next()) |entry| entry.value_ptr.deinit(self.a);
        self.rcs.deinit(self.a);

        if (self.shared == null) self.mem.deinit();
    }

    /// readStore returns the store analysis runs against: descriptors minted
    /// during analysis are posted to the analyzer's descriptor store, and reads
    /// fall through to `s`.
    fn readStore(self: *Lyzer, s: stores.RO) stores.RW {
        self.rw_overlay = .{ .a = self.store().rw(), .b = s };
        return self.rw_overlay.rw();
    }

    /// memRO exposes the analyzer's private descriptor store, so callers whose
    /// later processing (e.g. the mvm's bytecode compiler) must load a cached
    /// analysis' descriptors can read them back.
    pub fn memRO(self: *Lyzer) stores.RO {
        return self.store().ro();
    }

    fn loadProg(self: *Lyzer, io: std.Io, s: stores.RO, ctx: ProgCtx, anyprog: myc.AnyProg, a: std.mem.Allocator) !Prog {
        _ = self;
        const buf_size = anyprog.payloadBytes();
        const buf = try a.alloc(u8, buf_size);
        const n = s.get(io, anyprog.ref.cid, buf) catch |e| switch (e) {
            error.EndOfStream => return error.ShortProg,
            else => return e,
        };
        if (n < buf_size) return error.ShortProg;

        const data: ?myc.AnyValue = if (anyprog.has_data) blk: {
            var av: myc.AnyValue = undefined;
            const dst: *[myc.ANY_VALUE_BYTES]u8 = @ptrCast(&av);
            @memcpy(dst, buf[0..myc.ANY_VALUE_BYTES]);
            break :blk av;
        } else null;

        const base: usize = if (anyprog.has_data) myc.ANY_VALUE_BYTES else 0;
        const slots = try a.alloc(myc.I, anyprog.len);
        for (slots, 0..) |*node, k| {
            const off = base + k * @sizeOf(u32);
            node.* = myc.Builder.decode(std.mem.readInt(u32, buf[off..][0..4], .little));
        }
        return .{ .ctx = ctx, .data = data, .nodes = slots };
    }

    /// analyze returns the cached analysis for `aprog` under `pctx`, loading,
    /// analyzing, and caching it (and every program it calls into) on first
    /// use. The returned ProgInfo is owned by the analyzer and stays valid
    /// until it is evicted or the analyzer is deinitialized.
    pub fn analyze(self: *Lyzer, io: std.Io, s: stores.RW, pctx: ProgCtx, aprog: myc.AnyProg) !*const ProgInfo {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.analyzeLocked(io, s, pctx, aprog);
    }

    /// analyzeLocked is analyze with the analyzer's mutex already held.
    fn analyzeLocked(self: *Lyzer, io: std.Io, s: stores.RW, pctx: ProgCtx, aprog: myc.AnyProg) !*const ProgInfo {
        const key = ProgKey{ .prog = aprog.ref.cid, .in = progIn(pctx), .out = progOut(pctx) };
        if (self.cache.get(key)) |info| return info;

        const info = try self.a.create(ProgInfo);
        info.arena = std.heap.ArenaAllocator.init(self.a);
        var inserted = false;
        errdefer {
            if (inserted) {
                self.evictLocked(key.prog);
            } else {
                info.arena.deinit();
                self.a.destroy(info);
            }
        }
        const aa = info.arena.allocator();

        const prog = try self.loadProg(io, s.ro(), pctx, aprog, aa);
        const infos = try aa.alloc(NodeInfo, prog.nodes.len);
        try outer.analyze(io, aa, self.readStore(s.ro()), pctx, prog.data, prog.nodes, infos);

        info.key = key;
        info.input = prog;
        info.nodes = infos;
        info.calls_into = &.{};
        info.callees = &.{};
        info.checked = false;
        info.checking = false;

        // Insert before walking the callees so a self-recursive (or mutually
        // recursive) program resolves to this entry instead of looping.
        try self.cache.put(self.a, key, info);
        inserted = true;

        // Analyze everything this program references, and record both
        // directions of each call edge.
        var callees: std.ArrayListUnmanaged(Callee) = .empty;
        defer callees.deinit(aa);
        try self.collectCallees(io, s.ro(), aa, prog.data, &callees);

        var seen: std.AutoHashMapUnmanaged(stores.CID, void) = .empty;
        defer seen.deinit(aa);
        var unique: std.ArrayListUnmanaged(Callee) = .empty;
        defer unique.deinit(aa);
        for (callees.items) |c| {
            const gop = try seen.getOrPut(aa, c.aprog.ref.cid);
            if (gop.found_existing) continue;
            try unique.append(aa, c);
        }

        if (unique.items.len > 0) {
            const cids = try aa.alloc(stores.CID, unique.items.len);
            for (unique.items, 0..) |c, i| cids[i] = c.aprog.ref.cid;
            info.calls_into = cids;
            info.callees = try aa.dupe(Callee, unique.items);
        }
        // Analyze the referenced programs and record the reverse edges. A
        // referenced value that does not stand on its own as analyzable
        // mycelium (an accelerator's internal program, for instance) is left
        // uncached: the caller's own types do not depend on it, so this is not
        // an error, and it has no cached analysis to evict.
        for (unique.items) |c| {
            _ = self.analyzeLocked(io, s, c.ctx, c.aprog) catch continue;
            try self.addCaller(c.aprog.ref.cid, key);
        }
        return info;
    }

    /// addCaller records that `caller` calls into the program `callee`.
    fn addCaller(self: *Lyzer, callee: stores.CID, caller: ProgKey) !void {
        const gop = try self.rcs.getOrPut(self.a, callee);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(self.a, caller);
    }

    /// evict removes the cached analysis for every context of program `prog`,
    /// together with every cached program that calls into it (transitively),
    /// so no cached analysis is left holding an edge to a missing entry. It is
    /// safe on cyclic call graphs (including direct recursion).
    pub fn evict(self: *Lyzer, prog: stores.CID) void {
        self.mutex.lockUncancelable(std.Options.debug_io);
        defer self.mutex.unlock(std.Options.debug_io);
        self.evictLocked(prog);
    }

    /// evictLocked is evict with the analyzer's mutex already held.
    fn evictLocked(self: *Lyzer, prog: stores.CID) void {
        var stack: std.ArrayListUnmanaged(ProgKey) = .empty;
        defer stack.deinit(self.a);
        var visited: std.AutoHashMapUnmanaged(ProgKey, void) = .empty;
        defer visited.deinit(self.a);

        // Seed with every context of the requested program.
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            if (entry.key_ptr.prog == prog) stack.append(self.a, entry.key_ptr.*) catch {};
        }

        while (stack.pop()) |k| {
            const gop = visited.getOrPut(self.a, k) catch continue;
            if (gop.found_existing) continue;
            const info = self.cache.get(k) orelse continue;

            // Callers depend on this entry: queue them, then drop the reverse
            // edge list for this program.
            if (self.rcs.getPtr(k.prog)) |callers| {
                for (callers.items) |caller| stack.append(self.a, caller) catch {};
                callers.deinit(self.a);
                _ = self.rcs.remove(k.prog);
            }
            // Drop this entry's forward edges so the callees' reverse lists do
            // not keep referring to the entry being freed.
            for (info.calls_into) |callee| {
                const list = self.rcs.getPtr(callee) orelse continue;
                removeCaller(list, k);
                if (list.items.len == 0) {
                    list.deinit(self.a);
                    _ = self.rcs.remove(callee);
                }
            }

            _ = self.cache.remove(k);
            info.arena.deinit();
            self.a.destroy(info);
        }
    }

    /// check analyzes the program (caching the result on first use) and then
    /// validates it and every program in its call graph. Nothing that fails a
    /// check may be lowered, so the Translator compiles through this.
    pub fn check(self: *Lyzer, io: std.Io, s: stores.RW, pctx: ProgCtx, aprog: myc.AnyProg) !*const ProgInfo {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.checkLocked(io, s, pctx, aprog);
    }

    /// checkLocked is check with the analyzer's mutex already held.
    fn checkLocked(self: *Lyzer, io: std.Io, s: stores.RW, pctx: ProgCtx, aprog: myc.AnyProg) !*const ProgInfo {
        const info: *ProgInfo = @constCast(try self.analyzeLocked(io, s, pctx, aprog));
        try self.checkGraphLocked(io, s, info);
        return info;
    }

    /// checkGraphLocked validates info and then every callee it references. A
    /// callee that fails to analyze is an error here, unlike in analyze, which
    /// leaves unanalyzable referenced values uncached: the caller is about to
    /// lower this program and must not lower anything uncheckable. The checking
    /// flag lets cyclic call graphs terminate.
    fn checkGraphLocked(self: *Lyzer, io: std.Io, s: stores.RW, info: *ProgInfo) !void {
        if (info.checked or info.checking) return;
        info.checking = true;
        defer info.checking = false;

        var tmp = std.heap.ArenaAllocator.init(self.a);
        defer tmp.deinit();
        const a = tmp.allocator();
        const rw = self.readStore(s.ro());
        try outer.check(io, a, rw, info.input.ctx, info.input.data, info.input.nodes, info.nodes);
        try outer.assertNoRun(info.input.nodes, info.nodes);
        try outer.assertNoOpaque(io, a, rw, info.input.nodes, info.nodes);

        for (info.callees) |c| {
            const child: *ProgInfo = @constCast(try self.analyzeLocked(io, s, c.ctx, c.aprog));
            try self.checkGraphLocked(io, s, child);
        }
        info.checked = true;
    }

    /// checkReport is `check` with diagnostics: it fills `fail` with the first
    /// rejected node, exactly like the free checkReport, but reuses a cached
    /// analysis instead of re-analyzing.
    pub fn checkReport(self: *Lyzer, io: std.Io, s: stores.RW, pctx: ProgCtx, aprog: myc.AnyProg, fail: *CheckFail) !*const ProgInfo {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const info = self.analyzeLocked(io, s, pctx, aprog) catch |e| {
            fail.* = .{ .err = e };
            return e;
        };
        var tmp = std.heap.ArenaAllocator.init(self.a);
        defer tmp.deinit();
        const a = tmp.allocator();
        const rw = self.readStore(s.ro());
        try outer.reportCheck(io, a, rw, pctx, info.input.data, info.input.nodes, info.nodes, fail);
        return info;
    }

    /// collectCallees decodes a program's constant data and appends every
    /// program it references (the Proc/Lazy values embedded in it) to `out`.
    /// The walk is structural: it follows the data value's type and bit
    /// layout, so a Proc nested inside a product/array/sum (or behind a Ref)
    /// is found too.
    fn collectCallees(self: *Lyzer, io: std.Io, s: stores.RO, aa: std.mem.Allocator, data: ?myc.AnyValue, out: *std.ArrayListUnmanaged(Callee)) !void {
        _ = self;
        const av = data orelse return;
        var mt = try myc.ManagedType.init(io, aa, s, av._type);
        defer mt.deinit();
        const n_bits = try mt.x.sizeOf(io, aa, s);
        if (n_bits == 0) return;
        const buf = try aa.alloc(u8, (n_bits + 7) / 8);
        _ = s.get(io, av.ref.cid, buf) catch return;
        var tmp = std.heap.ArenaAllocator.init(aa);
        defer tmp.deinit();
        try walkCallees(io, tmp.allocator(), aa, s, mt.x, buf, out, 0);
    }
};

/// removeCaller removes `k` from a reverse-edge list, if present.
fn removeCaller(list: *std.ArrayListUnmanaged(ProgKey), k: ProgKey) void {
    for (list.items, 0..) |item, i| {
        if (item.prog == k.prog and item.in == k.in and item.out == k.out) {
            _ = list.swapRemove(i);
            return;
        }
    }
}

/// The remaining helpers extract concrete values out of a bit-packed mycelium
/// value given its type, which is how collectCallees finds embedded programs.
/// readBitsValue copies `bit_count` little-endian bits at `bit_off` into `dst`.
fn readBitsValue(value: []const u8, bit_off: usize, bit_count: usize, dst: []u8) void {
    @memset(dst, 0);
    var i: usize = 0;
    while (i < bit_count) : (i += 1) {
        const si = bit_off + i;
        if (si / 8 >= value.len) break;
        const bit = (value[si / 8] >> @intCast(si % 8)) & 1;
        dst[i / 8] |= @as(u8, bit) << @intCast(i % 8);
    }
}

/// readBitsAlloc returns a fresh byte buffer holding `bit_count` bits of
/// `value` at `bit_off`, or an empty slice when the bits lie outside `value`.
fn readBitsAlloc(a: std.mem.Allocator, value: []const u8, bit_off: usize, bit_count: usize) ![]const u8 {
    if (bit_count == 0) return &.{};
    if (bit_off + bit_count > value.len * 8) return &.{};
    const out = try a.alloc(u8, (bit_count + 7) / 8);
    readBitsValue(value, bit_off, bit_count, out);
    return out;
}

/// readCid reads the 256-bit Ref at the start of a value.
fn readCid(value: []const u8) stores.CID {
    var c: stores.CID = 0;
    readBitsValue(value, 0, 256, std.mem.asBytes(&c));
    return c;
}

/// readUint reads up to 64 little-endian bits at `bit_off`.
fn readUint(value: []const u8, bit_off: usize, bit_count: usize) u64 {
    var x: u64 = 0;
    const n = (bit_count + 7) / 8;
    readBitsValue(value, bit_off, bit_count, std.mem.asBytes(&x)[0..n]);
    return x;
}

/// anyProgFromBits reads an AnyProg (the payload of a Proc or Lazy value) from
/// the bit-packed bytes at `bit_off`.
fn anyProgFromBits(value: []const u8, bit_off: usize) myc.AnyProg {
    var ap: myc.AnyProg = std.mem.zeroes(myc.AnyProg);
    const n = @bitSizeOf(myc.AnyProg) / 8;
    readBitsValue(value, bit_off, @bitSizeOf(myc.AnyProg), std.mem.asBytes(&ap)[0..n]);
    return ap;
}

/// plausibleProg reports whether an AnyProg parsed out of a value could
/// actually name a program blob: its instruction count must fit in a program
/// blob. It guards the walk against misreading a non-Proc value as a Ref.
fn plausibleProg(ap: myc.AnyProg) bool {
    return ap.len <= stores.MAX_BLOB_SIZE / @sizeOf(u32);
}

/// mayContainCallee reports whether a value of `ty` can hold a Proc or Lazy
/// (directly or inside an erased AnyValue). Leaf types and aggregates of
/// leaves need no walking: skipping them avoids reading or iterating large
/// embedded data blobs (for example a multi-megabyte embedded binary stored as
/// a List(Byte) constant) just to discover they contain no programs.
fn mayContainCallee(io: std.Io, a: std.mem.Allocator, s: stores.RO, ty: myc.DynType, depth: u32) anyerror!bool {
    return mayContainCalleeCtx(io, a, s, ty, null, depth);
}

fn mayContainCalleeCtx(io: std.Io, a: std.mem.Allocator, s: stores.RO, ty: myc.DynType, binder: ?myc.AnyType, depth: u32) anyerror!bool {
    if (depth > 32) return true;
    return switch (ty) {
        .proc, .lazy, .any_lazy, .any_value => true,
        .bit, .any_prog, .any_type, .type2, .port, .opaque_, .run => false,
        .array => |arr| blk: {
            var et = try myc.ManagedType.initCtx(io, a, s, arr.elem, binder);
            defer et.deinit();
            break :blk try mayContainCalleeCtx(io, a, s, et.x, binder, depth + 1);
        },
        .list => |l| blk: {
            var et = try myc.ManagedType.initCtx(io, a, s, l.elem, binder);
            defer et.deinit();
            break :blk try mayContainCalleeCtx(io, a, s, et.x, binder, depth + 1);
        },
        .ref => |r| blk: {
            var et = try myc.ManagedType.initCtx(io, a, s, r.elem, binder);
            defer et.deinit();
            if (et.x == .run) break :blk false;
            break :blk try mayContainCalleeCtx(io, a, s, et.x, binder, depth + 1);
        },
        .product => |fields| blk: {
            for (fields) |f| {
                var ft = try myc.ManagedType.initCtx(io, a, s, f, binder);
                defer ft.deinit();
                if (try mayContainCalleeCtx(io, a, s, ft.x, binder, depth + 1)) break :blk true;
            }
            break :blk false;
        },
        .sum => |cases| blk: {
            for (cases) |c| {
                var ct = try myc.ManagedType.initCtx(io, a, s, c, binder);
                defer ct.deinit();
                if (try mayContainCalleeCtx(io, a, s, ct.x, binder, depth + 1)) break :blk true;
            }
            break :blk false;
        },
        .distinct => |d| blk: {
            var bt = try myc.ManagedType.initCtx(io, a, s, d.base, binder);
            defer bt.deinit();
            break :blk try mayContainCalleeCtx(io, a, s, bt.x, binder, depth + 1);
        },
        .tree => |t| blk: {
            const root = try myc.DynType.treeRoot(io, t);
            var bt = try myc.ManagedType.initCtx(io, a, s, t.node, root);
            defer bt.deinit();
            break :blk try mayContainCalleeCtx(io, a, s, bt.x, root, depth + 1);
        },
    };
}

/// walkCallees recursively walks one typed value and appends every referenced
/// program to `out`. `depth` bounds the walk so a self-referential value
/// (e.g. a Ref cycle) cannot recurse forever.
fn walkCallees(io: std.Io, a: std.mem.Allocator, out_a: std.mem.Allocator, s: stores.RO, ty: myc.DynType, value: []const u8, out: *std.ArrayListUnmanaged(Callee), depth: u32) anyerror!void {
    return walkCalleesCtx(io, a, out_a, s, ty, value, out, null, depth);
}

fn walkCalleesCtx(io: std.Io, a: std.mem.Allocator, out_a: std.mem.Allocator, s: stores.RO, ty: myc.DynType, value: []const u8, out: *std.ArrayListUnmanaged(Callee), binder: ?myc.AnyType, depth: u32) anyerror!void {
    if (depth > 32) return;
    if (!try mayContainCalleeCtx(io, a, s, ty, binder, depth)) return;
    switch (ty) {
        .proc => |p| {
            if (value.len * 8 < myc.PROC_BITS) return;
            const ap = anyProgFromBits(value, 0);
            if (!plausibleProg(ap)) return;
            try out.append(out_a, .{ .aprog = ap, .ctx = .{ .proc = p } });
        },
        .lazy => |l| {
            if (value.len * 8 < myc.LAZY_BITS) return;
            const ap = anyProgFromBits(value, 0);
            if (!plausibleProg(ap)) return;
            try out.append(out_a, .{ .aprog = ap, .ctx = .{ .lazy = l } });
        },
        .product => |fields| {
            var off: usize = 0;
            for (fields) |f| {
                var ft = try myc.ManagedType.initCtx(io, a, s, f, binder);
                defer ft.deinit();
                const b = try ft.x.sizeOf(io, a, s);
                if (b > 0) {
                    const sub = try readBitsAlloc(a, value, off, b);
                    try walkCalleesCtx(io, a, out_a, s, ft.x, sub, out, binder, depth + 1);
                }
                off += b;
            }
        },
        .array => |arr| {
            var et = try myc.ManagedType.initCtx(io, a, s, arr.elem, binder);
            defer et.deinit();
            const es = try et.x.sizeOf(io, a, s);
            if (es == 0) return;
            for (0..arr.len) |i| {
                if ((i + 1) * es > value.len * 8) return;
                const sub = try readBitsAlloc(a, value, i * es, es);
                try walkCalleesCtx(io, a, out_a, s, et.x, sub, out, binder, depth + 1);
            }
        },
        .sum => |cases| {
            if (cases.len == 0) return;
            var max_bits: usize = 0;
            for (cases) |c| {
                var ct = try myc.ManagedType.initCtx(io, a, s, c, binder);
                defer ct.deinit();
                max_bits = @max(max_bits, try ct.x.sizeOf(io, a, s));
            }
            const tag_bits: usize = if (cases.len <= 1) 0 else std.math.log2_int_ceil(usize, cases.len);
            const tag: usize = if (tag_bits == 0) 0 else @intCast(readUint(value, max_bits, tag_bits));
            if (tag >= cases.len) return;
            var ct = try myc.ManagedType.initCtx(io, a, s, cases[tag], binder);
            defer ct.deinit();
            const cb = try ct.x.sizeOf(io, a, s);
            if (cb > 0) {
                const sub = try readBitsAlloc(a, value, 0, cb);
                try walkCalleesCtx(io, a, out_a, s, ct.x, sub, out, binder, depth + 1);
            }
        },
        .distinct => |d| {
            var bt = try myc.ManagedType.initCtx(io, a, s, d.base, binder);
            defer bt.deinit();
            try walkCalleesCtx(io, a, out_a, s, bt.x, value, out, binder, depth + 1);
        },
        .tree => |t| {
            const root = try myc.DynType.treeRoot(io, t);
            var bt = try myc.ManagedType.initCtx(io, a, s, t.node, root);
            defer bt.deinit();
            try walkCalleesCtx(io, a, out_a, s, bt.x, value, out, root, depth + 1);
        },
        .ref => |r| {
            const cid = readCid(value);
            var et = try myc.ManagedType.initCtx(io, a, s, r.elem, binder);
            defer et.deinit();
            // A Ref(Run) has no stored length, so its pointee cannot be
            // walked; Run values are rejected by assertNoRun anyway.
            if (et.x == .run) return;
            const b = try et.x.sizeOf(io, a, s);
            if (b == 0) return;
            const buf = try a.alloc(u8, (b + 7) / 8);
            _ = s.get(io, cid, buf) catch return;
            try walkCalleesCtx(io, a, out_a, s, et.x, buf, out, binder, depth + 1);
        },
        .list => |l| {
            const cid = readCid(value);
            const len: myc.Size = @intCast(readUint(value, 256, 32));
            if (len == 0) return;
            const arr: myc.DynType = .{ .array = .{ .elem = l.elem, .len = len } };
            var et = try myc.ManagedType.initCtx(io, a, s, l.elem, binder);
            defer et.deinit();
            const es = try et.x.sizeOf(io, a, s);
            const total = (es * len + 7) / 8;
            const buf = try a.alloc(u8, total);
            _ = s.get(io, cid, buf) catch return;
            try walkCalleesCtx(io, a, out_a, s, arr, buf, out, binder, depth + 1);
        },
        .any_value => {
            if (value.len < myc.ANY_VALUE_BYTES) return;
            var av: myc.AnyValue = std.mem.zeroes(myc.AnyValue);
            const dst: *[myc.ANY_VALUE_BYTES]u8 = @ptrCast(&av);
            @memcpy(dst, value[0..myc.ANY_VALUE_BYTES]);
            var vt = try myc.ManagedType.initCtx(io, a, s, av._type, binder);
            defer vt.deinit();
            const b = try vt.x.sizeOf(io, a, s);
            if (b == 0) return;
            const buf = try a.alloc(u8, (b + 7) / 8);
            _ = s.get(io, av.ref.cid, buf) catch return;
            try walkCalleesCtx(io, a, out_a, s, vt.x, buf, out, binder, depth + 1);
        },
        .any_lazy => {
            // An AnyLazy is a Lazy whose output descriptor travels with the
            // value: the AnyProg is followed by the AnyType of its output.
            if (value.len * 8 < myc.ANY_LAZY_BITS) return;
            const ap = anyProgFromBits(value, 0);
            if (!plausibleProg(ap)) return;
            try out.append(out_a, .{ .aprog = ap, .ctx = .{ .lazy = .{ .out = anyTypeAt(value, 36) } } });
        },
        // A bare AnyProg carries no Proc/Lazy descriptor, so there is no
        // context to analyze it under; AnyType/leaf types reference no program.
        // A Run has no known size and no length, so it has no walkable body.
        .any_prog, .any_type, .bit, .type2, .port, .opaque_, .run => {},
    }
}

/// Cond is a condition node.
/// gate must point to a Node of type Bit
pub const Cond = packed struct(u32) {
    gate: u31,
    negated: bool,

    /// gateIdx should be the bit that determines the condition.
    pub fn init(gateIdx: u32, negate: bool) Cond {
        return .{ .gate = @as(u32, gateIdx), .negated = negate };
    }

    pub fn getGate(self: Cond) u32 {
        return @as(u32, self.gate);
    }
};

/// KnownAt reports whether a node's value is known at compile time
/// (constant) or only at runtime.
pub const KnownAt = union(enum(u2)) {
    /// constant means this value is always determined.
    constant,
    /// calltime means determined at the time the function is called.
    /// INPUT is what starts this, and then it infects everything as it propagates.
    calltime,
    /// after_io means this value is known only after IO has taken place
    /// ASK is what starts this, and it infects everything as it propagates
    after_io,

    pub fn join2(a: KnownAt, b: KnownAt) KnownAt {
        if (a == .after_io or b == .after_io) return .after_io;
        if (a == .calltime or b == .calltime) return .calltime;
        return .constant;
    }

    pub fn join3(a: KnownAt, b: KnownAt, c: KnownAt) KnownAt {
        return join2(a, join2(b, c));
    }
};

/// NodeInfo is static analysis information about a node in a Prog.
pub const NodeInfo = struct {
    known_at: KnownAt,
    type_: myc.DynType,
    /// conds is a list of the conditions that must be satisfied for this node to exist.
    conds: []const Cond,
    /// effects are the indexes of nodes that perform a port operation, upstream from this node.
    effects: []const u32,
    /// loop if set is the LOOP_ENTER node
    loop: ?u32,
    /// map, when set, is the MAP_ENTER node whose per-element scope this
    /// node's value is computed in. A MAP_ENTER's own map is itself: its
    /// value is that scope's element. Every other node's map is the
    /// innermost map of its operands; nodes in no map are computed once.
    /// MAP_EXIT's map is the enclosing scope of the scope it closes.
    map: ?u32,
    /// out_degree is the number of nodes referencing this one.
    /// I1's have the longest reach at u24.
    out_degree: u24,
};

/// ProgCtx is one of lazy / proc
pub const ProgCtx = union(enum) {
    lazy: myc.LazyType,
    proc: myc.ProcType,
};

/// analyze performs static analysis on prog, and writes information to infos.
pub fn analyze(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ctx: ProgCtx, data: ?myc.AnyValue, prog: []const myc.I, infos: []NodeInfo) !void {
    if (prog.len != infos.len) return error.LengthMismatch;
    for (prog, 0..) |_, i| {
        const iu: u32 = @intCast(i);
        const map = try analyzeMap(infos, prog, iu);
        infos[i] = .{
            .type_ = try analyzeType(io, a, rw, ctx, data, infos, prog, iu),
            .conds = try analyzeCond(a, infos, prog, iu),
            .known_at = analyzeKnownAt(infos, prog, iu),
            .effects = try analyzeEffects(a, infos, prog, iu),
            .out_degree = 0, // need to compute at the end,
            .loop = null,
            .map = map,
        };
    }
    for (prog, 0..) |ix, i| {
        switch (ix) {
            .i0 => {},
            .i1 => |ix1| {
                infos[try rel(i, ix1.arg0)].out_degree += 1;
            },
            .i2 => |ix2| {
                infos[try rel(i, ix2.arg0)].out_degree += 1;
                infos[try rel(i, ix2.arg1)].out_degree += 1;
            },
            .i3 => |ix3| {
                infos[try rel(i, ix3.arg0)].out_degree += 1;
                infos[try rel(i, ix3.arg1)].out_degree += 1;
                infos[try rel(i, ix3.arg2)].out_degree += 1;
            },
        }
    }
}

/// analyzeMap computes the map context of the node at index `i`: the
/// MAP_ENTER whose per-element scope the node's value is computed in, or null
/// when the node is computed once.
///
/// MAP_ENTER's own context is itself (its value is that scope's element), so
/// the enclosing context of a map is the context of its array operand.
/// MAP_EXIT is outside the scope it closes and takes its context from the
/// MAP_ENTER that its operand belongs to. Every other node's context is the
/// innermost context of its operands; operands from separate, unnested maps
/// are rejected.
fn analyzeMap(infos: []const NodeInfo, nodes: []const myc.I, i: u32) !?u32 {
    const ix = nodes[i];
    return switch (ix) {
        .i0 => null,
        .i1 => |inst| switch (inst.op) {
            .MAP_ENTER => i,
            .MAP_EXIT => blk: {
                const x_abs = try rel(i, inst.arg0);
                const enter = infos[x_abs].map orelse return error.MapExitWithoutEnter;
                break :blk mapParent(infos, nodes, enter);
            },
            else => joinMaps(infos, nodes, &.{
                infos[try rel(i, inst.arg0)].map,
            }),
        },
        .i2 => |inst| joinMaps(infos, nodes, &.{
            infos[try rel(i, inst.arg0)].map,
            infos[try rel(i, inst.arg1)].map,
        }),
        .i3 => |inst| joinMaps(infos, nodes, &.{
            infos[try rel(i, inst.arg0)].map,
            infos[try rel(i, inst.arg1)].map,
            infos[try rel(i, inst.arg2)].map,
        }),
    };
}

/// mapParent returns the map context enclosing the context `ctx` (a MAP_ENTER
/// node): the context its array operand is evaluated in.
fn mapParent(infos: []const NodeInfo, nodes: []const myc.I, ctx: u32) ?u32 {
    const inst = switch (nodes[ctx]) {
        .i1 => |ix| ix,
        else => return null,
    };
    if (inst.op != .MAP_ENTER) return null;
    const arr_abs = rel(ctx, inst.arg0) catch return null;
    return infos[arr_abs].map;
}

/// isAncestor reports whether the map context `ancestor` encloses `of`:
/// `of` itself or one of its parent contexts is `ancestor`.
fn isAncestor(infos: []const NodeInfo, nodes: []const myc.I, ancestor: u32, of: u32) bool {
    if (ancestor == of) return true;
    var cur = mapParent(infos, nodes, of);
    while (cur) |c| {
        if (c == ancestor) return true;
        cur = mapParent(infos, nodes, c);
    }
    return false;
}

/// joinMaps returns the innermost of the operand contexts `maps`, or null when
/// all are null. Contexts must nest: two contexts from separate maps are an
/// error.
fn joinMaps(infos: []const NodeInfo, nodes: []const myc.I, maps: []const ?u32) !?u32 {
    var best: ?u32 = null;
    for (maps) |m| {
        const x = m orelse continue;
        const b = best orelse {
            best = x;
            continue;
        };
        if (b == x) continue;
        if (isAncestor(infos, nodes, b, x)) {
            best = x;
            continue;
        }
        if (isAncestor(infos, nodes, x, b)) continue;
        return error.MapContextMismatch;
    }
    return best;
}

/// check runs post-analysis validation over the computed NodeInfos: any
/// well-formedness constraint that analyze does not enforce as it fills
/// the infos in. It reports the first violation it finds as an error.
pub fn check(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ctx: ProgCtx, data: ?myc.AnyValue, prog: []const myc.I, infos: []const NodeInfo) !void {
    if (prog.len != infos.len) return error.LengthMismatch;
    try checkResult(io, a, rw, ctx, infos);
    try assertNoRun(prog, infos);
    for (prog, 0..) |ix, i| try checkOne(io, a, rw, data, prog, infos, ix, i);
}

/// checkResult validates the program's final node: it is evaluated
/// unconditionally, and it must evaluate to the context's declared output
/// type (the proc's `out`, or the lazy's `out`).
fn checkResult(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ctx: ProgCtx, infos: []const NodeInfo) !void {
    // A zero-node program has no result to type-check; the lowerer rejects it
    // (it cannot produce a value), so there is nothing to validate here.
    if (infos.len == 0) return;
    const last = infos[infos.len - 1];
    if (last.loop != null) return error.ResultInLoop;
    if (last.conds.len != 0) return error.ResultConditional;
    // The result is evaluated once, so it must not be a value computed inside
    // a map scope; a map's results leave through MAP_EXIT.
    if (last.map != null) return error.ResultInMap;
    const out_at: myc.AnyType = switch (ctx) {
        .proc => |p| p.out,
        .lazy => |l| l.out,
    };
    const out_ty = try loadType(io, a, rw, out_at);
    // A bottom-typed result (the empty Sum a `#panic` produces) never yields a
    // value, so it conforms to any declared output; the surrounding context
    // (e.g. a `#match` arm) supplies the type the value would have had.
    if (!last.type_.eql(out_ty) and !isBottomType(last.type_)) return error.ResultTypeMismatch;
}

/// isBottomType reports whether `ty` is the bottom type: the empty Sum, the
/// type of a `#panic`. It conforms to any expected type because no value is
/// ever produced.
fn isBottomType(ty: myc.DynType) bool {
    return switch (ty) {
        .sum => |fs| fs.len == 0,
        else => false,
    };
}

/// checkOne runs check's per-instruction constraints on node `i`.
fn checkOne(io: std.Io, a: std.mem.Allocator, rw: stores.RW, data: ?myc.AnyValue, prog: []const myc.I, infos: []const NodeInfo, ix: myc.I, i: usize) !void {
    // A value computed outside the consumer's map scope is re-lowered inside
    // the loop, so it must be effect-free: recomputing a port effect once per
    // element is not the same program. MAP_ENTER's array is the loop setup and
    // MAP_EXIT's operand is the aggregated body, so neither is recomputed.
    switch (ix) {
        .i0 => {},
        .i1 => |inst| switch (inst.op) {
            .MAP_ENTER, .MAP_EXIT => {},
            else => try checkMapOperand(infos, i, inst.arg0),
        },
        .i2 => |inst| {
            try checkMapOperand(infos, i, inst.arg0);
            try checkMapOperand(infos, i, inst.arg1);
        },
        .i3 => |inst| {
            try checkMapOperand(infos, i, inst.arg0);
            try checkMapOperand(infos, i, inst.arg1);
            try checkMapOperand(infos, i, inst.arg2);
        },
    }
    switch (ix) {
        .i1 => |inst| switch (inst.op) {
            // WHICH extracts the active case index of a Sum.
            .WHICH => {
                var binder: ?myc.AnyType = null;
                const t = try unwrapTreeShape(io, a, rw, try argType(infos, i, inst.arg0), &binder);
                if (t != .sum) return error.WhichNonSum;
            },
            // MAP_ENTER maps over Arrays only: a List's length is a runtime
            // value, so its mapped result has no statically-known length.
            .MAP_ENTER => {
                const t = try argType(infos, i, inst.arg0);
                if (t != .array) return error.MapNonArray;
            },
            // MAP_EXIT takes its scope from its operand: a value that is not
            // in a map scope has no results to aggregate.
            .MAP_EXIT => {
                const x = try rel(i, inst.arg0);
                if (infos[x].map == null) return error.MapExitWithoutEnter;
            },
            else => {},
        },
        .i2 => |inst| switch (inst.op) {
            // APPLY, BRACE_APPLY, and ASK: the input operand must match
            // the callee's expected input type (the proc's `in`,
            // respectively the port's `motor`).
            .APPLY, .BRACE_APPLY => {
                const pt = try argType(infos, i, inst.arg0);
                if (pt != .proc) return error.ApplyNonProc;
                const in_ty = try loadType(io, a, rw, pt.proc.in);
                const arg_ty = try argType(infos, i, inst.arg1);
                if (!arg_ty.eql(in_ty)) return error.ApplyInputMismatch;
            },
            .ASK => {
                const pt = try argType(infos, i, inst.arg0);
                if (pt != .port) return error.AskNonPort;
                const in_ty = try loadType(io, a, rw, pt.port.motor);
                const arg_ty = try argType(infos, i, inst.arg1);
                if (!arg_ty.eql(in_ty)) return error.AskInputMismatch;
            },
            // CAST's checks live in checkCast.
            .CAST => try checkCast(io, a, rw, data, prog, infos, i, inst.arg0, inst.arg1),
            // CAST_DYN only requires matching size; the ref check is runtime.
            .CAST_DYN => try checkCastDyn(io, a, rw, data, prog, infos, i, inst.arg0, inst.arg1),
            // MUX: the selector must be Array[Bit, n] and the table
            // must hold exactly 2^n entries.
            .MUX => {
                const table = try argType(infos, i, inst.arg0);
                if (table != .array) return error.MuxNonArray;
                const sel = try argType(infos, i, inst.arg1);
                if (sel != .array) return error.MuxSelectorNotBits;
                const sel_elem = loadType(io, a, rw, sel.array.elem) catch return;
                if (sel_elem != .bit) return error.MuxSelectorNotBits;
                const n = sel.array.len;
                if (n < 32) {
                    const want = @as(u64, 1) << @intCast(n);
                    if (table.array.len != want) return error.MuxTableShape;
                }
            },
            // COND/COND_NOT's gate is a single bit: the leaf Bit, or an
            // Array[Bit, 1] (a width-1 bit string, e.g. a B1 unsigned
            // integer), which holds the same bit.
            .COND, .COND_NOT => {
                const gate = try argType(infos, i, inst.arg0);
                if (gate != .bit) {
                    if (gate != .array or gate.array.len != 1) return error.CondGateNonBit;
                    const elem = loadType(io, a, rw, gate.array.elem) catch return;
                    if (elem != .bit) return error.CondGateNonBit;
                }
            },
            // SLOT: a constant index must be within the array.
            .SLOT => {
                var binder: ?myc.AnyType = null;
                const t = try unwrapTreeShape(io, a, rw, try argType(infos, i, inst.arg0), &binder);
                if (t != .array) return error.SlotNonArray;
                try checkSizeIndex(io, a, rw, infos, i, inst.arg1);
                if (constIndex(io, a, rw, data, prog, try rel(i, inst.arg1))) |idx| {
                    if (idx >= t.array.len) return error.OutOfRange;
                }
            },
            // LIST_SLOT's index is a Size; list lengths are runtime
            // values, so no static bound applies.
            .LIST_SLOT => {
                var binder: ?myc.AnyType = null;
                const t = try unwrapTreeShape(io, a, rw, try argType(infos, i, inst.arg0), &binder);
                if (t != .list) return error.SlotNonList;
                try checkSizeIndex(io, a, rw, infos, i, inst.arg1);
            },
            // LIST_APPEND: the appended value must be the list's
            // element type.
            .LIST_APPEND => {
                const t = try argType(infos, i, inst.arg0);
                if (t != .list) return error.ListAppendNonList;
                const elem = try loadType(io, a, rw, t.list.elem);
                const x = try argType(infos, i, inst.arg1);
                if (!x.eql(elem)) return error.ListAppendElemMismatch;
            },
            // UNITE requires exactly one operand to be defined: a
            // cond gating one side must be complemented on the
            // other. Without any complementary pair the unite is
            // degenerate (both defined or both undefined together).
            .UNITE => {
                const xs = try argConds(infos, i, inst.arg0);
                const ys = try argConds(infos, i, inst.arg1);
                if (!hasComplement(xs, ys)) return error.DegenerateUnite;
            },
            // DO's effect operand must carry at least one upstream
            // port effect; otherwise the do performs nothing.
            .DO => {
                const eff = try argEffects(infos, i, inst.arg0);
                if (eff.len == 0) return error.DoNoEffect;
            },
            // UNWRAP's operand must be an Any-family cell (AnyValue or
            // AnyType); its static argument (arg0) names the type the cell
            // carries.
            .UNWRAP => {
                const t = try argType(infos, i, inst.arg1);
                if (t != .any_value and t != .any_type) return error.UnwrapNonAny;
            },
            // MAKE_ANYTYPE assembles the format from a Ref to the type
            // descriptor and its Type2 code.
            .MAKE_ANYTYPE => {
                const r = try argType(infos, i, inst.arg0);
                if (r != .ref) return error.MakeAnytypeNonRef;
                const t2 = try argType(infos, i, inst.arg1);
                if (t2 != .type2) return error.MakeAnytypeNonType2;
            },
            else => {},
        },
        .i3 => |inst| switch (inst.op) {
            // MAKE_ANYVALUE assembles the format from a Ref to the value and
            // an AnyType box naming the value's type.
            .MAKE_ANYVALUE => {
                const rv = try argType(infos, i, inst.arg0);
                if (rv != .ref) return error.MakeAnyvalueNonRef;
                const bt = try argType(infos, i, inst.arg1);
                if (bt != .any_type) return error.MakeAnyvalueNonAnyType;
            },
            // SET_SLOT: array operand, Size index, constant index in
            // bounds.
            .SET_SLOT => {
                const t = try argType(infos, i, inst.arg0);
                if (t != .array) return error.SetSlotNonArray;
                try checkSizeIndex(io, a, rw, infos, i, inst.arg1);
                if (constIndex(io, a, rw, data, prog, try rel(i, inst.arg1))) |idx| {
                    if (idx >= t.array.len) return error.OutOfRange;
                }
            },
            // SET_FIELD: product operand, Size index, constant index
            // in bounds.
            .SET_FIELD => {
                const t = try argType(infos, i, inst.arg0);
                if (t != .product) return error.SetFieldNonProduct;
                try checkSizeIndex(io, a, rw, infos, i, inst.arg1);
                if (constIndex(io, a, rw, data, prog, try rel(i, inst.arg1))) |idx| {
                    if (idx >= t.product.len) return error.OutOfRange;
                }
            },
            else => {},
        },
        else => {},
    }
}

/// checkMapOperand rejects an effectful operand that crosses a map scope
/// boundary. A value from outside the consumer's scope is re-lowered inside
/// the loop, so its effects would run once per element. Contexts nest, so a
/// non-null operand context that differs from the consumer's is an ancestor;
/// a null context is outside every map.
fn checkMapOperand(infos: []const NodeInfo, i: usize, arg: u32) !void {
    if (infos[i].map == null) return;
    const a = try rel(i, arg);
    const am = infos[a].map;
    if (am == infos[i].map) return;
    // The operand is computed outside the consumer's scope (null context or
    // an enclosing map) and is re-lowered inside the loop.
    if (infos[a].effects.len != 0) return error.MapContextEffect;
}

/// checkSizeIndex verifies that the node referenced by `arg` is a Size:
/// an Array[Bit, 32] whose element type is Bit. An unloadable element
/// descriptor skips the bit check (the array shape still applies).
fn checkSizeIndex(io: std.Io, a: std.mem.Allocator, rw: stores.RW, infos: []const NodeInfo, i: usize, arg: u32) !void {
    const t = try argType(infos, i, arg);
    if (t != .array or t.array.len != 32) return error.IndexNotSize;
    const elem = loadType(io, a, rw, t.array.elem) catch return;
    if (elem != .bit) return error.IndexNotSize;
}

/// Segment is one piece of a type's packed layout: a run of bits with no
/// Refs, a Ref, or a Sum whose cases carry Refs. A Sum with Refs has a
/// runtime-dependent internal layout, so the whole Sum is compared as one
/// atom (by type identity).
const Segment = struct {
    offset: myc.Size,
    kind: union(enum) {
        /// A Ref-free run of `bits` bits.
        bits: myc.Size,
        /// A Ref with the given element type.
        ref: myc.AnyType,
        /// A Sum whose cases contain Refs, compared by identity.
        sum: myc.AnyType,
    },
};

/// checkCast validates a CAST(ty, value) node.
///
/// CAST is a strict, bit-identical retype. The first test is size equality:
/// an instance of the target must be exactly as wide as the value, with no
/// silent widening or narrowing. The target must resolve statically
/// (staticType), and AnyValue/AnyType/AnyLazy targets are rejected outright:
/// those cells are assembled by MAKE_ANYVALUE/MAKE_ANYTYPE, and a cast into
/// one would let a program forge self-describing bytes the MVM cannot verify.
/// A target that contains no Refs must still be processable by the MVM:
/// Opaque and Run only exist behind a Ref.
///
/// Types that contain no Refs are freely repackable at the same width
/// (Array[Bit, 8] <-> Product[u4, u4]). A Ref cannot be retyped, conjured,
/// dropped, or moved: every Ref must land on the same bit offset in both
/// types and its element type must itself be cast-compatible, recursively.
/// The one exception is Opaque: a Ref's element may become Opaque (never the
/// reverse), which is how an AnyValue is inspected as
/// Product[Ref[Opaque], AnyType].
///
/// A Sum whose cases carry Refs has a runtime-dependent layout, so it may
/// only be cast to the identical Sum (TODO: match case layouts).
fn checkCast(io: std.Io, a: std.mem.Allocator, rw: stores.RW, data: ?myc.AnyValue, prog: []const myc.I, infos: []const NodeInfo, i: usize, arg0: u32, arg1: u32) !void {
    const ty = try staticType(io, a, rw, data, prog, infos, try rel(i, arg0));
    const val = try argType(infos, i, arg1);

    // The size test comes first: it is the defining constraint of a cast.
    // An unresolvable target (Opaque or Run outside a Ref, a bad descriptor,
    // a size overflow) is not a castable type.
    const ts = knownSize(io, a, rw, ty) catch |e| switch (e) {
        error.UnknownSize => return error.CastNotConcrete,
        else => return e,
    };
    const vs = try knownSize(io, a, rw, val);
    if (ts != vs) return error.CastSizeMismatch;

    // Cells that must be assembled from their parts, never cast into.
    if (ty == .any_value) return error.CastAnyValue;
    if (ty == .any_type) return error.CastAnyType;
    if (ty == .any_lazy) return error.CastAnyLazy;

    if (!try castsRefCompatible(io, a, rw, val, ty)) return error.CastRefMismatch;
}

/// checkCastDyn validates CAST_DYN: the target must be a concrete type of the
/// same bit width as the value. Unlike checkCast it imposes no ref-layout
/// compatibility and does not reject AnyValue/AnyType/AnyLazy targets: the
/// runtime check is the only gate, and the target's refs are what it
/// verifies. A Ref[Opaque] may therefore be cast to Ref[T].
fn checkCastDyn(io: std.Io, a: std.mem.Allocator, rw: stores.RW, data: ?myc.AnyValue, prog: []const myc.I, infos: []const NodeInfo, i: usize, arg0: u32, arg1: u32) !void {
    const ty = try staticType(io, a, rw, data, prog, infos, try rel(i, arg0));
    const val = try argType(infos, i, arg1);
    const ts = knownSize(io, a, rw, ty) catch |e| switch (e) {
        error.UnknownSize => return error.CastNotConcrete,
        else => return e,
    };
    const vs = try knownSize(io, a, rw, val);
    if (ts != vs) return error.CastSizeMismatch;
}

/// castsRefCompatible reports whether `src` can be cast to `dst` as far as
/// their Refs are concerned. Both types must have the same size; every Ref
/// must sit at the same bit offset in both, and each pair of element types
/// must itself be cast-compatible. The target element may be Opaque for any
/// source element, while an Opaque source element may only stay Opaque: a
/// Ref[Opaque] can never be retyped to a concrete pointee.
///
/// Ref-free runs may be re-partitioned arbitrarily, so only the non-bit
/// segments (Refs and Sum-with-Refs atoms) must line up, offset for offset.
fn castsRefCompatible(io: std.Io, a: std.mem.Allocator, rw: stores.RW, src: myc.DynType, dst: myc.DynType) anyerror!bool {
    return castsRefCompatibleDepth(io, a, rw, src, dst, 0);
}

fn castsRefCompatibleDepth(io: std.Io, a: std.mem.Allocator, rw: stores.RW, src: myc.DynType, dst: myc.DynType, depth: u32) anyerror!bool {
    if (depth > 64) return false;
    const ss = knownSize(io, a, rw, src) catch return false;
    const ds = knownSize(io, a, rw, dst) catch return false;
    if (ss != ds) return false;
    // Anything may be cast to Opaque; nothing may be cast from Opaque.
    if (dst == .opaque_) return true;
    if (src == .opaque_) return false;

    var src_segs: std.ArrayList(Segment) = .empty;
    defer src_segs.deinit(a);
    var dst_segs: std.ArrayList(Segment) = .empty;
    defer dst_segs.deinit(a);
    try collectSegments(io, a, rw, src, 0, &src_segs, null, depth);
    try collectSegments(io, a, rw, dst, 0, &dst_segs, null, depth);

    var i: usize = 0;
    var j: usize = 0;
    while (i < src_segs.items.len and j < dst_segs.items.len) {
        // Ref-free runs are unconstrained: skip them on either side until a
        // non-bit segment (or the end) is reached.
        while (i < src_segs.items.len and src_segs.items[i].kind == .bits) i += 1;
        while (j < dst_segs.items.len and dst_segs.items[j].kind == .bits) j += 1;
        if (i == src_segs.items.len or j == dst_segs.items.len) break;
        const s = src_segs.items[i];
        const d = dst_segs.items[j];
        if (s.offset != d.offset) return false;
        switch (s.kind) {
            .bits => unreachable,
            .ref => |se| switch (d.kind) {
                .ref => |de| if (!try refElemsCompatible(io, a, rw, se, de, depth + 1)) return false,
                else => return false,
            },
            .sum => |sat| switch (d.kind) {
                .sum => |dat| if (sat != dat) return false,
                else => return false,
            },
        }
        i += 1;
        j += 1;
    }
    // A non-bit segment left on either side has no counterpart.
    while (i < src_segs.items.len) : (i += 1) if (src_segs.items[i].kind != .bits) return false;
    while (j < dst_segs.items.len) : (j += 1) if (dst_segs.items[j].kind != .bits) return false;
    return true;
}

/// refElemsCompatible reports whether a Ref's element type can be recast
/// from `src_elem` to `dst_elem`. Equal descriptors always match; a target
/// element of Opaque matches anything (the Opaque exception), and anything
/// else is decided by the recursive cast-compatibility rule.
fn refElemsCompatible(io: std.Io, a: std.mem.Allocator, rw: stores.RW, src_elem: myc.AnyType, dst_elem: myc.AnyType, depth: u32) anyerror!bool {
    if (src_elem == dst_elem) return true;
    const dst_ty = loadType(io, a, rw, dst_elem) catch return false;
    if (dst_ty == .opaque_) return true;
    const src_ty = loadType(io, a, rw, src_elem) catch return false;
    if (src_ty == .opaque_) return false;
    return castsRefCompatibleDepth(io, a, rw, src_ty, dst_ty, depth);
}

/// collectSegments appends the packed layout of `ty` to `out`, at offsets
/// beginning at `off`. Containers are walked through their element layout;
/// a Ref-free subtree becomes one bits run; the self-describing cells
/// contribute their canonical segments (a List is Ref[Run[T]] ++ B32, an
/// AnyValue is Ref[Opaque] ++ AnyType, and so on).
fn collectSegments(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ty: myc.DynType, off: myc.Size, out: *std.ArrayList(Segment), binder: ?myc.AnyType, depth: u32) anyerror!void {
    if (depth > 64) return error.UnknownSize;
    switch (ty) {
        // No Refs: leaf types and the 256-bit host Port token.
        .bit, .type2, .port => try appendBits(io, a, rw, ty, off, out),
        // A bare Opaque or Run has no size, so knownSize already rejected it.
        .opaque_, .run => return error.UnknownSize,
        .ref => |r| try out.append(a, .{ .offset = off, .kind = .{ .ref = r.elem } }),
        .array => |x| {
            const e = try loadTypeCtx(io, a, rw, x.elem, binder);
            const es = try knownSize(io, a, rw, e);
            var k: myc.Size = 0;
            while (k < x.len) : (k += 1) {
                try collectSegments(io, a, rw, e, off + k * es, out, binder, depth + 1);
            }
        },
        .product => |fields| {
            var cur = off;
            for (fields) |f| {
                const ft = try loadTypeCtx(io, a, rw, f, binder);
                try collectSegments(io, a, rw, ft, cur, out, binder, depth + 1);
                cur += try knownSize(io, a, rw, ft);
            }
        },
        .distinct => |d| try collectSegments(io, a, rw, try loadTypeCtx(io, a, rw, d.base, binder), off, out, binder, depth + 1),
        .tree => |t| {
            try collectSegments(io, a, rw, try loadTypeCtx(io, a, rw, t.node, null), off, out, null, depth + 1);
        },
        .sum => |cases| {
            var has_refs = false;
            for (cases) |c| {
                const ct = try loadTypeCtx(io, a, rw, c, binder);
                if (try ct.containsRefs(io, a, rw.ro())) {
                    has_refs = true;
                    break;
                }
            }
            if (has_refs) {
                try out.append(a, .{ .offset = off, .kind = .{ .sum = try anyTypeOf(io, rw, ty) } });
            } else {
                try appendBits(io, a, rw, ty, off, out);
            }
        },
        // A List value is Ref[Run[T]] followed by its B32 length.
        .list => |l| {
            try out.append(a, .{
                .offset = off,
                .kind = .{ .ref = try anyTypeOf(io, rw, .{ .run = .{ .elem = l.elem } }) },
            });
            try out.append(a, .{ .offset = off + myc.REF_BITS, .kind = .{ .bits = myc.SIZE_BITS } });
        },
        // Proc/Lazy/AnyProg carry an opaque Ref to their program blob plus a
        // 32-bit header; AnyType carries an opaque Ref to the descriptor plus
        // its Type2 code.
        .lazy, .proc, .any_prog, .any_type => {
            try out.append(a, .{
                .offset = off,
                .kind = .{ .ref = try anyTypeOf(io, rw, .{ .opaque_ = .{} }) },
            });
            try out.append(a, .{ .offset = off + myc.REF_BITS, .kind = .{ .bits = myc.SIZE_BITS } });
        },
        // AnyValue is Ref[Opaque] ++ AnyType: the value's Ref and the
        // descriptor's Ref.
        .any_value => {
            const opaque_at = try anyTypeOf(io, rw, .{ .opaque_ = .{} });
            try out.append(a, .{ .offset = off, .kind = .{ .ref = opaque_at } });
            try out.append(a, .{ .offset = off + myc.REF_BITS, .kind = .{ .ref = opaque_at } });
            try out.append(a, .{ .offset = off + myc.REF_BITS + myc.REF_BITS, .kind = .{ .bits = myc.SIZE_BITS } });
        },
        // AnyLazy is AnyProg ++ AnyType: the program's Ref and the
        // descriptor's Ref.
        .any_lazy => {
            const opaque_at = try anyTypeOf(io, rw, .{ .opaque_ = .{} });
            try out.append(a, .{ .offset = off, .kind = .{ .ref = opaque_at } });
            try out.append(a, .{ .offset = off + myc.ANY_PROG_BITS, .kind = .{ .ref = opaque_at } });
            try out.append(a, .{ .offset = off + myc.ANY_PROG_BITS + myc.REF_BITS, .kind = .{ .bits = myc.SIZE_BITS } });
        },
    }
}

/// appendBits records `ty` as one Ref-free bit run, merging into the previous
/// run when adjacent so arrays of ref-free elements stay compact.
fn appendBits(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ty: myc.DynType, off: myc.Size, out: *std.ArrayList(Segment)) anyerror!void {
    const n = try knownSize(io, a, rw, ty);
    if (out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (last.kind == .bits and last.offset + last.kind.bits == off) {
            last.kind.bits += n;
            return;
        }
    }
    try out.append(a, .{ .offset = off, .kind = .{ .bits = n } });
}

/// hasComplement reports whether some cond in `xs` is complemented by a
/// cond over the same node with flipped polarity in `ys`.
fn hasComplement(xs: []const Cond, ys: []const Cond) bool {
    for (xs) |c| {
        const not_c: Cond = .{ .gate = c.gate, .negated = !c.negated };
        if (containsCond(ys, not_c)) return true;
    }
    return false;
}

/// tagBits returns the number of tag bits needed to distinguish `n` sum
/// cases: 0 for a single case, else ceil(log2(n)). Mirrors dyn.zig.
fn tagBits(n: usize) myc.Size {
    if (n <= 1) return 0;
    var bits: myc.Size = 1;
    while ((@as(usize, 1) << @intCast(bits)) < n) bits += 1;
    return bits;
}

/// knownSize returns the bit width of an instance of `ty`. A valid mycelium
/// program only contains types with a known size, so every type must resolve:
/// an opaque component, an absent descriptor (cid 0), a descriptor that fails
/// to load, or a size that overflows are all errors rather than an "unknown
/// size".
pub fn knownSize(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ty: myc.DynType) !myc.Size {
    return knownSizeCtx(io, a, rw, ty, null, 0);
}

fn knownSizeCtx(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ty: myc.DynType, binder: ?myc.AnyType, depth: u32) !myc.Size {
    if (depth > 64) return error.UnknownSize;
    return switch (ty) {
        .opaque_ => error.UnknownSize,
        // Runs have no statically known size; they only exist behind a Ref.
        .run => error.UnknownSize,
        .type2 => |t2| t2.sizeOf(),
        .bit => 1,
        .ref => myc.REF_BITS,
        .list => myc.LIST_BITS,
        .lazy => myc.LAZY_BITS,
        .proc => myc.PROC_BITS,
        .port => myc.PORT_BITS,
        .any_prog => myc.ANY_PROG_BITS,
        .any_type => myc.ANY_TYPE_BITS,
        .any_value => myc.ANY_VALUE_BITS,
        .any_lazy => myc.ANY_LAZY_BITS,
        .array => |x| blk: {
            const elem = try loadTypeCtx(io, a, rw, x.elem, binder);
            const es = try knownSizeCtx(io, a, rw, elem, binder, depth + 1);
            break :blk std.math.mul(myc.Size, es, x.len) catch return error.UnknownSize;
        },
        .sum => |elems| blk: {
            var max_bits: myc.Size = 0;
            for (elems) |e| {
                const e_ty = try loadTypeCtx(io, a, rw, e, binder);
                max_bits = @max(max_bits, try knownSizeCtx(io, a, rw, e_ty, binder, depth + 1));
            }
            break :blk std.math.add(myc.Size, max_bits, tagBits(elems.len)) catch return error.UnknownSize;
        },
        .product => |elems| blk: {
            var total: myc.Size = 0;
            for (elems) |e| {
                const e_ty = try loadTypeCtx(io, a, rw, e, binder);
                const s = try knownSizeCtx(io, a, rw, e_ty, binder, depth + 1);
                total = std.math.add(myc.Size, total, s) catch return error.UnknownSize;
            }
            break :blk total;
        },
        .tree => |t| blk: {
            const root = try myc.DynType.treeRoot(io, t);
            const base = try loadTypeCtx(io, a, rw, t.node, root);
            break :blk try knownSizeCtx(io, a, rw, base, root, depth + 1);
        },
        .distinct => |d| blk: {
            const base = try loadTypeCtx(io, a, rw, d.base, binder);
            break :blk try knownSizeCtx(io, a, rw, base, binder, depth + 1);
        },
    };
}

/// analyzeType computes the static type of the node at index `i` in
/// `nodes`. Argument types are resolved through `infos`, which must
/// already hold entries for every node the instruction references
/// (arguments always reference earlier nodes).
fn analyzeType(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ctx: ProgCtx, maybe_data: ?myc.AnyValue, infos: []const NodeInfo, nodes: []const myc.I, i: u32) !myc.DynType {
    const ix = nodes[i];
    const ty: myc.DynType = switch (ix) {
        .i0 => |inst| switch (inst.class) {
            .SPECIAL => switch (inst.payload.special) {
                .ZERO, .ONE => myc.DynType{ .bit = .{} },
                // ROOT evaluates to the Type2 descriptor of Type2.
                .ROOT => myc.DynType{ .type2 = myc.Type2._Type2 },
                // SIZE_TYPE evaluates to the Array[Bit, 32] descriptor.
                .SIZE_TYPE => myc.DynType{ .array = .{ .elem = try bitElem(io, rw), .len = 32 } },
                // DATA evaluates to the program data; its type is the
                // descriptor carried by the data AnyValue.
                // If the program carries no data, then evaluate to the Empty type.
                .DATA => if (maybe_data) |data| try loadType(io, a, rw, data._type) else .{ .sum = &.{} },
                // INPUT is the input to the procedure; it is invalid in
                // a lazy context, which has no input.
                .INPUT => switch (ctx) {
                    .proc => |p| try loadType(io, a, rw, p.in),
                    .lazy => return error.InputInLazyContext,
                },
                // SELF evaluates to the current Proc or Lazy itself.
                .SELF => switch (ctx) {
                    .proc => |p| myc.DynType{ .proc = p },
                    .lazy => |l| myc.DynType{ .lazy = l },
                },
                _ => return error.InvalidI0Special,
            },
            .BITARRAY_LITERAL => myc.DynType{ .array = .{ .elem = try bitElem(io, rw), .len = myc.bitArrayLen(inst.payload.bitarray) } },
            .SIZE_LITERAL => myc.DynType{ .array = .{ .elem = try bitElem(io, rw), .len = 32 } },
            .BUNDLE => return error.BundleUnsupported,
        },
        .i1 => |inst| switch (inst.op) {
            .IDENTITY => try argType(infos, i, inst.arg0),
            .EVAL => blk: {
                const t = try argType(infos, i, inst.arg0);
                if (t != .lazy) return error.EvalNonLazy;
                break :blk try loadType(io, a, rw, t.lazy.out);
            },
            .POST => blk: {
                const t = try argType(infos, i, inst.arg0);
                break :blk myc.DynType{ .ref = .{ .elem = try anyTypeOf(io, rw, t) } };
            },
            // POST_RUN(x: Array[T, n]) => Ref[Run[T]].
            .POST_RUN => blk: {
                const t = try argType(infos, i, inst.arg0);
                if (t != .array) return error.PostRunNonArray;
                const run = try anyTypeOf(io, rw, .{ .run = .{ .elem = t.array.elem } });
                break :blk myc.DynType{ .ref = .{ .elem = run } };
            },
            .LOAD => blk: {
                const t = try argType(infos, i, inst.arg0);
                if (t != .ref) return error.LoadFromNonRef;
                break :blk try loadType(io, a, rw, t.ref.elem);
            },
            .LIST_CONCAT => blk: {
                const t = try argType(infos, i, inst.arg0);
                const elem = try loadType(io, a, rw, t.array.elem);
                break :blk elem;
            },
            .PANIC => myc.DynType{ .sum = &[_]myc.AnyType{} },
            // WHICH evaluates to the active case index of a Sum as a B32.
            .WHICH => blk: {
                var binder: ?myc.AnyType = null;
                const t = try unwrapTreeShape(io, a, rw, try argType(infos, i, inst.arg0), &binder);
                if (t != .sum) return error.WhichNonSum;
                break :blk myc.DynType{ .array = .{ .elem = try bitElem(io, rw), .len = 32 } };
            },
            // MAP_ENTER(arr: Array[T, n]) => T: the scope's element type.
            .MAP_ENTER => blk: {
                const t = try argType(infos, i, inst.arg0);
                if (t != .array) return error.MapNonArray;
                break :blk try loadType(io, a, rw, t.array.elem);
            },
            // MAP_EXIT(x: U) => Array[U, n], where T and n come from the
            // MAP_ENTER whose scope `x` is computed in.
            .MAP_EXIT => blk: {
                const x_abs = try rel(i, inst.arg0);
                const u_ty = try argType(infos, i, inst.arg0);
                const enter = infos[x_abs].map orelse return error.MapExitWithoutEnter;
                const enter_ix = switch (nodes[enter]) {
                    .i1 => |e| e,
                    else => return error.MapExitWithoutEnter,
                };
                if (enter_ix.op != .MAP_ENTER) return error.MapExitWithoutEnter;
                const arr_abs = try rel(enter, enter_ix.arg0);
                const n = switch (infos[arr_abs].type_) {
                    .array => |arr| arr.len,
                    else => return error.MapNonArray,
                };
                break :blk myc.DynType{ .array = .{ .elem = try anyTypeOf(io, rw, u_ty), .len = n } };
            },
        },
        .i2 => |inst| switch (inst.op) {
            // CAST's result type is arg0's statically-resolved type descriptor.
            .CAST => try staticType(io, a, rw, maybe_data, nodes, infos, try rel(i, inst.arg0)),
            // CAST_DYN's result type is likewise arg0's descriptor; only the
            // runtime ref check differs.
            .CAST_DYN => try staticType(io, a, rw, maybe_data, nodes, infos, try rel(i, inst.arg0)),
            .EQ => myc.DynType{ .bit = .{} },
            .MUX => blk: {
                const t = try argType(infos, i, inst.arg0);
                if (t != .array) return error.MuxNonArray;
                break :blk try loadType(io, a, rw, t.array.elem);
            },
            .CONCAT => blk: {
                const ta = try argType(infos, i, inst.arg0);
                const tb = try argType(infos, i, inst.arg1);
                if (ta == .array and tb == .array and ta.array.elem == tb.array.elem) {
                    break :blk myc.DynType{ .array = .{ .elem = ta.array.elem, .len = ta.array.len + tb.array.len } };
                }
                if (ta == .product and tb == .product) {
                    // The result type is the CONCAT of the ProductTypes:
                    // the fields concatenate. (A nested Product[Unit, Unit]
                    // needs CAST(Product[Unit], u) units first.)
                    const fields = try a.alloc(myc.AnyType, ta.product.len + tb.product.len);
                    var off: usize = 0;
                    for (ta.product) |f| {
                        fields[off] = f;
                        off += 1;
                    }
                    for (tb.product) |f| {
                        fields[off] = f;
                        off += 1;
                    }
                    break :blk myc.DynType{ .product = fields };
                }
                return error.ConcatNonProductSum;
            },
            .SLOT => blk: {
                var binder: ?myc.AnyType = null;
                const t = try unwrapTreeShape(io, a, rw, try argType(infos, i, inst.arg0), &binder);
                if (t != .array) return error.SlotNonArray;
                break :blk try loadTypeCtx(io, a, rw, t.array.elem, binder);
            },
            .FIELD => blk: {
                var binder: ?myc.AnyType = null;
                const t = try unwrapTreeShape(io, a, rw, try argType(infos, i, inst.arg0), &binder);
                const fields: []align(1) const myc.AnyType = switch (t) {
                    .product => |fs| fs,
                    .sum => |cs| cs,
                    else => return error.FieldNonProductSum,
                };
                const idx = constIndex(io, a, rw, maybe_data, nodes, try rel(i, inst.arg1)) orelse return error.IndexNotConstant;
                if (idx >= fields.len) return error.OutOfRange;
                break :blk try loadTypeCtx(io, a, rw, fields[@intCast(idx)], binder);
            },
            .APPLY => blk: {
                const pt = try argType(infos, i, inst.arg0);
                _ = try argType(infos, i, inst.arg1);
                if (pt != .proc) return error.ApplyNonProc;
                break :blk try loadType(io, a, rw, pt.proc.out);
            },
            // BRACE_APPLY(proc, input) => Sum[Out, AnyValue]: case 0 is the
            // callee's result, case 1 the panic payload.
            .BRACE_APPLY => blk: {
                const pt = try argType(infos, i, inst.arg0);
                _ = try argType(infos, i, inst.arg1);
                if (pt != .proc) return error.ApplyNonProc;
                const out = try loadType(io, a, rw, pt.proc.out);
                const fields = try a.allocWithOptions(myc.AnyType, 2, std.mem.Alignment.@"1", null);
                fields[0] = try anyTypeOf(io, rw, out);
                fields[1] = try anyTypeOf(io, rw, .{ .any_value = .{} });
                break :blk myc.DynType{ .sum = fields };
            },
            // ask(port, x) is apply for ports: the sent value's type is the
            // port's motor, the response's type is its sensor.
            .ASK => blk: {
                const pt = try argType(infos, i, inst.arg0);
                _ = try argType(infos, i, inst.arg1);
                if (pt != .port) return error.AskNonPort;
                break :blk try loadType(io, a, rw, pt.port.sensor);
            },
            // UNWRAP (static R: Type, x: AnyValue | AnyType) => R. For an
            // AnyValue the output type is exactly the type arg0 denotes (the
            // value type T), the same rule as CAST. For an AnyType the output
            // is the boxed AnyType again (arg0 denotes desc(T) and names the
            // descriptor to check), so `#unwrap T (#anyType T)` round-trips.
            .UNWRAP => blk: {
                const xt = try argType(infos, i, inst.arg1);
                if (xt == .any_type) break :blk myc.DynType{ .any_type = .{} };
                break :blk try staticType(io, a, rw, maybe_data, nodes, infos, try rel(i, inst.arg0));
            },
            // MAKE_ANYTYPE assembles an AnyType cell.
            .MAKE_ANYTYPE => myc.DynType{ .any_type = .{} },
            .DO => blk: {
                _ = try argType(infos, i, inst.arg0);
                break :blk try argType(infos, i, inst.arg1);
            },
            .COND, .COND_NOT => try argType(infos, i, inst.arg1),
            .LIST_APPEND => try argType(infos, i, inst.arg0),
            .LIST_SLOT => blk: {
                var binder: ?myc.AnyType = null;
                const t = try unwrapTreeShape(io, a, rw, try argType(infos, i, inst.arg0), &binder);
                if (t != .list) return error.SlotNonList;
                break :blk try loadTypeCtx(io, a, rw, t.list.elem, binder);
            },
            .UNITE => blk: {
                const ta = try argType(infos, i, inst.arg0);
                const tb = try argType(infos, i, inst.arg1);
                // A bottom operand (a `#panic` arm) conforms to the other
                // operand's type; the result is that type. At runtime the
                // bottom arm never produces a value.
                if (isBottomType(ta)) break :blk tb;
                if (isBottomType(tb)) break :blk ta;
                if (!ta.eql(tb)) return error.UniteMismatch;
                break :blk ta;
            },
        },
        .i3 => |inst| switch (inst.op) {
            // MAKE_ANYVALUE assembles an AnyValue cell.
            .MAKE_ANYVALUE => myc.DynType{ .any_value = .{} },
            .PROC => blk: {
                const in_ty = try staticType(io, a, rw, maybe_data, nodes, infos, try rel(i, inst.arg0));
                const out_ty = try staticType(io, a, rw, maybe_data, nodes, infos, try rel(i, inst.arg1));
                _ = try argType(infos, i, inst.arg2);
                break :blk myc.DynType{ .proc = .{
                    .in = try anyTypeOf(io, rw, in_ty),
                    .out = try anyTypeOf(io, rw, out_ty),
                } };
            },
            .SECTION => blk: {
                const t = try argType(infos, i, inst.arg0);
                if (t != .array) return error.SectionNonArray;
                const beg = constIndex(io, a, rw, maybe_data, nodes, try rel(i, inst.arg1)) orelse return error.SectionNotConstant;
                const end = constIndex(io, a, rw, maybe_data, nodes, try rel(i, inst.arg2)) orelse return error.SectionNotConstant;
                if (beg > end or end > t.array.len) return error.OutOfRange;
                break :blk myc.DynType{ .array = .{ .elem = t.array.elem, .len = end - beg } };
            },
            .LIST_SECTION => blk: {
                const t = try argType(infos, i, inst.arg0);
                if (t != .list) return error.SectionNonList;
                const beg = constIndex(io, a, rw, maybe_data, nodes, try rel(i, inst.arg1)) orelse return error.SectionNotConstant;
                const end = constIndex(io, a, rw, maybe_data, nodes, try rel(i, inst.arg2)) orelse return error.SectionNotConstant;
                if (beg > end) return error.OutOfRange;
                break :blk myc.DynType{ .array = .{ .elem = t.list.elem, .len = end - beg } };
            },
            .SET_SLOT, .SET_FIELD => try argType(infos, i, inst.arg0),
            // MAKE_SUM's result type is the Sum described by the type operand.
            .MAKE_SUM => try staticType(io, a, rw, maybe_data, nodes, infos, try rel(i, inst.arg0)),
            .ARRAY_SLICE => blk: {
                const t = try argType(infos, i, inst.arg0);
                if (t != .array) return error.SliceNonArray;
                break :blk myc.DynType{ .list = .{ .elem = t.array.elem } };
            },
            .LIST_SLICE => blk: {
                const t = try argType(infos, i, inst.arg0);
                if (t != .list) return error.SliceNonList;
                break :blk t;
            },
        },
    };
    return ty;
}

/// analyzeCond computes the cond list of the node at index `i` in
/// `nodes`. Most instructions inherit the union of their inputs' conds.
/// The significant cases are:
///  - COND: the result exists only where the gate evaluates to 1.
///  - COND_NOT: the result exists only where the gate evaluates to 0.
///  - UNITE: conditions are removed; exactly one of the inputs is
///    defined, so the result itself is unconditional.
/// The returned list is sorted by node and deduplicated.
fn analyzeCond(a: std.mem.Allocator, infos: []const NodeInfo, nodes: []const myc.I, i: u32) ![]const Cond {
    const ix = nodes[i];
    return switch (ix) {
        // i0 specials and literals are unconditionally defined.
        .i0 => &[_]Cond{},
        .i1 => |inst| try argConds(infos, i, inst.arg0),
        .i2 => |inst| switch (inst.op) {
            // cond(gate, x) is defined only where gate is Bit(1);
            // condNot(gate, x) only where gate is Bit(0).
            .COND => blk: {
                const gate: Cond = .{ .gate = @intCast(try rel(i, inst.arg0)), .negated = false };
                break :blk try mergeConds(a, &[_][]const Cond{
                    try argConds(infos, i, inst.arg0),
                    try argConds(infos, i, inst.arg1),
                }, gate);
            },
            .COND_NOT => blk: {
                const gate: Cond = .{ .gate = @intCast(try rel(i, inst.arg0)), .negated = true };
                break :blk try mergeConds(a, &[_][]const Cond{
                    try argConds(infos, i, inst.arg0),
                    try argConds(infos, i, inst.arg1),
                }, gate);
            },
            // unite(a, b): exactly one of a, b is defined, so cond pairs
            // that cancel cancel out; only the residual conditions apply.
            .UNITE => try uniteConds(a, try argConds(infos, i, inst.arg0), try argConds(infos, i, inst.arg1)),
            else => try mergeConds(a, &[_][]const Cond{
                try argConds(infos, i, inst.arg0),
                try argConds(infos, i, inst.arg1),
            }, null),
        },
        .i3 => |inst| try mergeConds(a, &[_][]const Cond{
            try argConds(infos, i, inst.arg0),
            try argConds(infos, i, inst.arg1),
            try argConds(infos, i, inst.arg2),
        }, null),
    };
}

/// analyzeKnownAt computes whether the node at index `i` is constant or
/// calltime or after_io. The general rule is that a node is constant if all of its
/// inputs are constant. The exceptions:
///  - INPUT: the procedure's input is only known at calltime.
///  - ASK: the port's response is only known at after_io.
fn analyzeKnownAt(infos: []const NodeInfo, nodes: []const myc.I, i: u32) KnownAt {
    const ix = nodes[i];
    // INPUT forces runtime: it is the procedure's dynamic input.
    if (ix == .i0 and ix.i0.class == .SPECIAL and ix.i0.payload.special == .INPUT) return .calltime;
    // ASK forces io: the host's response is only known after IO.
    if (ix == .i2 and ix.i2.op == .ASK) return .after_io;
    // TODO: we should be able to scan the input, and data section for Ports or AnyValues(which could contain Ports)
    // if there is no way to get a port in then, fallthrough to the rules below.
    // if there could be Port, then it is always after_io.
    if (ix == .i2 and (ix.i2.op == .APPLY or ix.i2.op == .BRACE_APPLY)) return .after_io;
    // General rule: constant iff all inputs are constant.
    return switch (ix) {
        // i0 specials and literals are compile-time known.
        .i0 => .constant,
        .i1 => |inst| argKnownAt(infos, i, inst.arg0),
        .i2 => |inst| blk: {
            const a = argKnownAt(infos, i, inst.arg0);
            const b = argKnownAt(infos, i, inst.arg1);
            break :blk KnownAt.join2(a, b);
        },
        .i3 => |inst| blk: {
            const a = argKnownAt(infos, i, inst.arg0);
            const b = argKnownAt(infos, i, inst.arg1);
            const c = argKnownAt(infos, i, inst.arg2);
            break :blk KnownAt.join3(a, b, c);
        },
    };
}

/// analyzeEffects computes the node indexes of every ASK upstream of the
/// node at index `i` (including itself). The general rule is that a
/// node's effects are the union of its inputs' effects; the only
/// significant case is ASK, which adds its own index. The returned list
/// is sorted by node index and deduplicated.
fn analyzeEffects(a: std.mem.Allocator, infos: []const NodeInfo, nodes: []const myc.I, i: u32) ![]const u32 {
    const ix = nodes[i];
    // ASK performs the port operation itself.
    if (ix == .i2 and ix.i2.op == .ASK) {
        return mergeEffects(a, &[_][]const u32{
            try argEffects(infos, i, ix.i2.arg0),
            try argEffects(infos, i, ix.i2.arg1),
        }, @intCast(i));
    }
    return switch (ix) {
        // i0 specials and literals have no upstream effects.
        .i0 => &[_]u32{},
        .i1 => |inst| try argEffects(infos, i, inst.arg0),
        .i2 => |inst| try mergeEffects(a, &[_][]const u32{
            try argEffects(infos, i, inst.arg0),
            try argEffects(infos, i, inst.arg1),
        }, null),
        .i3 => |inst| try mergeEffects(a, &[_][]const u32{
            try argEffects(infos, i, inst.arg0),
            try argEffects(infos, i, inst.arg1),
            try argEffects(infos, i, inst.arg2),
        }, null),
    };
}

/// rel resolves a relative node reference to an absolute node index.
fn rel(i: usize, arg: u32) !usize {
    if (arg >= i) return error.InvalidNodeReference;
    return i - 1 - arg;
}

/// argType returns the analyzed type of the node referenced by `arg`
/// relative to the instruction at index `i`.
fn argType(infos: []const NodeInfo, i: usize, arg: u32) !myc.DynType {
    return infos[try rel(i, arg)].type_;
}

/// argConds returns the analyzed conds of the node referenced by `arg`
/// relative to the instruction at index `i`.
fn argConds(infos: []const NodeInfo, i: usize, arg: u32) ![]const Cond {
    return infos[try rel(i, arg)].conds;
}

/// argKnownAt returns the analyzed known-at of the node referenced by
/// `arg` relative to the instruction at index `i`.
fn argKnownAt(infos: []const NodeInfo, i: usize, arg: u32) KnownAt {
    return infos[i - 1 - arg].known_at;
}

/// argEffects returns the analyzed effects of the node referenced by
/// `arg` relative to the instruction at index `i`.
fn argEffects(infos: []const NodeInfo, i: usize, arg: u32) ![]const u32 {
    return infos[try rel(i, arg)].effects;
}

/// mergeEffects returns the sorted, deduplicated union of `lists` and
/// the fresh index `extra`. Mirroring mergeConds, when one of `lists`
/// already contains every index of the union, its slice is returned
/// as-is (shared with the input node) and nothing is allocated. `extra`
/// is a stack temporary, so it is merged in but never returned as a
/// result slice.
fn mergeEffects(a: std.mem.Allocator, lists: []const []const u32, extra: ?u32) ![]const u32 {
    // Fast path: find a persistent operand list that already covers
    // everything and reuse it without allocating.
    outer: for (lists) |candidate| {
        for (lists) |l| {
            for (l) |v| {
                if (!containsEffect(candidate, v)) continue :outer;
            }
        }
        if (extra) |v| {
            if (!containsEffect(candidate, v)) continue :outer;
        }
        return candidate;
    }
    var count: usize = if (extra != null) 1 else 0;
    for (lists) |l| count += l.len;
    if (count == 0) return &[_]u32{};
    const out = try a.alloc(u32, count);
    var n: usize = 0;
    for (lists) |l| {
        @memcpy(out[n..][0..l.len], l);
        n += l.len;
    }
    if (extra) |v| {
        out[n] = v;
        n += 1;
    }
    std.mem.sort(u32, out[0..n], {}, std.sort.asc(u32));
    var m: usize = 1;
    for (out[1..n]) |v| {
        if (out[m - 1] == v) continue;
        out[m] = v;
        m += 1;
    }
    return out[0..m];
}

/// containsEffect binary-searches a sorted, deduplicated u32 list.
fn containsEffect(sorted: []const u32, v: u32) bool {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid] == v) return true;
        if (sorted[mid] < v) lo = mid + 1 else hi = mid;
    }
    return false;
}

/// uniteConds computes the conditions of `unite(a, b)`: exactly one of
/// the two is defined, so a condition pair (c, !c) that gates the two
/// sides cancels. Every cond common to both lists (same node, same
/// polarity) still applies to both inputs and is kept; a cond present
/// only in `xs` (its negation gates `ys`) is dropped. The result is the
/// intersection of the two lists, sorted and deduplicated.
fn uniteConds(a: std.mem.Allocator, xs: []const Cond, ys: []const Cond) ![]const Cond {
    const count: usize = @min(xs.len, ys.len);
    if (count == 0) return &[_]Cond{};
    const out = try a.alloc(Cond, count);
    var n: usize = 0;
    // Both lists are sorted; a merge-walk collects the intersection.
    var ix: usize = 0;
    var iy: usize = 0;
    while (ix < xs.len and iy < ys.len) {
        const cx = xs[ix];
        const cy = ys[iy];
        const vx: u32 = @bitCast(cx);
        const vy: u32 = @bitCast(cy);
        if (vx < vy) {
            ix += 1;
        } else if (vy < vx) {
            iy += 1;
        } else {
            out[n] = cx;
            n += 1;
            ix += 1;
            iy += 1;
        }
    }
    if (n == 0) return &[_]Cond{};
    return out[0..n];
}

/// mergeConds returns the sorted, deduplicated union of `lists` and the
/// fresh cond `extra`. When one of `lists` already contains every cond of
/// the union, its slice is returned as-is (shared with the input node) and
/// nothing is allocated. `extra` is a stack temporary, so it is merged in
/// but never returned as a result slice.
fn mergeConds(a: std.mem.Allocator, lists: []const []const Cond, extra: ?Cond) ![]const Cond {
    // Fast path: find a persistent operand list that already covers
    // everything and reuse it without allocating.
    outer: for (lists) |candidate| {
        for (lists) |l| {
            for (l) |c| {
                if (!containsCond(candidate, c)) continue :outer;
            }
        }
        if (extra) |c| {
            if (!containsCond(candidate, c)) continue :outer;
        }
        return candidate;
    }
    var count: usize = if (extra != null) 1 else 0;
    for (lists) |l| count += l.len;
    if (count == 0) return &[_]Cond{};
    const out = try a.alloc(Cond, count);
    var n: usize = 0;
    for (lists) |l| {
        @memcpy(out[n..][0..l.len], l);
        n += l.len;
    }
    if (extra) |c| {
        out[n] = c;
        n += 1;
    }
    std.mem.sort(Cond, out[0..n], {}, condLess);
    var m: usize = 1;
    for (out[1..n]) |c| {
        if (@as(u32, @bitCast(out[m - 1])) == @as(u32, @bitCast(c))) continue;
        out[m] = c;
        m += 1;
    }
    return out[0..m];
}

/// containsCond binary-searches a sorted, deduplicated cond list.
fn containsCond(sorted: []const Cond, c: Cond) bool {
    const key: u32 = @bitCast(c);
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const v: u32 = @bitCast(sorted[mid]);
        if (v == key) return true;
        if (v < key) lo = mid + 1 else hi = mid;
    }
    return false;
}

/// condLess orders conds by node index, then by negated, so duplicates
/// are adjacent and lists are canonically sorted.
fn condLess(_: void, x: Cond, y: Cond) bool {
    return @as(u32, @bitCast(x)) < @as(u32, @bitCast(y));
}

/// anyTypeOf derives the AnyType descriptor of an already-analyzed type,
/// posting its payload to `rw` so the descriptor stays readable.
fn anyTypeOf(io: std.Io, rw: stores.RW, dt: myc.DynType) !myc.AnyType {
    return myc.AnyType.initDyn(io, rw.wo(), dt);
}

/// bitElem returns the AnyType descriptor of Bit.
fn bitElem(io: std.Io, rw: stores.RW) !myc.AnyType {
    return anyTypeOf(io, rw, .{ .bit = .{} });
}

/// loadType loads the DynType named by a descriptor. The returned type
/// borrows from an arena seeded by `a` that is intentionally never
/// deinitialized, so it stays valid for the caller's analysis lifetime.
fn loadType(io: std.Io, a: std.mem.Allocator, rw: stores.RW, at: myc.AnyType) !myc.DynType {
    return loadTypeCtx(io, a, rw, at, null);
}

fn loadTypeCtx(io: std.Io, a: std.mem.Allocator, rw: stores.RW, at: myc.AnyType, binder: ?myc.AnyType) !myc.DynType {
    const mt = try myc.ManagedType.initCtx(io, a, rw.ro(), at, binder);
    return mt.x;
}

/// unwrapTreeShape unfolds a Tree type one level for container operations,
/// returning the node type and the binder that nested Self references resolve
/// against.
fn unwrapTreeShape(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ty: myc.DynType, binder_out: *?myc.AnyType) !myc.DynType {
    binder_out.* = null;
    var cur = ty;
    while (true) {
        if (cur == .tree) {
            const root = try myc.DynType.treeRoot(io, cur.tree);
            binder_out.* = root;
            cur = try loadTypeCtx(io, a, rw, cur.tree.node, root);
            continue;
        }
        if (cur == .distinct) {
            cur = try loadTypeCtx(io, a, rw, cur.distinct.base, binder_out.*);
            continue;
        }
        return cur;
    }
}

/// StaticIndex is a statically-known constant index: its numeric value and
/// the number of bits it occupies.
const StaticIndex = struct {
    value: u32,
    bits: u8,
};

/// constIndex returns the integer value of a node that is a static constant
/// index, or null when it is not: a single I0 literal (BITARRAY_LITERAL,
/// SIZE_LITERAL, ZERO/ONE), the DATA constant (its value bytes read as a
/// u32), or the least-significant-first CONCAT chain of 4-bit literals that
/// Builder.indexConst emits, following IDENTITY aliases.
pub fn constIndex(io: std.Io, a: std.mem.Allocator, rw: stores.RW, data: ?myc.AnyValue, prog: []const myc.I, abs: usize) ?u32 {
    const idx = constIndexBits(io, a, rw, data, prog, abs) orelse return null;
    return idx.value;
}

/// readDataBlob reads the whole program data value into a fresh buffer. The
/// data blob's size comes from its declared type; stores.RO.get reports
/// ShortBuffer for a partial read, so callers that only want a prefix must
/// still ask for the whole value.
fn readDataBlob(io: std.Io, a: std.mem.Allocator, rw: stores.RW, data: myc.AnyValue) ?[]u8 {
    var mt = myc.ManagedType.init(io, a, rw.ro(), data._type) catch return null;
    defer mt.deinit();
    const bits = mt.x.sizeOf(io, a, rw.ro()) catch return null;
    const nbytes: usize = @intCast((@as(u64, bits) + 7) / 8);
    const buf = a.alloc(u8, nbytes) catch return null;
    @memset(buf, 0);
    _ = rw.ro().get(io, data.ref.cid, buf) catch {
        a.free(buf);
        return null;
    };
    return buf;
}

fn constIndexBits(io: std.Io, a: std.mem.Allocator, rw: stores.RW, maybe_data: ?myc.AnyValue, prog: []const myc.I, abs: usize) ?StaticIndex {
    const ix = prog[abs];
    return switch (ix) {
        .i0 => |inst| switch (inst.class) {
            .SPECIAL => switch (inst.payload.special) {
                .ZERO => .{ .value = 0, .bits = 1 },
                .ONE => .{ .value = 1, .bits = 1 },
                // The program data's value bytes read as the u32 constant
                // at bit 0 (mirroring mvm's own static-index folding).
                .DATA => blk: {
                    const data = maybe_data orelse break :blk null;
                    const buf = readDataBlob(io, a, rw, data) orelse break :blk null;
                    defer a.free(buf);
                    if (buf.len < 4) break :blk null;
                    break :blk .{ .value = std.mem.readInt(u32, buf[0..4], .little), .bits = 32 };
                },
                else => null,
            },
            .BITARRAY_LITERAL => .{
                .value = myc.bitArrayData(inst.payload.bitarray),
                .bits = myc.bitArrayLen(inst.payload.bitarray),
            },
            .SIZE_LITERAL => .{ .value = inst.payload.size_literal, .bits = 32 },
            .BUNDLE => null,
        },
        .i1 => |inst| switch (inst.op) {
            .IDENTITY => constIndexBits(io, a, rw, maybe_data, prog, abs - 1 - inst.arg0),
            else => null,
        },
        .i2 => |inst| switch (inst.op) {
            .CONCAT => blk: {
                const lo = constIndexBits(io, a, rw, maybe_data, prog, abs - 1 - inst.arg0) orelse break :blk null;
                const hi = constIndexBits(io, a, rw, maybe_data, prog, abs - 1 - inst.arg1) orelse break :blk null;
                if (lo.bits + hi.bits > 32) break :blk null;
                break :blk .{
                    .value = lo.value | (hi.value << @intCast(lo.bits)),
                    .bits = lo.bits + hi.bits,
                };
            },
            else => null,
        },
        else => null,
    };
}

/// staticType resolves a statically-known type-operand node to the mycelium
/// type it describes. Type operands (CAST's target, PROC's In/Out,
/// UNWRAP's T, MAKE_SUM's Sum, MAKE_ANYVALUE's T) are values of the
/// descriptor types in types.zig (e.g. ArrayType, ProductType(n)) or
/// AnyType/Type2 values; the node must be a compile-time constant. Returns
/// error.TypeNotStatic when the node's value cannot be resolved statically.
pub fn staticType(io: std.Io, a: std.mem.Allocator, rw: stores.RW, data: ?myc.AnyValue, prog: []const myc.I, infos: []const NodeInfo, abs: usize) !myc.DynType {
    const ty = infos[abs].type_;
    // A type operand must be a type descriptor: a types.zig descriptor value
    // (its static type is `.type2 = ...`) or an AnyType value (`.any_type`).
    // Any other static type is a value exemplar, which must never be used as a
    // type operand; catch it as an error.
    switch (ty) {
        .type2, .any_type => {},
        else => return error.TypeNotStatic,
    }
    var nbits: usize = 0;
    const bits = if (isDataNode(prog[abs])) blk: {
        // The whole program data begins with the descriptor value.
        const data_av = data orelse return error.TypeNotStatic;
        const size: usize = switch (ty) {
            .type2 => |t2| t2.sizeOf(),
            .any_type => myc.ANY_TYPE_BITS,
            else => unreachable,
        };
        const want = (size + 7) / 8;
        const full = readDataBlob(io, a, rw, data_av) orelse return error.TypeNotStatic;
        defer a.free(full);
        if (full.len < want) return error.TypeNotStatic;
        const out = try a.alloc(u8, want);
        @memcpy(out, full[0..want]);
        nbits = size;
        break :blk out;
    } else constBits(io, a, rw, data, prog, abs, &nbits) orelse return error.TypeNotStatic;
    defer a.free(bits);
    return interpretTypeBits(io, a, rw, ty, bits, nbits);
}

/// staticTypeOfDescriptor resolves a descriptor value (its AnyType `at` plus
/// the packed little-endian `bits`) to the DynType it describes, through the
/// same decoder staticType uses. It is the public entry point for
/// descriptor round-trip tests: for every DynType t,
/// `staticTypeOfDescriptor(descriptorFor(t))` must equal t.
pub fn staticTypeOfDescriptor(io: std.Io, a: std.mem.Allocator, rw: stores.RW, at: myc.AnyType, bits: []const u8) !myc.DynType {
    const ty = try loadType(io, a, rw, at);
    const nbits: usize = switch (ty) {
        .type2 => |t2| t2.sizeOf(),
        .any_type => myc.ANY_TYPE_BITS,
        else => return error.TypeNotStatic,
    };
    return interpretTypeBits(io, a, rw, ty, bits, nbits);
}

/// constBits returns a freshly-allocated, zero-padded byte buffer holding the
/// little-endian bits of a statically-known constant node, or null when the
/// node is not a static constant. It folds FIELD(DATA, i) constant slots,
/// IDENTITY, CONCAT, CAST, and the I0 literal classes.
fn constBits(io: std.Io, a: std.mem.Allocator, rw: stores.RW, maybe_data: ?myc.AnyValue, prog: []const myc.I, abs: usize, out_bits: *usize) ?[]const u8 {
    const ix = prog[abs];
    switch (ix) {
        .i0 => |inst| switch (inst.class) {
            .SPECIAL => switch (inst.payload.special) {
                .ZERO => return smallBits(a, out_bits, 1, 0),
                .ONE => return smallBits(a, out_bits, 1, 1),
                else => return null,
            },
            .BITARRAY_LITERAL => return smallBits(a, out_bits, myc.bitArrayLen(inst.payload.bitarray), myc.bitArrayData(inst.payload.bitarray)),
            .SIZE_LITERAL => return smallBits(a, out_bits, 32, inst.payload.size_literal),
            .BUNDLE => return null,
        },
        .i1 => |inst| switch (inst.op) {
            .IDENTITY => return constBits(io, a, rw, maybe_data, prog, abs - 1 - inst.arg0, out_bits),
            else => return null,
        },
        .i2 => |inst| switch (inst.op) {
            .CONCAT => {
                var lo_bits: usize = 0;
                const lo = constBits(io, a, rw, maybe_data, prog, abs - 1 - inst.arg0, &lo_bits) orelse return null;
                defer a.free(lo);
                var hi_bits: usize = 0;
                const hi = constBits(io, a, rw, maybe_data, prog, abs - 1 - inst.arg1, &hi_bits) orelse return null;
                defer a.free(hi);
                const total = lo_bits + hi_bits;
                const out = a.alloc(u8, (total + 7) / 8) catch return null;
                @memset(out, 0);
                copyBits(out, 0, lo, 0, lo_bits);
                copyBits(out, lo_bits, hi, 0, hi_bits);
                out_bits.* = total;
                return out;
            },
            // A cast value has the same bits as its source operand.
            .CAST => return constBits(io, a, rw, maybe_data, prog, abs - 1 - inst.arg1, out_bits),
            // CAST_DYN is bit-preserving too, so a constant flows through it
            // unchanged; the runtime check does not affect the bits.
            .CAST_DYN => return constBits(io, a, rw, maybe_data, prog, abs - 1 - inst.arg1, out_bits),
            .FIELD => {
                const prod_abs = abs - 1 - inst.arg0;
                if (!isDataNode(prog[prod_abs])) return null;
                const data = maybe_data orelse return null;
                const idx = constIndex(io, a, rw, maybe_data, prog, abs - 1 - inst.arg1) orelse return null;
                return dataFieldBits(io, a, rw, data, idx, out_bits);
            },
            else => return null,
        },
        .i3 => return null,
    }
}

fn isDataNode(ix: myc.I) bool {
    return switch (ix) {
        .i0 => |z| z.class == .SPECIAL and z.payload.special == .DATA,
        else => false,
    };
}

fn smallBits(a: std.mem.Allocator, out_bits: *usize, nbits: usize, value: u32) ?[]const u8 {
    const out = a.alloc(u8, (nbits + 7) / 8) catch return null;
    @memset(out, 0);
    var i: usize = 0;
    while (i < nbits) : (i += 1) {
        if ((value >> @intCast(i)) & 1 == 1) out[i / 8] |= @as(u8, 1) << @intCast(i % 8);
    }
    out_bits.* = nbits;
    return out;
}

/// dataFieldBits reads the bit-packed value of constant field `idx` out of the
/// program data product's blob.
fn dataFieldBits(io: std.Io, a: std.mem.Allocator, rw: stores.RW, data: myc.AnyValue, idx: u32, out_bits: *usize) ?[]const u8 {
    var mt = myc.ManagedType.init(io, a, rw.ro(), data._type) catch return null;
    defer mt.deinit();
    const fields = switch (mt.x) {
        .product => |p| p,
        else => return null,
    };
    if (idx >= fields.len) return null;
    var off: usize = 0;
    for (0..idx) |k| {
        const ft = loadType(io, a, rw, fields[k]) catch return null;
        off += knownSize(io, a, rw, ft) catch return null;
    }
    const last = loadType(io, a, rw, fields[idx]) catch return null;
    const size = knownSize(io, a, rw, last) catch return null;
    const need = (off + size + 7) / 8;
    const full = readDataBlob(io, a, rw, data) orelse return null;
    defer a.free(full);
    if (full.len < need) return null;
    const out = a.alloc(u8, (size + 7) / 8) catch return null;
    @memset(out, 0);
    copyBits(out, 0, full, off, size);
    out_bits.* = size;
    return out;
}

fn copyBits(dst: []u8, dst_off: usize, src: []const u8, src_off: usize, count: usize) void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const si = src_off + i;
        const b: u8 = (src[si / 8] >> @intCast(si % 8)) & 1;
        if (b == 1) {
            const di = dst_off + i;
            dst[di / 8] |= @as(u8, 1) << @intCast(di % 8);
        }
    }
}

fn interpretTypeBits(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ty: myc.DynType, bits: []const u8, nbits: usize) !myc.DynType {
    switch (ty) {
        .any_type => {
            if (nbits < myc.ANY_TYPE_BITS) return error.TypeNotStatic;
            return loadType(io, a, rw, anyTypeAt(bits, 0));
        },
        .type2 => |t2| return typeFromDescriptor(a, t2, bits, nbits),
        else => return error.TypeNotStatic,
    }
}

/// typeFromDescriptor interprets the bits of a types.zig descriptor value of
/// kind `t2` as the dyn.Type it describes.
fn typeFromDescriptor(a: std.mem.Allocator, t2: myc.Type2, bits: []const u8, nbits: usize) !myc.DynType {
    const want: usize = t2.sizeOf();
    if (nbits < want) return error.TypeNotStatic;
    switch (t2.code) {
        .TYPE2 => {
            var x: myc.Type2 = undefined;
            @memcpy(std.mem.asBytes(&x)[0..4], bits[0..4]);
            return .{ .type2 = x };
        },
        .BIT => return .{ .bit = .{} },
        .OPAQUE => return .{ .opaque_ = .{} },
        .ANY => switch (t2.data) {
            myc.Type2.AnyValue.data => return .{ .any_value = .{} },
            myc.Type2.AnyType.data => return .{ .any_type = .{} },
            myc.Type2.AnyProg.data => return .{ .any_prog = .{} },
            myc.Type2.AnyLazy.data => return .{ .any_lazy = .{} },
            else => return error.UnknownTypeCode,
        },
        .ARRAY => return .{ .array = .{ .elem = anyTypeAt(bits, 0), .len = std.mem.readInt(u32, bits[36..40], .little) } },
        .REF => return .{ .ref = .{ .elem = anyTypeAt(bits, 0) } },
        .RUN => return .{ .run = .{ .elem = anyTypeAt(bits, 0) } },
        .LIST => return .{ .list = .{ .elem = anyTypeAt(bits, 0) } },
        .LAZY => return .{ .lazy = .{ .out = anyTypeAt(bits, 0) } },
        .TREE => return .{ .tree = .{ .node = anyTypeAt(bits, 0) } },
        .PROC => return .{ .proc = .{ .in = anyTypeAt(bits, 0), .out = anyTypeAt(bits, 36) } },
        .PORT => return .{ .port = .{ .motor = anyTypeAt(bits, 0), .sensor = anyTypeAt(bits, 36) } },
        .DISTINCT => return .{ .distinct = .{ .base = anyTypeAt(bits, 0), .mark = anyValueAt(bits, 36) } },
        .SUM => {
            const n = t2.data;
            const fields = try a.allocWithOptions(myc.AnyType, n, std.mem.Alignment.@"1", null);
            for (0..n) |k| fields[k] = anyTypeAt(bits, k * 36);
            return .{ .sum = fields };
        },
        .PRODUCT => {
            const n = t2.data;
            const fields = try a.allocWithOptions(myc.AnyType, n, std.mem.Alignment.@"1", null);
            for (0..n) |k| fields[k] = anyTypeAt(bits, k * 36);
            return .{ .product = fields };
        },
    }
}

fn anyTypeAt(bits: []const u8, off: usize) myc.AnyType {
    var at: myc.AnyType = undefined;
    @memcpy(std.mem.asBytes(&at)[0..36], bits[off..][0..36]);
    return at;
}

fn anyValueAt(bits: []const u8, off: usize) myc.AnyValue {
    var av: myc.AnyValue = undefined;
    @memcpy(std.mem.asBytes(&av)[0..68], bits[off..][0..68]);
    return av;
}

/// isConcrete reports whether the MVM can process a type: no Opaque or Run
/// component anywhere, except that a Ref may point at opaque bytes
/// (Ref[Opaque]).
pub fn isConcrete(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ty: myc.DynType) bool {
    return isConcreteCtx(io, a, rw, ty, null, 0);
}

fn isConcreteCtx(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ty: myc.DynType, binder: ?myc.AnyType, depth: u32) bool {
    if (depth > 64) return false;
    return switch (ty) {
        .opaque_ => false,
        // A Run value has no known size, so the MVM cannot hold one in a
        // register. It is only meaningful behind a Ref (see assertNoRun).
        .run => false,
        .ref => true,
        .bit, .type2, .list, .lazy, .proc, .port, .any_prog, .any_type, .any_value, .any_lazy => true,
        .array => |x| blk: {
            const e = loadTypeCtx(io, a, rw, x.elem, binder) catch break :blk false;
            break :blk isConcreteCtx(io, a, rw, e, binder, depth + 1);
        },
        .sum => |es| blk: {
            for (es) |e| {
                const et = loadTypeCtx(io, a, rw, e, binder) catch break :blk false;
                if (!isConcreteCtx(io, a, rw, et, binder, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        .product => |es| blk: {
            for (es) |e| {
                const et = loadTypeCtx(io, a, rw, e, binder) catch break :blk false;
                if (!isConcreteCtx(io, a, rw, et, binder, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        .tree => |t| blk: {
            const root = myc.DynType.treeRoot(io, t) catch break :blk false;
            const base = loadTypeCtx(io, a, rw, t.node, root) catch break :blk false;
            break :blk isConcreteCtx(io, a, rw, base, root, depth + 1);
        },
        .distinct => |d| blk: {
            const base = loadTypeCtx(io, a, rw, d.base, binder) catch break :blk false;
            break :blk isConcreteCtx(io, a, rw, base, binder, depth + 1);
        },
    };
}

/// assertNoOpaque errors with OpaqueType when any node's analyzed type still
/// contains Opaque (other than behind a Ref), i.e. the MVM would have to
/// process opaque data.
pub fn assertNoOpaque(
    io: std.Io,
    a: std.mem.Allocator,
    rw: stores.RW,
    prog: []const myc.I,
    infos: []const NodeInfo,
) !void {
    _ = prog;
    for (infos) |ni| {
        if (!isConcrete(io, a, rw, ni.type_)) return error.OpaqueType;
    }
}

/// assertNoRun errors with RunValue when any node's analyzed type is a Run.
/// Run is only a valid type behind a Ref; the analyzer lets the descriptor
/// (types.Run) be passed around, but a node that claims to *be* a Run value
/// cannot be processed.
pub fn assertNoRun(prog: []const myc.I, infos: []const NodeInfo) !void {
    _ = prog;
    for (infos) |ni| {
        if (ni.type_ == .run) return error.RunValue;
    }
}

/// CheckFail describes the first node a checkReport rejection surfaced: its
/// index, its opcode name, and the error. It is the diagnostic surface for
/// compiler frontends (spore) that validate emitted programs.
pub const CheckFail = struct {
    node: u32 = 0,
    op: []const u8 = "",
    err: anyerror = error.Unknown,
};

/// opName returns a short name for an instruction's opcode, for diagnostics.
pub fn opName(ix: myc.I) []const u8 {
    return switch (ix) {
        .i0 => |z| @tagName(z.class),
        .i1 => |z| @tagName(z.op),
        .i2 => |z| @tagName(z.op),
        .i3 => |z| @tagName(z.op),
    };
}

/// checkReport runs analyze, check, and the Opaque rejection over prog,
/// reporting the first rejected node (index, op name, error) in `fail`. It is
/// the single diagnostic entry point for compiler frontends that validate
/// programs they just emitted.
pub fn checkReport(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ctx: ProgCtx, data: ?myc.AnyValue, prog: []const myc.I, infos: []NodeInfo, fail: *CheckFail) !void {
    if (prog.len != infos.len) return error.LengthMismatch;
    fail.* = .{};
    analyze(io, a, rw, ctx, data, prog, infos) catch |e| {
        fail.* = .{ .err = e };
        return e;
    };
    try reportCheck(io, a, rw, ctx, data, prog, infos, fail);
}

/// reportCheck runs the post-analysis validation (result shape, per-node
/// constraints, and the Opaque rejection) over infos that have already been
/// computed, reporting the first rejected node in `fail`. It is checkReport
/// without the analysis pass, so a caller holding a cached analysis (the
/// Analyzer) can still produce the same diagnostics without re-analyzing.
pub fn reportCheck(io: std.Io, a: std.mem.Allocator, rw: stores.RW, ctx: ProgCtx, data: ?myc.AnyValue, prog: []const myc.I, infos: []const NodeInfo, fail: *CheckFail) !void {
    if (prog.len != infos.len) return error.LengthMismatch;
    fail.* = .{};
    checkResult(io, a, rw, ctx, infos) catch |e| {
        fail.* = .{ .err = e };
        return e;
    };
    for (prog, 0..) |ix, i| {
        if (infos[i].type_ == .run) {
            const e = error.RunValue;
            fail.* = .{ .node = @intCast(i), .op = opName(ix), .err = e };
            return e;
        }
    }
    for (prog, 0..) |ix, i| {
        checkOne(io, a, rw, data, prog, infos, ix, i) catch |e| {
            fail.* = .{ .node = @intCast(i), .op = opName(ix), .err = e };
            return e;
        };
    }
    for (prog, 0..) |ix, i| {
        if (!isConcrete(io, a, rw, infos[i].type_)) {
            const e = error.OpaqueType;
            fail.* = .{ .node = @intCast(i), .op = opName(ix), .err = e };
            return e;
        }
    }
}
