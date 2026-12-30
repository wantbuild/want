//! Translator manages typechecking and lowering mycelium programs to an executable format.
const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");

const vmmod = @import("vm.zig");
const VM = vmmod.VM;

const bc = @import("bytecode.zig");
const Pool = @import("Pool.zig");

const Self = @This();

const Analyzer = myc.Analyzer;

/// Compiled is the output of the translator. It holds a reference into the
/// translator's cache; call release() when the function is no longer needed.
pub const Compiled = struct {
    stf: *const vmmod.STF,
    userdata: *const anyopaque,
    cost: vmmod.Cost,
    /// key locates the cache entry this Compiled came from, for release().
    key: myc.ProgKey = .{ .prog = 0, .in = 0, .out = 0 },
    /// translator owns the reference this Compiled holds. When a
    /// COMPILED_PROC pool entry is disposed its deinit releases the
    /// reference back to the translator.
    translator: ?*Self = null,

    pub fn deinit(self: Compiled, _: std.mem.Allocator) void {
        if (self.translator) |t| t.release(self);
    }
};

/// Entry is one cache slot: the compiled function and the number of callers
/// holding it. Entries at zero references are reclaimed by gc().
const Entry = struct {
    ref_count: u32,
    compiled: Compiled,
};

/// BodyOutKey identifies a `bodyOut` probe: the program whose body is typed
/// and the input/fallback descriptors it is typed against. All three are
/// content-addressed, so the result is a pure function of the key.
const BodyOutKey = struct {
    prog: stores.CID,
    in: stores.CID,
    fallback: stores.CID,
};

/// Flight is the single-flight record for one compile key: the first caller
/// compiles, later callers wait and reuse the result. A failed compile leaves
/// the flight reusable so the next caller retries (as an uncached compile
/// would). Flights live until the Translator is deinitialized.
const Flight = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    state: State = .running,
    compiled: Compiled = undefined,
    err: ?anyerror = null,

    const State = enum { running, done, failed };
};

/// MAX_SHARDS bounds the analyzer shards a translator keeps: each shard owns
/// one analysis cache, so the cap bounds memory.
const MAX_SHARDS = 8;

io: std.Io,
allocator: std.mem.Allocator,
/// store is where the translator mints the descriptors it needs (program
/// contexts). The caller owns it, and it must outlive the Translator.
store: stores.RW,
/// mutex guards the cache, the accels, the in-flight table, and compilation
/// bookkeeping. It is never held while a program analyzes or lowers, so
/// different programs compile concurrently (one leader per key).
mutex: std.Io.Mutex = .init,
/// accels maps a canonical proc key to its native implementation. Entries are
/// installed per domain at setup and live for the translator's lifetime; they
/// are not reference-counted (release is a no-op for them).
accels: std.AutoHashMap(myc.ProgKey, Compiled),
/// shared_mem is the descriptor store every analyzer shard mints into, so a
/// descriptor minted while analyzing one program is visible to the lowering
/// of another and to callers outside the translator.
shared_mem: *stores.Mem,
/// shards are independent analyzer analysis caches. Each shard is safe for
/// concurrent callers; different shards analyze programs in parallel.
shards: []*Analyzer,
shard_cursor: std.atomic.Value(usize) = .init(0),
/// in_flight single-flights compiles: one leader per key, followers wait for
/// its result instead of repeating the analysis.
in_flight: std.AutoHashMapUnmanaged(myc.ProgKey, *Flight) = .empty,
cache: std.AutoHashMap(myc.ProgKey, Entry),
/// body_out_cache memoizes `bodyOut` per BodyOutKey. bodyOut deliberately
/// avoids the analyzer's cache, because recording the body under the
/// permissive fallback output would poison the real compile, but it is
/// deterministic: the same apply can reuse the probe's result. Guarded by
/// `mutex`; computed outside the lock so it does not serialize compiles.
body_out_cache: std.AutoHashMapUnmanaged(BodyOutKey, myc.AnyType) = .empty,

pub fn init(io: std.Io, a: std.mem.Allocator, store: stores.RW) !Self {
    const shared_mem = try a.create(stores.Mem);
    errdefer a.destroy(shared_mem);
    shared_mem.* = stores.Mem.init(a);
    errdefer shared_mem.deinit();

    var n = std.Thread.getCpuCount() catch 1;
    if (n == 0) n = 1;
    n = @min(n, MAX_SHARDS);
    const shards = try a.alloc(*Analyzer, n);
    errdefer a.free(shards);
    var made: usize = 0;
    errdefer {
        for (shards[0..made]) |s| {
            s.deinit();
            a.destroy(s);
        }
    }
    for (shards) |*slot| {
        const shard = try a.create(Analyzer);
        shard.* = Analyzer.initShared(a, shared_mem);
        slot.* = shard;
        made += 1;
    }

    return .{
        .io = io,
        .allocator = a,
        .store = store,
        .shared_mem = shared_mem,
        .shards = shards,
        .accels = std.AutoHashMap(myc.ProgKey, Compiled).init(a),
        .cache = std.AutoHashMap(myc.ProgKey, Entry).init(a),
    };
}

/// deinit frees every cached Compiled regardless of reference count. The
/// caller must ensure no compile/release/gc calls are in flight.
pub fn deinit(self: *Self) void {
    var it = self.cache.iterator();
    while (it.next()) |kv| freeCompiled(self, kv.value_ptr.compiled);
    self.cache.deinit();

    var fit = self.in_flight.iterator();
    while (fit.next()) |kv| self.allocator.destroy(kv.value_ptr.*);
    self.in_flight.deinit(self.allocator);

    self.accels.deinit();

    self.body_out_cache.deinit(self.allocator);

    for (self.shards) |s| {
        s.deinit();
        self.allocator.destroy(s);
    }
    self.allocator.free(self.shards);

    self.shared_mem.deinit();
    self.allocator.destroy(self.shared_mem);
}

/// memRO exposes the descriptor store shared by every analyzer shard, so a
/// caller whose later processing (the executor building an adapter) can read
/// descriptors minted during analysis.
pub fn memRO(self: *Self) stores.RO {
    return self.shared_mem.ro();
}

/// compileProcAny is compileProc for an already-resolved input/output
/// descriptor pair, skipping the descriptor re-posting toAnyType would do.
/// Every successful call adds a reference to the cache entry; hand the
/// returned Compiled to release() when it is no longer needed.
pub fn compileProcAny(self: *Self, in_at: myc.AnyType, out_at: myc.AnyType, prog: myc.AnyProg) !Compiled {
    const ctx: myc.ProgCtx = .{ .proc = .{ .in = in_at, .out = out_at } };
    return self.compile(ctx, prog);
}

/// compileLazyAny is compileLazy for an already-resolved output descriptor.
pub fn compileLazyAny(self: *Self, out_at: myc.AnyType, prog: myc.AnyProg) !Compiled {
    const ctx: myc.ProgCtx = .{ .lazy = .{ .out = out_at } };
    return self.compile(ctx, prog);
}

/// compileProc returns a function that executes proc under Proc[In, Out].
/// Every successful call adds a reference to the cache entry; hand the
/// returned Compiled to release() when it is no longer needed.
pub fn compileProc(self: *Self, in: myc.DynType, out: myc.DynType, prog: myc.AnyProg) !Compiled {
    const in_at = try in.toAnyType(self.io, self.store.wo());
    const out_at = try out.toAnyType(self.io, self.store.wo());
    return self.compileProcAny(in_at, out_at, prog);
}

/// compileLazy returns a function that evaluates prog under Lazy[Out].
/// Every successful call adds a reference to the cache entry; hand the
/// returned Compiled to release() when it is no longer needed.
pub fn compileLazy(self: *Self, out: myc.DynType, prog: myc.AnyProg) !Compiled {
    const out_at = try out.toAnyType(self.io, self.store.wo());
    return self.compileLazyAny(out_at, prog);
}

/// bodyOut returns the concrete result type of `prog`'s final node under the
/// proc input `in_at`. The probe deliberately uses the free analyzer rather
/// than the cached analysis: the analyzer's key ignores the output, and SELF
/// nodes type themselves from the context's declared output, so recording the
/// body under the permissive `fallback` output would poison the real compile.
/// The returned descriptor is minted into `wo`; its children live in the
/// shared analyzer store exposed by memRO.
pub fn bodyOut(self: *Self, prog: myc.AnyProg, in_at: myc.AnyType, fallback: myc.AnyType, wo: stores.WO) !myc.AnyType {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Load the program's data value and instruction slots (mirrors the
    // analyzer's private loader).
    const buf = try a.alloc(u8, prog.payloadBytes());
    const n = try self.store.ro().get(self.io, prog.ref.cid, buf);
    if (n < buf.len) return error.ShortProg;
    const data: ?myc.AnyValue = if (prog.has_data) blk: {
        var av: myc.AnyValue = undefined;
        const dst: *[myc.ANY_VALUE_BYTES]u8 = @ptrCast(&av);
        @memcpy(dst, buf[0..myc.ANY_VALUE_BYTES]);
        break :blk av;
    } else null;
    const base: usize = if (prog.has_data) myc.ANY_VALUE_BYTES else 0;
    const nodes = try a.alloc(myc.I, prog.len);
    for (nodes, 0..) |*node, k| {
        const off = base + k * @sizeOf(u32);
        node.* = myc.Builder.decode(std.mem.readInt(u32, buf[off..][0..4], .little));
    }
    const infos = try a.alloc(myc.NodeInfo, prog.len);

    // Descriptors minted by the probe land in the shared analyzer store, as
    // the analyzer's own analysis would.
    var reads = stores.OverlayRW{ .a = self.shared_mem.rw(), .b = self.store.ro() };
    try myc.analyze(self.io, a, reads.rw(), .{ .proc = .{ .in = in_at, .out = fallback } }, data, nodes, infos);
    if (infos.len == 0) return error.NoResult;
    return myc.AnyType.initDyn(self.io, wo, infos[infos.len - 1].type_);
}

/// bodyOutCached is bodyOut with a memo keyed by the exact (program, input,
/// fallback) descriptor set. bodyOut is uncached analysis by design, but a
/// repeat apply of the same proc reuses the probe's result instead of
/// re-running it. The probe runs outside the bookkeeping lock; a race simply
/// computes the same value twice.
pub fn bodyOutCached(self: *Self, prog: myc.AnyProg, in_at: myc.AnyType, fallback: myc.AnyType, wo: stores.WO) !myc.AnyType {
    const key = BodyOutKey{ .prog = prog.ref.cid, .in = in_at.ref.cid, .fallback = fallback.ref.cid };
    self.mutex.lockUncancelable(self.io);
    if (self.body_out_cache.get(key)) |at| {
        self.mutex.unlock(self.io);
        return at;
    }
    self.mutex.unlock(self.io);

    const at = try self.bodyOut(prog, in_at, fallback, wo);

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const gop = self.body_out_cache.getOrPut(self.allocator, key) catch return at;
    if (gop.found_existing) return gop.value_ptr.*;
    gop.value_ptr.* = at;
    return at;
}

fn keyOf(prog: myc.AnyProg, ctx: myc.ProgCtx) myc.ProgKey {
    return switch (ctx) {
        .proc => |p| .{ .prog = prog.ref.cid, .in = p.in.ref.cid, .out = p.out.ref.cid },
        .lazy => |l| .{ .prog = prog.ref.cid, .in = 0, .out = l.out.ref.cid },
    };
}

fn pickShard(self: *Self) *Analyzer {
    const i = self.shard_cursor.fetchAdd(1, .monotonic) % self.shards.len;
    return self.shards[i];
}

/// installAccel registers a native implementation for the canonical proc
/// `key`. The entry lives for the translator's lifetime and is not
/// reference-counted (release is a no-op for it), so callers install
/// accelerators before compiling anything against them.
pub fn installAccel(self: *Self, key: myc.ProgKey, compiled: Compiled) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var accel = compiled;
    accel.key = key;
    accel.translator = self;
    try self.accels.put(key, accel);
}

fn compile(self: *Self, ctx: myc.ProgCtx, prog: myc.AnyProg) !Compiled {
    const key = keyOf(prog, ctx);

    // Fast path: an installed accelerator or a cached compile needs only the
    // bookkeeping lock. A canonical proc resolves to its domain's native
    // accelerator; accelerators are procs only, and their entries are
    // immortal, so a hit adds no reference and a Lazy context never matches.
    self.mutex.lockUncancelable(self.io);
    if (ctx == .proc) {
        if (self.accels.get(key)) |accel| {
            self.mutex.unlock(self.io);
            return accel;
        }
    }
    if (self.cache.getPtr(key)) |entry| {
        entry.ref_count += 1;
        const compiled = entry.compiled;
        self.mutex.unlock(self.io);
        return compiled;
    }

    // Single-flight: the first caller of a key compiles it while every other
    // caller waits on the flight's condition instead of repeating the whole
    // analysis.
    const gop = self.in_flight.getOrPut(self.allocator, key) catch |err| {
        self.mutex.unlock(self.io);
        return err;
    };
    const is_leader = !gop.found_existing;
    if (is_leader) {
        const flight = self.allocator.create(Flight) catch |err| {
            _ = self.in_flight.remove(key);
            self.mutex.unlock(self.io);
            return err;
        };
        flight.* = .{};
        gop.value_ptr.* = flight;
    }
    const flight = gop.value_ptr.*;
    self.mutex.unlock(self.io);

    flight.mutex.lockUncancelable(self.io);
    if (is_leader or flight.state == .failed) {
        // The leader compiles; a retry after a previous failure also lands
        // here (an uncached compile would retry too).
        flight.state = .running;
        flight.err = null;
        const result = self.compileMiss(key, ctx, prog);
        if (result) |compiled| {
            flight.compiled = compiled;
            flight.state = .done;
        } else |err| {
            flight.err = err;
            flight.state = .failed;
        }
        flight.cond.broadcast(self.io);
        flight.mutex.unlock(self.io);
        return result;
    }

    // Wait for the in-flight compile, then reuse its result.
    while (flight.state == .running) {
        flight.cond.waitUncancelable(self.io, &flight.mutex);
    }
    const compiled = flight.compiled;
    flight.mutex.unlock(self.io);

    self.mutex.lockUncancelable(self.io);
    if (self.cache.getPtr(key)) |entry| entry.ref_count += 1;
    self.mutex.unlock(self.io);
    return compiled;
}

/// compileMiss analyzes and lowers one program under `ctx`, then caches it.
/// It runs without the translator bookkeeping lock, so different keys compile
/// concurrently; one analyzer shard serializes only its own callers.
fn compileMiss(self: *Self, key: myc.ProgKey, ctx: myc.ProgCtx, prog: myc.AnyProg) !Compiled {
    const shard = self.pickShard();

    // The whole call graph must check before anything is lowered: compile
    // through the analyzer's graph check, not its bare analyze.
    const info = try shard.check(self.io, self.store, ctx, prog);

    // Descriptors minted during analysis live in the shared analyzer store,
    // while context descriptors and program blobs live in the translator's
    // store, so lowering reads through both.
    var read_chain = [2]stores.RO{ self.store.ro(), self.shared_mem.ro() };
    const chain: []const stores.RO = &read_chain;
    const reads = stores.unionRO(&chain);

    // Copy the program's data-section value into the Func, so the `data`
    // instruction can push it without touching the store. The bytes are the
    // value the AnyValue names (not the cell).
    var data: []const u8 = &.{};
    var data_code: Pool.Code = .NO_POOL;
    var data_elem_bits: u24 = 0;
    if (info.input.data) |av| {
        var mt = try myc.ManagedType.init(self.io, self.allocator, reads, av._type);
        defer mt.deinit();
        const bits = try mt.x.sizeOf(self.io, self.allocator, reads);
        const nbytes = (@as(u64, bits) + 7) / 8;
        if (nbytes > 0) {
            const buf = try self.allocator.alloc(u8, @intCast(nbytes));
            errdefer self.allocator.free(buf);
            const got = try reads.get(self.io, av.ref.cid, buf);
            if (got != nbytes) return error.ShortRead;
            data = buf;
        }
        data_code = bc.codeFor(mt.x, bits);
        if (data_code == .LIST) {
            const l = switch (mt.x) {
                .list => |x| x,
                else => return error.NotImplemented,
            };
            var et = try myc.ManagedType.init(self.io, self.allocator, reads, l.elem);
            defer et.deinit();
            const eb = try et.x.sizeOf(self.io, self.allocator, reads);
            data_elem_bits = std.math.cast(u24, eb) orelse return error.NotImplemented;
        }
    }
    errdefer if (data.len > 0) self.allocator.free(data);

    // The frame input's representation, for Func.run's move-in and cleanup.
    var input_code: Pool.Code = .NO_POOL;
    const has_input = switch (ctx) {
        .proc => true,
        .lazy => false,
    };
    if (has_input) {
        var in_mt = try myc.ManagedType.init(self.io, self.allocator, reads, ctx.proc.in);
        defer in_mt.deinit();
        const in_bits = try in_mt.x.sizeOf(self.io, self.allocator, reads);
        input_code = bc.codeFor(in_mt.x, in_bits);
    }

    var lowerer: Lowerer = .{
        .io = self.io,
        .alloc = self.allocator,
        .reads = reads,
        .rw = self.store,
        .info = info,
    };
    const lowered = try lowerer.run();
    const ixs = lowered.ixs;
    errdefer self.allocator.free(ixs);
    const types = lowered.types;
    errdefer if (types.len > 0) self.allocator.free(types);
    const local_codes = lowered.local_codes;
    errdefer if (local_codes.len > 0) self.allocator.free(local_codes);

    // Precompute the per-type runtime metadata once, so the interpreter never
    // resolves a type against a store while running.
    const metas = try buildMetas(self.io, self.allocator, reads, self.store.wo(), types);
    errdefer freeMetas(self.allocator, metas);

    const func = try self.allocator.create(bc.Func);
    errdefer self.allocator.destroy(func);
    const compiled = Compiled{
        .stf = &bc.Func.run,
        .userdata = func,
        .cost = .{ .steps = @intCast(ixs.len) },
        .key = key,
        .translator = self,
    };
    func.* = .{
        .data = data,
        .data_code = data_code,
        .data_elem_bits = data_elem_bits,
        .has_input = has_input,
        .input_code = input_code,
        .types = types,
        .metas = metas,
        .local_codes = local_codes,
        .ixs = ixs,
    };

    // Publish under the bookkeeping lock: another leader may be compiling and
    // publishing a different key concurrently, and the cache hash map is not
    // safe against concurrent writers (a rehash under one put would race the
    // other). The lock is released before compiled is returned, so callers
    // never hold it while a program runs.
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try self.cache.put(key, .{ .ref_count = 1, .compiled = compiled });
    return compiled;
}

/// buildMetas computes the runtime metadata for every interned type.
fn buildMetas(io: std.Io, alloc: std.mem.Allocator, reads: stores.RO, wo: stores.WO, types: []const myc.AnyType) ![]const bc.TypeMeta {
    if (types.len == 0) return &.{};
    const metas = try alloc.alloc(bc.TypeMeta, types.len);
    errdefer alloc.free(metas);
    var made: usize = 0;
    errdefer for (metas[0..made]) |m| m.deinit(alloc);
    for (types, 0..) |at, i| {
        metas[i] = try bc.TypeMeta.compute(io, alloc, reads, wo, at);
        made += 1;
    }
    return metas;
}

/// freeMetas releases the variable-size parts a metadata table owns.
fn freeMetas(alloc: std.mem.Allocator, metas: []const bc.TypeMeta) void {
    for (metas) |m| m.deinit(alloc);
    if (metas.len > 0) alloc.free(metas);
}

/// release drops one reference to compiled. The entry is reclaimed by the next
/// gc() once its reference count reaches zero.
pub fn release(self: *Self, compiled: Compiled) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.cache.getPtr(compiled.key)) |entry| {
        std.debug.assert(entry.ref_count > 0);
        entry.ref_count -= 1;
    }
}

/// gc frees every compiled function whose reference count has reached zero.
pub fn gc(self: *Self) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    var dead: std.ArrayListUnmanaged(myc.ProgKey) = .empty;
    defer dead.deinit(self.allocator);
    dead.ensureTotalCapacity(self.allocator, self.cache.count()) catch return;

    var it = self.cache.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.ref_count == 0) dead.appendAssumeCapacity(kv.key_ptr.*);
    }
    for (dead.items) |key| {
        if (self.cache.fetchRemove(key)) |kv| freeCompiled(self, kv.value.compiled);
    }
}

/// freeCompiled releases the Func a cache entry owns.
fn freeCompiled(self: *Self, compiled: Compiled) void {
    const func: *bc.Func = @ptrCast(@alignCast(@constCast(compiled.userdata)));
    if (func.data.len > 0) self.allocator.free(func.data);
    if (func.types.len > 0) self.allocator.free(func.types);
    if (func.local_codes.len > 0) self.allocator.free(func.local_codes);
    freeMetas(self.allocator, func.metas);
    self.allocator.free(func.ixs);
    self.allocator.destroy(func);
}

/// Lowerer turns an analyzed program into a linear IX stream.
///
/// The VM is a stack machine, so operand order is encoded in the instruction
/// order: a node's lowering evaluates its operands first (in the order the op
/// pops them), then emits the op. Nodes with multiple uses are cached in
/// frame-local slots: the first use on an execution path evaluates the node,
/// stores its value, and later uses copy it out, so computation and effects
/// are not duplicated. Map-scoped nodes (whose value depends on the current
/// element) are not cached across iterations.
const Lowerer = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    reads: stores.RO,
    rw: stores.RW,
    info: *const myc.ProgInfo,
    ixs: std.ArrayListUnmanaged(bc.IX) = .empty,
    types: std.ArrayListUnmanaged(myc.AnyType) = .empty,
    /// computed and uses memoize usesInput across the node graph.
    computed: []bool = &.{},
    uses: []bool = &.{},
    /// known records gate values already decided by an enclosing branch on
    /// the current emission path, so nested conditions on the same gate fold
    /// to their live arm. Entries are pushed around arm lowering.
    known: std.ArrayListUnmanaged(Known) = .empty,
    /// map_stack is the stack of MAP_ENTER nodes whose loop bodies are being
    /// emitted. A reference to a MAP_ENTER inside its own body lowers to a
    /// MAP_CURRENT for the corresponding map state (the stack depth is the
    /// distance from the innermost loop).
    map_stack: std.ArrayListUnmanaged(u32) = .empty,
    /// memo_slots maps a shared node to its frame-local slot. A shared node is
    /// evaluated lazily on first use and cached in the slot; later uses load
    /// the cached value instead of re-lowering the node (and re-running any
    /// effects inside it).
    memo_slots: []?MemoSlot = &.{},
    /// local_codes is parallel to the frame's local slots: the representation
    /// of the value each slot holds, for reference counting.
    local_codes: std.ArrayListUnmanaged(Pool.Code) = .empty,

    const Known = struct {
        gate: usize,
        value: bool,
    };

    const MemoSlot = struct {
        slot: u16,
        code: Pool.Code,
    };

    const Lowered = struct {
        ixs: []const bc.IX,
        types: []const myc.AnyType,
        local_codes: []const Pool.Code,
    };

    fn run(self: *Lowerer) !Lowered {
        const nodes = self.info.input.nodes;
        if (nodes.len == 0) return error.NotImplemented;
        errdefer self.ixs.deinit(self.alloc);
        errdefer self.types.deinit(self.alloc);
        defer self.known.deinit(self.alloc);
        defer self.map_stack.deinit(self.alloc);

        self.computed = try self.alloc.alloc(bool, nodes.len);
        defer self.alloc.free(self.computed);
        self.uses = try self.alloc.alloc(bool, nodes.len);
        defer self.alloc.free(self.uses);
        @memset(self.computed, false);
        @memset(self.uses, false);
        const memo_slots = try self.alloc.alloc(?MemoSlot, nodes.len);
        defer self.alloc.free(memo_slots);
        @memset(memo_slots, null);
        self.memo_slots = memo_slots;
        defer self.local_codes.deinit(self.alloc);

        // Reserve the frame-local allocation instruction at pc 0; its slot
        // count is patched once lowering discovers every shared node.
        const alloc_ix = self.ixs.items.len;
        try self.emit(.{ .opcode = .alloc_locals, .data = 0 });
        try self.node(nodes.len - 1);
        if (self.local_codes.items.len == 0) {
            _ = self.ixs.orderedRemove(alloc_ix);
        } else {
            self.ixs.items[alloc_ix].data = @bitCast(bc.IX.AllocLocals{
                .count = std.math.cast(u24, self.local_codes.items.len) orelse return error.NotImplemented,
            });
        }
        const ixs = try self.ixs.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(ixs);
        const types: []const myc.AnyType = if (self.types.items.len == 0)
            &.{}
        else
            try self.types.toOwnedSlice(self.alloc);
        errdefer if (types.len > 0) self.alloc.free(types);
        const local_codes = try self.local_codes.toOwnedSlice(self.alloc);
        return .{ .ixs = ixs, .types = types, .local_codes = local_codes };
    }

    /// internType adds dt to the compiled function's type table and returns
    /// its index. The descriptor closure is synced into the translator's
    /// store, so the running VM can resolve it.
    fn internType(self: *Lowerer, dt: myc.DynType) !u32 {
        const at = myc.AnyType.initDyn(self.io, self.rw.wo(), dt) catch return error.NotImplemented;
        for (self.types.items, 0..) |x, i| {
            if (x == at) return @intCast(i);
        }
        var mt = myc.ManagedType.init(self.io, self.alloc, self.reads, at) catch return error.NotImplemented;
        defer mt.deinit();
        mt.sync(self.io, self.alloc, self.reads, self.rw.wo()) catch return error.NotImplemented;
        const idx: u32 = @intCast(self.types.items.len);
        try self.types.append(self.alloc, at);
        return idx;
    }

    /// internAny resolves an AnyType and interns its DynType, keeping the
    /// resolver alive while internType posts the descriptors.
    fn internAny(self: *Lowerer, at: myc.AnyType) !u32 {
        var mt = myc.ManagedType.init(self.io, self.alloc, self.reads, at) catch return error.NotImplemented;
        defer mt.deinit();
        return self.internType(mt.x);
    }

    /// usesInput reports whether the node at `abs` reads the procedure input.
    /// The input sits at the bottom of the stack, so the operand that reads
    /// it must be evaluated before any other operand is pushed.
    fn usesInput(self: *Lowerer, abs: usize) bool {
        if (self.computed[abs]) return self.uses[abs];
        const result = switch (self.info.input.nodes[abs]) {
            .i0 => |ix| ix.class == .SPECIAL and ix.payload.special == .INPUT,
            .i1 => |ix| self.usesInput(rel(abs, ix.arg0)),
            .i2 => |ix| self.usesInput(rel(abs, ix.arg0)) or self.usesInput(rel(abs, ix.arg1)),
            .i3 => |ix| self.usesInput(rel(abs, ix.arg0)) or self.usesInput(rel(abs, ix.arg1)) or self.usesInput(rel(abs, ix.arg2)),
        };
        self.uses[abs] = result;
        self.computed[abs] = true;
        return result;
    }

    /// ownedFresh reports whether lowering `abs` produces a fresh pool entry
    /// that this instruction stream uniquely owns, so its single consumer may
    /// mutate it in place. The value must have exactly one static consumer,
    /// must not read the frame input (whose base stack slot holds a second
    /// reference to the same pool entry), and must not be the shared
    /// program-data value. Multi-use nodes are re-lowered at each use, so a
    /// node with one consumer executes once; aliased values (INPUT/DATA) are
    /// conservatively excluded.
    fn ownedFresh(self: *Lowerer, abs: usize) bool {
        const c = self.canon(abs);
        if (self.info.nodes[c].out_degree != 1) return false;
        if (self.usesInput(c)) return false;
        return switch (self.info.input.nodes[c]) {
            // SPECIAL covers INPUT, DATA, and SELF, each of which aliases a
            // value the VM holds elsewhere; inline literals are safe.
            .i0 => |ix| ix.class != .SPECIAL,
            else => true,
        };
    }

    fn emit(self: *Lowerer, ix: bc.IX) !void {
        try self.ixs.append(self.alloc, ix);
    }

    /// canon resolves alias nodes (IDENTITY and CAST) to the node whose
    /// value they pass through, so gates can be compared by identity.
    fn canon(self: *Lowerer, abs: usize) usize {
        switch (self.info.input.nodes[abs]) {
            .i1 => |ix| if (ix.op == .IDENTITY) return self.canon(rel(abs, ix.arg0)),
            .i2 => |ix| if (ix.op == .CAST) return self.canon(rel(abs, ix.arg1)),
            else => {},
        }
        return abs;
    }

    fn knownGet(self: *Lowerer, gate: usize) ?bool {
        var i = self.known.items.len;
        while (i > 0) {
            i -= 1;
            const k = self.known.items[i];
            if (k.gate == gate) return k.value;
        }
        return null;
    }

    fn knownPush(self: *Lowerer, gate: usize, value: bool) !void {
        try self.known.append(self.alloc, .{ .gate = gate, .value = value });
    }

    fn knownPop(self: *Lowerer) void {
        self.known.items.len -= 1;
    }

    /// emitBranchEq emits a branch_eq with a placeholder delta; patch it once
    /// the target block's index is known.
    fn emitBranchEq(self: *Lowerer) !usize {
        const idx = self.ixs.items.len;
        try self.emit(.{ .opcode = .branch_eq, .data = 0 });
        return idx;
    }

    fn emitJump(self: *Lowerer) !usize {
        const idx = self.ixs.items.len;
        try self.emit(.{ .opcode = .jump, .data = 0 });
        return idx;
    }

    /// patch makes the branch/jump at `idx` transfer control to `target`.
    /// A delta replaces the +1 increment, so it is target - idx.
    fn patch(self: *Lowerer, idx: usize, target: usize) void {
        const delta: i32 = @intCast(@as(isize, @intCast(target)) - @as(isize, @intCast(idx)));
        self.ixs.items[idx].data = @as(u32, @bitCast(delta));
    }

    /// condInfo describes a node that is a COND/COND_NOT, possibly through
    /// aliases: the gate, the polarity (true for COND) the arm is defined
    /// under, and the arm's value node.
    const CondInfo = struct {
        gate: usize,
        expected: bool,
        arm: usize,
    };

    fn condInfo(self: *Lowerer, abs: usize) ?CondInfo {
        switch (self.info.input.nodes[abs]) {
            .i2 => |ix| switch (ix.op) {
                .COND => return .{ .gate = self.canon(rel(abs, ix.arg0)), .expected = true, .arm = rel(abs, ix.arg1) },
                .COND_NOT => return .{ .gate = self.canon(rel(abs, ix.arg0)), .expected = false, .arm = rel(abs, ix.arg1) },
                .CAST => return self.condInfo(rel(abs, ix.arg1)),
                else => {},
            },
            .i1 => |ix| switch (ix.op) {
                .IDENTITY => return self.condInfo(rel(abs, ix.arg0)),
                else => {},
            },
            else => {},
        }
        return null;
    }

    /// isSelf reports whether a node evaluates to the running function, so an
    /// APPLY of it is a self call (the handle is already compiled).
    fn isSelf(self: *Lowerer, abs: usize) bool {
        switch (self.info.input.nodes[abs]) {
            .i0 => |ix| return ix.class == .SPECIAL and ix.payload.special == .SELF,
            .i1 => |ix| if (ix.op == .IDENTITY) return self.isSelf(rel(abs, ix.arg0)),
            .i2 => |ix| if (ix.op == .CAST) return self.isSelf(rel(abs, ix.arg1)),
            else => {},
        }
        return false;
    }

    /// emitMemoUse lowers one use of a shared node through its frame-local
    /// slot: if the slot is unset, evaluate the node and store it; then copy
    /// the cached value onto the stack. This is call-by-need: the node runs
    /// at most once per frame execution, and only if a use is reached.
    fn emitMemoUse(self: *Lowerer, abs: usize, slot: MemoSlot) !void {
        const local = bc.IX.Local{ .slot = slot.slot, .code = slot.code };
        try self.emit(.{ .opcode = .local_isset, .data = @bitCast(local) });
        try self.emit(imm(0));
        const br = try self.emitBranchEq();
        const j = try self.emitJump();
        self.patch(br, self.ixs.items.len);
        try self.lowerNode(abs, self.info.nodes[abs]);
        try self.emit(.{ .opcode = .local_set, .data = @bitCast(local) });
        self.patch(j, self.ixs.items.len);
        try self.emit(.{ .opcode = .local_get, .data = @bitCast(local) });
    }

    /// node lowers `abs`, leaving its value on top of the VM stack. A node
    /// with multiple uses is evaluated at most once per frame execution and
    /// cached in a frame local slot: re-lowering it at each use would
    /// duplicate the computation and any effects it performs (including
    /// effects inside an applied procedure).
    fn node(self: *Lowerer, abs: usize) anyerror!void {
        const ninfo = self.info.nodes[abs];
        if (ninfo.loop != null) return error.NotImplemented;
        if (ninfo.out_degree > 1 and ninfo.map == null) {
            if (self.memo_slots[abs]) |slot| {
                try self.emitMemoUse(abs, slot);
                return;
            }
            const bits = try self.sizeOfType(ninfo.type_);
            const code = bc.codeFor(ninfo.type_, bits);
            if (self.local_codes.items.len > std.math.maxInt(u16)) return error.NotImplemented;
            const slot: u16 = @intCast(self.local_codes.items.len);
            try self.local_codes.append(self.alloc, code);
            const m = MemoSlot{ .slot = slot, .code = code };
            self.memo_slots[abs] = m;
            try self.emitMemoUse(abs, m);
            return;
        }
        if (ninfo.out_degree > 1 and ninfo.effects.len != 0) return error.NotImplemented;
        try self.lowerNode(abs, ninfo);
    }

    fn lowerNode(self: *Lowerer, abs: usize, ninfo: myc.NodeInfo) anyerror!void {
        switch (self.info.input.nodes[abs]) {
            .i0 => |ix| try self.lowerI0(abs, ix),
            .i1 => |ix| try self.lowerI1(abs, ninfo, ix),
            .i2 => |ix| try self.lowerI2(abs, ninfo, ix),
            .i3 => |ix| try self.lowerI3(abs, ninfo, ix),
        }
    }

    fn rel(abs: usize, arg: anytype) usize {
        return abs - 1 - arg;
    }

    fn imm(x: u32) bc.IX {
        return .{ .opcode = .imm32, .data = x };
    }

    fn constIndex(self: *Lowerer, abs: usize) ?u32 {
        return myc.constIndex(self.io, self.alloc, self.rw, self.info.input.data, self.info.input.nodes, abs);
    }

    fn sizeOfType(self: *Lowerer, ty: myc.DynType) !myc.Size {
        return ty.sizeOf(self.io, self.alloc, self.reads) catch return error.NotImplemented;
    }

    fn sizeOfAny(self: *Lowerer, at: myc.AnyType) !myc.Size {
        var mt = myc.ManagedType.init(self.io, self.alloc, self.reads, at) catch return error.NotImplemented;
        defer mt.deinit();
        return mt.x.sizeOf(self.io, self.alloc, self.reads) catch return error.NotImplemented;
    }

    /// shapeType unfolds Tree and Distinct wrappers to the container shape
    /// that FIELD/WHICH lower against.
    fn shapeType(self: *Lowerer, ty: myc.DynType) !myc.DynType {
        var cur = ty;
        var binder: ?myc.AnyType = null;
        while (true) {
            switch (cur) {
                .tree => {
                    const root = myc.DynType.treeRoot(self.io, cur.tree) catch return error.NotImplemented;
                    binder = root;
                    const mt = myc.ManagedType.initCtx(self.io, self.alloc, self.reads, cur.tree.node, root) catch return error.NotImplemented;
                    cur = mt.x;
                },
                .distinct => {
                    const mt = myc.ManagedType.initCtx(self.io, self.alloc, self.reads, cur.distinct.base, binder) catch return error.NotImplemented;
                    cur = mt.x;
                },
                else => return cur,
            }
        }
    }

    fn lowerI0(self: *Lowerer, abs: usize, ix: myc.I0) !void {
        _ = abs;
        switch (ix.class) {
            .SPECIAL => switch (ix.payload.special) {
                .ZERO => try self.emit(imm(0)),
                .ONE => try self.emit(imm(1)),
                // The frame's input lives in vm.inputs: Func.run moved it off
                // the stack at entry, so each use pushes a copy.
                .INPUT => try self.emit(.{ .opcode = .copy_input, .data = 0 }),
                // DATA pushes the program's data-section value.
                .DATA => try self.emit(.{ .opcode = .data, .data = 0 }),
                else => return error.NotImplemented,
            },
            .BITARRAY_LITERAL => try self.emit(imm(myc.bitArrayData(ix.payload.bitarray))),
            .SIZE_LITERAL => try self.emit(imm(ix.payload.size_literal)),
            else => return error.NotImplemented,
        }
    }

    fn lowerI1(self: *Lowerer, abs: usize, ninfo: myc.NodeInfo, ix: myc.I1) !void {
        switch (ix.op) {
            // IDENTITY is a pure alias: same type, same representation.
            .IDENTITY => try self.node(rel(abs, ix.arg0)),
            // POST(x: T) => Ref[T]: x's static type T keys the store blob.
            .POST => {
                const x_abs = rel(abs, ix.arg0);
                const typeidx = try self.internType(self.info.nodes[x_abs].type_);
                try self.node(x_abs);
                try self.emit(.{ .opcode = .post, .data = @bitCast(bc.IX.Post{ .typeidx = typeidx }) });
            },
            .LOAD => {
                try self.node(rel(abs, ix.arg0));
                try self.lowerLoad(ninfo);
            },
            // POST_RUN(x: Array[T, n]) => Ref[Run[T]].
            .POST_RUN => {
                const x_abs = rel(abs, ix.arg0);
                const typeidx = try self.internType(self.info.nodes[x_abs].type_);
                try self.node(x_abs);
                try self.emit(.{ .opcode = .post_run, .data = @bitCast(bc.IX.PostRun{ .typeidx = typeidx }) });
            },
            // WHICH(x: Sum) => B32: the active tag.
            .WHICH => {
                const x_abs = rel(abs, ix.arg0);
                const shape_ty = try self.shapeType(self.info.nodes[x_abs].type_);
                const fields = switch (shape_ty) {
                    .sum => |fs| fs,
                    else => return error.NotImplemented,
                };
                var max_bits: myc.Size = 0;
                for (fields) |f| max_bits = @max(max_bits, try self.sizeOfAny(f));
                try self.node(x_abs);
                try self.emit(.{ .opcode = .which, .data = @bitCast(bc.IX.Which{
                    .max_bits = std.math.cast(u24, max_bits) orelse return error.NotImplemented,
                    .tag_bits = tagBits(fields.len),
                }) });
            },
            // LIST_CONCAT concatenates n list cells into one list.
            .LIST_CONCAT => {
                const ls_abs = rel(abs, ix.arg0);
                const ls_ty = self.info.nodes[ls_abs].type_;
                const arr = switch (ls_ty) {
                    .array => |a| a,
                    else => return error.NotImplemented,
                };
                try self.node(ls_abs);
                try self.emit(.{ .opcode = .list_concat, .data = @bitCast(bc.IX.ListConcat{
                    .elem_bits = try self.listElemBitsAny(arr.elem),
                    .n = std.math.cast(u24, arr.len) orelse return error.NotImplemented,
                }) });
            },
            // A MAP_ENTER reached as a value can only be a reference to the
            // current element of an enclosing map loop, which pushes a copy of
            // that loop's element through MAP_CURRENT. The depth names the
            // loop: 0 is the innermost one being emitted.
            .MAP_ENTER => {
                const depth = self.mapDepth(abs) orelse return error.NotImplemented;
                try self.emit(.{ .opcode = .map_current, .data = @bitCast(bc.IX.MapCurrent{ .depth = depth }) });
            },
            // MAP_EXIT closes the scope its operand is in and drives the
            // whole loop: the scope's body is lowered once inside the loop.
            .MAP_EXIT => try self.lowerMapExit(abs, ix),
            // PANIC(x: AnyValue) => Sum[]: ends the computation, carrying x
            // as the fault value the host reports (see VM.fault). Spore
            // erases every non-AnyValue payload at the panic site, so the
            // operand is always an AnyValue cell.
            .PANIC => {
                const x_abs = rel(abs, ix.arg0);
                switch (self.info.nodes[x_abs].type_) {
                    .any_value => {},
                    else => return error.PanicPayloadNotAnyValue,
                }
                try self.node(x_abs);
                try self.emit(.{ .opcode = .panic, .data = 0 });
            },
            else => return error.NotImplemented,
        }
    }

    /// mapDepth returns the stack depth of the MAP_ENTER node `abs` among the
    /// loops currently being emitted, or null when it is not one of them.
    fn mapDepth(self: *Lowerer, abs: usize) ?u32 {
        var k = self.map_stack.items.len;
        while (k > 0) {
            k -= 1;
            if (self.map_stack.items[k] == abs) return @intCast(self.map_stack.items.len - 1 - k);
        }
        return null;
    }

    /// lowerMapExit lowers a MAP_EXIT(x) into the map loop: it evaluates the
    /// MAP_ENTER's array, opens the loop, lowers `x` (the scope body) inside
    /// it, and closes the loop. The exit's value is the accumulated array the
    /// loop leaves behind.
    fn lowerMapExit(self: *Lowerer, abs: usize, ix: myc.I1) !void {
        const x_abs = rel(abs, ix.arg0);
        const enter = self.info.nodes[x_abs].map orelse return error.NotImplemented;
        const enter_ix = switch (self.info.input.nodes[enter]) {
            .i1 => |e| e,
            else => return error.NotImplemented,
        };
        if (enter_ix.op != .MAP_ENTER) return error.NotImplemented;
        const arr_abs = rel(enter, enter_ix.arg0);
        const arr_ty = self.info.nodes[arr_abs].type_;
        const u_ty = self.info.nodes[x_abs].type_;
        const arr_idx = try self.internType(arr_ty);
        const out_idx = try self.internType(u_ty);

        try self.node(arr_abs);
        try self.emit(.{ .opcode = .map_init, .data = @bitCast(bc.IX.Map{ .array_typeidx = arr_idx, .out_typeidx = out_idx }) });
        const loop: usize = self.ixs.items.len;
        try self.emit(.{ .opcode = .map_next, .data = 0 });
        try self.map_stack.append(self.alloc, enter);
        defer self.map_stack.items.len -= 1;
        try self.node(x_abs);
        const collect: usize = self.ixs.items.len;
        try self.emit(.{ .opcode = .map_collect, .data = 0 });
        const exit: usize = self.ixs.items.len;
        // map_next jumps to the exit once the array is exhausted; map_collect
        // jumps back to the loop head after each element.
        self.patch(loop, exit);
        self.patch(collect, loop);
    }

    fn lowerI2(self: *Lowerer, abs: usize, ninfo: myc.NodeInfo, ix: myc.I2) !void {
        switch (ix.op) {
            // CAST is bit-preserving but retypes the value; normalize the
            // representation when the target pool differs.
            .CAST => try self.lowerRetype(rel(abs, ix.arg1), self.info.nodes[abs].type_),
            // CAST_DYN retypes the value the same way, then inserts a runtime
            // check of the reinterpreted value against the target type. The
            // check is a separate opcode so a failure faults the VM (and is
            // therefore catchable by an enclosing BRACE_APPLY).
            .CAST_DYN => {
                const target = self.info.nodes[abs].type_;
                try self.lowerRetype(rel(abs, ix.arg1), target);
                const typeidx = try self.internType(target);
                try self.emit(.{ .opcode = .check, .data = @bitCast(bc.IX.Check{ .typeidx = typeidx }) });
            },
            .CONCAT => try self.lowerConcat(abs, ix),
            .EQ => try self.lowerEq(abs, ix),
            .MUX => try self.lowerMux(abs, ix),
            .SLOT => try self.lowerSlot(rel(abs, ix.arg0), rel(abs, ix.arg1)),
            .FIELD => try self.lowerField(rel(abs, ix.arg0), rel(abs, ix.arg1)),
            .UNWRAP => {
                // (static T, x: AnyValue | AnyType) => R: arg0 is a compile-time
                // type operand naming T, arg1 the cell to check. For an
                // AnyValue the result type R is T and is loaded from the
                // checked cell. For an AnyType the result is the boxed AnyType
                // itself (arg0 denotes desc(T) and supplies the Type2 code the
                // runtime check compares against).
                switch (self.info.nodes[rel(abs, ix.arg1)].type_) {
                    .any_value => {
                        const typeidx = try self.internType(ninfo.type_);
                        try self.node(rel(abs, ix.arg1));
                        try self.emit(.{ .opcode = .unwrap, .data = @bitCast(bc.IX.Unwrap{
                            .operand = typeidx,
                            .is_type = false,
                        }) });
                        try self.lowerLoad(ninfo);
                    },
                    .any_type => {
                        // The Type2 code to check is the interpreted type of
                        // arg0 (the descriptor node), i.e. `.type2 = T.mtype()`.
                        const arg0_ty = try myc.staticType(self.io, self.alloc, self.rw, self.info.input.data, self.info.input.nodes, self.info.nodes, rel(abs, ix.arg0));
                        const x = switch (arg0_ty) {
                            .type2 => |t2| t2,
                            else => return error.NotImplemented,
                        };
                        try self.node(rel(abs, ix.arg1));
                        try self.emit(.{ .opcode = .unwrap, .data = @bitCast(bc.IX.Unwrap{
                            .operand = @bitCast(x),
                            .is_type = true,
                        }) });
                    },
                    else => return error.NotImplemented,
                }
            },
            .LIST_SLOT => try self.lowerListSlot(rel(abs, ix.arg0), rel(abs, ix.arg1)),
            .LIST_APPEND => try self.lowerListAppend(rel(abs, ix.arg0), rel(abs, ix.arg1)),
            .APPLY, .BRACE_APPLY => try self.lowerApply(abs, ix, ix.op == .BRACE_APPLY),

            // ASK(port: Port[In, Out], x: In) => Out: lower the port first so
            // it is consumed beneath the request; ask moves the port token to
            // io_state and suspends, serveIOTyped replaces the request with
            // the response. The request/response widths are static, so they
            // ride in the IX.
            .ASK => {
                const port_ty = switch (self.info.nodes[rel(abs, ix.arg0)].type_) {
                    .port => |p| p,
                    else => return error.NotImplemented,
                };
                const motor_bits = try self.sizeOfAny(port_ty.motor);
                const sensor_bits = try self.sizeOfAny(port_ty.sensor);
                try self.node(rel(abs, ix.arg0));
                try self.node(rel(abs, ix.arg1));
                try self.emit(.{ .opcode = .ask, .data = @bitCast(bc.IX.Ask{
                    .motor_bits = motor_bits,
                    .sensor_bits = sensor_bits,
                }) });
            },
            // COND/COND_NOT are erased to their arm: an enclosing UNITE
            // branch decides which arm is live, and the branch placement
            // keeps effects out of dead arms.
            .COND, .COND_NOT => try self.lowerCond(abs, ix),
            // UNITE is the checker's name for a join: erase it into a branch
            // on its gate.
            .UNITE => try self.lowerUnite(abs, ix),
            else => return error.NotImplemented,
        }
    }

    /// lowerApply lowers APPLY and BRACE_APPLY (proc, input). The input is
    /// lowered first so it sits beneath the proc handle, which apply pops.
    /// BRACE_APPLY additionally names the callee's declared output in its
    /// payload so the brace can build the result Sum[Out, AnyValue].
    fn lowerApply(self: *Lowerer, abs: usize, ix: myc.I2, brace: bool) !void {
        const arg1 = rel(abs, ix.arg1);
        const arg0 = rel(abs, ix.arg0);
        const pt = switch (self.info.nodes[arg0].type_) {
            .proc => |p| p,
            else => return error.NotImplemented,
        };
        var out_code: Pool.Code = .NO_POOL;
        var out_bits: u32 = 0;
        if (brace) {
            out_bits = std.math.cast(u32, try self.sizeOfAny(pt.out)) orelse return error.NotImplemented;
            out_code = try self.codeOfAny(pt.out, out_bits);
        }
        try self.node(arg1);
        var out_idx: u32 = 0;
        // A self-apply runs the running function: its handle is the frame's
        // own, already compiled, so no mkproc is needed.
        if (self.isSelf(arg0)) {
            try self.emit(.{ .opcode = .self, .data = 0 });
            if (brace) out_idx = try self.internAny(pt.out);
        } else {
            // The proc operand is a Proc value; mkproc compiles it under its
            // declared in/out, leaving the apply-able handle.
            const in_idx = try self.internAny(pt.in);
            out_idx = try self.internAny(pt.out);
            try self.node(arg0);
            try self.emit(.{ .opcode = .mkproc, .data = @bitCast(bc.IX.MkProc{ .in_typeidx = in_idx, .out_typeidx = out_idx }) });
        }
        if (brace) {
            try self.emit(.{ .opcode = .brace_apply, .data = @bitCast(bc.IX.BraceApply{
                .out_code = out_code,
                .out_bits = out_bits,
                .out_typeidx = std.math.cast(u24, out_idx) orelse return error.NotImplemented,
            }) });
        } else {
            try self.emit(.{ .opcode = .apply, .data = 0 });
        }
    }

    fn lowerI3(self: *Lowerer, abs: usize, ninfo: myc.NodeInfo, ix: myc.I3) !void {
        _ = ninfo;
        switch (ix.op) {
            .SECTION => try self.lowerSection(abs, ix),
            .MAKE_SUM => try self.lowerMakeSum(abs, ix),
            .SET_SLOT => try self.lowerSetSlot(abs, ix),
            .SET_FIELD => try self.lowerSetField(abs, ix),
            .MAKE_ANYVALUE => {
                // (refV, box: AnyType -- AnyValue): the box is on top.
                try self.node(rel(abs, ix.arg0));
                try self.node(rel(abs, ix.arg1));
                try self.emit(.{ .opcode = .make_anyvalue, .data = 0 });
            },
            else => return error.NotImplemented,
        }
    }

    /// lowerRetype evaluates x, which is bit-identical to a value of `target`
    /// (CAST is bit-preserving), and copies its bits into the pool `target`'s
    /// representation names when the producer's pool differs. Every consumer
    /// derives an operand's pool from its static type, so retyped values must
    /// be normalized to keep that invariant.
    fn lowerRetype(self: *Lowerer, x_abs: usize, target: myc.DynType) !void {
        const src_ty = self.info.nodes[x_abs].type_;
        const src_bits = try self.sizeOfType(src_ty);
        const dst_bits = try self.sizeOfType(target);
        if (src_bits != dst_bits) return error.NotImplemented;
        const src_code = bc.codeFor(src_ty, src_bits);
        const dst_code = bc.codeFor(target, dst_bits);
        try self.node(x_abs);
        if (src_code == dst_code) return;
        // A canonical {ref, len} cell interns into a LIST entry. The reverse
        // (reading a list entry as its canonical cell) needs a store flush
        // and is not lowered yet.
        if (dst_code == .LIST) {
            try self.emit(.{ .opcode = .list_init, .data = @bitCast(bc.IX.ListInit{
                .elem_bits = try self.listElemBits(target),
            }) });
            return;
        }
        if (src_code == .LIST) {
            const typeidx = try self.internType(src_ty);
            try self.emit(.{ .opcode = .list_cell, .data = @bitCast(bc.IX.ListType{ .typeidx = typeidx }) });
            return;
        }
        // The codes only differ for values wider than a word: a full-width
        // pick copies the value's bits into the target pool.
        if (src_bits <= 32) return error.NotImplemented;
        if (src_bits % 8 == 0) {
            const span = bc.IX.Span{
                .beg = 0,
                .end = std.math.cast(u24, src_bits / 8) orelse return error.NotImplemented,
            };
            try self.emit(.{ .opcode = .pick_bytes, .data = @bitCast(bc.IX.Pick{
                .pool_code = src_code,
                .result_code = dst_code,
                .span = span,
            }) });
        } else {
            const span = bc.IX.Span{
                .beg = 0,
                .end = std.math.cast(u24, src_bits) orelse return error.NotImplemented,
            };
            try self.emit(.{ .opcode = .pick_bits, .data = @bitCast(bc.IX.Pick{
                .pool_code = src_code,
                .result_code = dst_code,
                .span = span,
            }) });
        }
    }

    /// codeOfAny resolves an AnyType and maps it to its pool code.
    fn codeOfAny(self: *Lowerer, at: myc.AnyType, bits: myc.Size) !Pool.Code {
        var mt = myc.ManagedType.init(self.io, self.alloc, self.reads, at) catch return error.NotImplemented;
        defer mt.deinit();
        return bc.codeFor(mt.x, bits);
    }

    /// lowerUnite erases a UNITE into a branch on its gate: each operand's
    /// arm is lowered only in the branch where that operand is defined. The
    /// analyzer guarantees the operands' conditions are complementary.
    fn lowerUnite(self: *Lowerer, abs: usize, ix: myc.I2) !void {
        const a_abs = rel(abs, ix.arg0);
        const b_abs = rel(abs, ix.arg1);
        const ai = self.condInfo(a_abs);
        const bi = self.condInfo(b_abs);

        var gate: usize = undefined;
        var arm_one: usize = undefined; // the arm lowered when gate == 1
        var arm_zero: usize = undefined; // the arm lowered when gate == 0
        if (ai) |a| {
            gate = a.gate;
            if (a.expected) {
                arm_one = a.arm;
                arm_zero = if (bi) |b| blk: {
                    if (b.gate != gate or b.expected) return error.NotImplemented;
                    break :blk b.arm;
                } else b_abs;
            } else {
                arm_zero = a.arm;
                arm_one = if (bi) |b| blk: {
                    if (b.gate != gate or !b.expected) return error.NotImplemented;
                    break :blk b.arm;
                } else b_abs;
            }
        } else if (bi) |b| {
            gate = b.gate;
            if (b.expected) {
                arm_one = b.arm;
                arm_zero = a_abs;
            } else {
                arm_zero = b.arm;
                arm_one = a_abs;
            }
        } else {
            return error.NotImplemented;
        }

        if (self.knownGet(gate)) |bit| {
            try self.node(if (bit) arm_one else arm_zero);
            return;
        }

        // branch_eq pops the constant and the gate; take it when gate == 1.
        try self.node(gate);
        try self.emit(imm(1));
        const br = try self.emitBranchEq();
        {
            try self.knownPush(gate, false);
            defer self.knownPop();
            try self.node(arm_zero);
        }
        const j = try self.emitJump();
        self.patch(br, self.ixs.items.len);
        {
            try self.knownPush(gate, true);
            defer self.knownPop();
            try self.node(arm_one);
        }
        self.patch(j, self.ixs.items.len);
    }

    /// lowerCond erases a conditional value to its arm. The gate is only
    /// evaluated where a UNITE branches on it, and the branch placement
    /// decides which arm is live, so the condition itself has no lowering.
    fn lowerCond(self: *Lowerer, abs: usize, ix: myc.I2) !void {
        try self.node(rel(abs, ix.arg1));
    }

    /// lowerEq lowers EQ(a, b): compares two values and pushes a Bit.
    fn lowerEq(self: *Lowerer, abs: usize, ix: myc.I2) !void {
        const a_abs = rel(abs, ix.arg0);
        const b_abs = rel(abs, ix.arg1);
        const ty = self.info.nodes[a_abs].type_;
        const bits = try self.sizeOfType(ty);
        try self.node(a_abs);
        try self.node(b_abs);
        try self.emit(.{ .opcode = .eq, .data = @bitCast(bc.IX.Eq{
            .pool_code = bc.codeFor(ty, bits),
            .bits = bits,
        }) });
    }

    /// lowerMux lowers MUX(table, sel) to a dynamic element pick: the table is
    /// an Array[T, n] and the selector a runtime index in [0, n).
    fn lowerMux(self: *Lowerer, abs: usize, ix: myc.I2) !void {
        const table_abs = rel(abs, ix.arg0);
        const sel_abs = rel(abs, ix.arg1);
        const table_ty = self.info.nodes[table_abs].type_;
        const arr = switch (table_ty) {
            .array => |a| a,
            else => return error.NotImplemented,
        };
        // The table is pushed first and the selector on top.
        const table_bits = try self.sizeOfType(table_ty);
        const elem_bits = try self.sizeOfAny(arr.elem);
        try self.node(table_abs);
        try self.node(sel_abs);
        try self.emit(.{ .opcode = .array_slot, .data = @bitCast(bc.IX.ArraySlot{
            .pool_code = bc.codeFor(table_ty, table_bits),
            .result_code = try self.codeOfAny(arr.elem, elem_bits),
            .elem_bits = std.math.cast(u24, elem_bits) orelse return error.NotImplemented,
            .len = std.math.cast(u24, arr.len) orelse return error.NotImplemented,
        }) });
    }

    /// lowerSetSlot lowers SET_SLOT(array, idx, x): a runtime index with a
    /// copy-replace.
    fn lowerSetSlot(self: *Lowerer, abs: usize, ix: myc.I3) !void {
        const arr_abs = rel(abs, ix.arg0);
        const idx_abs = rel(abs, ix.arg1);
        const x_abs = rel(abs, ix.arg2);
        const arr_ty = self.info.nodes[arr_abs].type_;
        const arr = switch (arr_ty) {
            .array => |a| a,
            else => return error.NotImplemented,
        };
        // arr, idx, x are pushed in that order.
        const arr_bits = try self.sizeOfType(arr_ty);
        const elem_bits = try self.sizeOfAny(arr.elem);
        try self.node(arr_abs);
        try self.node(idx_abs);
        try self.node(x_abs);
        try self.emit(.{ .opcode = if (self.ownedFresh(arr_abs)) .set_slot_owned else .set_slot, .data = @bitCast(bc.IX.SetSlot{
            .pool_code = bc.codeFor(arr_ty, arr_bits),
            .value_code = try self.codeOfAny(arr.elem, elem_bits),
            .elem_bits = std.math.cast(u24, elem_bits) orelse return error.NotImplemented,
            .len = std.math.cast(u24, arr.len) orelse return error.NotImplemented,
        }) });
    }

    /// lowerSetField lowers SET_FIELD(product, idx, x) for a compile-time
    /// constant index. A dynamic field index needs per-field widths and is
    /// not lowered yet.
    fn lowerSetField(self: *Lowerer, abs: usize, ix: myc.I3) !void {
        const p_abs = rel(abs, ix.arg0);
        const idx_abs = rel(abs, ix.arg1);
        const x_abs = rel(abs, ix.arg2);
        const prod_ty = self.info.nodes[p_abs].type_;
        const fields = switch (prod_ty) {
            .product => |f| f,
            else => return error.NotImplemented,
        };
        const raw_idx = self.constIndex(idx_abs) orelse return error.NotImplemented;
        const idx: usize = @intCast(raw_idx);
        if (idx >= fields.len) return error.NotImplemented;
        var off: u64 = 0;
        for (fields[0..idx]) |f| off += try self.sizeOfAny(f);
        const bits = try self.sizeOfAny(fields[idx]);
        const prod_bits = try self.sizeOfType(prod_ty);
        var mt = myc.ManagedType.init(self.io, self.alloc, self.reads, fields[idx]) catch return error.NotImplemented;
        defer mt.deinit();
        var value_code = bc.codeFor(mt.x, bits);
        try self.node(p_abs);
        try self.node(x_abs);
        if (value_code == .LIST) {
            // SET_FIELD packs raw bytes, so flush the list to its canonical
            // {ref, len} cell first; the cell needs the element descriptor for
            // its store key.
            const tidx = try self.internType(mt.x);
            try self.emit(.{ .opcode = .list_cell, .data = @bitCast(bc.IX.ListType{ .typeidx = tidx }) });
            value_code = .MISC;
        }
        try self.emit(.{ .opcode = if (self.ownedFresh(p_abs)) .set_field_owned else .set_field, .data = @bitCast(bc.IX.SetField{
            .pool_code = bc.codeFor(prod_ty, prod_bits),
            .value_code = value_code,
            .off = std.math.cast(u24, off) orelse return error.NotImplemented,
            .bits = std.math.cast(u24, bits) orelse return error.NotImplemented,
        }) });
    }

    /// lowerConcat lowers CONCAT(a, b): a's bits stay in the low bits of the
    /// result and b's are concatenated above them. a is deeper on the stack.
    fn lowerConcat(self: *Lowerer, abs: usize, ix: myc.I2) !void {
        const a_abs = rel(abs, ix.arg0);
        const b_abs = rel(abs, ix.arg1);
        const a_ty = self.info.nodes[a_abs].type_;
        const b_ty = self.info.nodes[b_abs].type_;
        const a_bits = try self.sizeOfType(a_ty);
        const b_bits = try self.sizeOfType(b_ty);
        try self.node(a_abs);
        try self.node(b_abs);
        try self.emit(.{ .opcode = .bitconcat, .data = @bitCast(bc.IX.BitConcat{
            .left_code = bc.codeFor(a_ty, a_bits),
            .left_bits = std.math.cast(u24, a_bits) orelse return error.NotImplemented,
            .right_code = bc.codeFor(b_ty, b_bits),
            .right_bits = std.math.cast(u24, b_bits) orelse return error.NotImplemented,
        }) });
    }

    /// lowerMakeSum lowers MAKE_SUM(ty, idx, payload) with constant ty and
    /// idx: the result is payload | tag << field_bits. The type operand is a
    /// descriptor, so the sum's shape comes from the node's result type.
    fn lowerMakeSum(self: *Lowerer, abs: usize, ix: myc.I3) !void {
        const fields = switch (self.info.nodes[abs].type_) {
            .sum => |fs| fs,
            else => return error.NotImplemented,
        };
        const tag = self.constIndex(rel(abs, ix.arg1)) orelse return error.NotImplemented;
        if (tag >= fields.len) return error.NotImplemented;
        var field_bits: myc.Size = 0;
        for (fields) |f| field_bits = @max(field_bits, try self.sizeOfAny(f));
        const payload_at = fields[@intCast(tag)];
        const payload_bits = try self.sizeOfAny(payload_at);
        var mt = myc.ManagedType.init(self.io, self.alloc, self.reads, payload_at) catch return error.NotImplemented;
        defer mt.deinit();
        var payload_code = bc.codeFor(mt.x, payload_bits);
        try self.node(rel(abs, ix.arg2));
        if (payload_code == .LIST) {
            // mksum packs raw bytes, so flush the list to its canonical cell
            // first; the cell needs the element descriptor for its store key.
            const tidx = try self.internType(mt.x);
            try self.emit(.{ .opcode = .list_cell, .data = @bitCast(bc.IX.ListType{ .typeidx = tidx }) });
            payload_code = .MISC;
        }
        try self.emit(.{ .opcode = .mksum, .data = @bitCast(bc.IX.MkSum{
            .tag_bitlen = tagBits(fields.len),
            .field_bits = std.math.cast(u24, field_bits) orelse return error.NotImplemented,
            .tag = std.math.cast(u24, tag) orelse return error.NotImplemented,
            .value_code = payload_code,
        }) });
    }

    fn lowerLoad(self: *Lowerer, ninfo: myc.NodeInfo) !void {
        const bits = try self.sizeOfType(ninfo.type_);
        var elem_bits: u24 = 0;
        if (ninfo.type_ == .list) {
            elem_bits = try self.listElemBits(ninfo.type_);
        }
        try self.emit(.{ .opcode = .load, .data = @bitCast(bc.IX.Load{
            .pool_code = bc.codeFor(ninfo.type_, bits),
            .bitlen = bits,
            .elem_bits = elem_bits,
        }) });
    }

    /// listElemBits resolves a List[T] DynType to T's bit width.
    fn listElemBits(self: *Lowerer, list: myc.DynType) !u24 {
        const l = switch (list) {
            .list => |x| x,
            else => return error.NotImplemented,
        };
        return std.math.cast(u24, try self.sizeOfAny(l.elem)) orelse return error.NotImplemented;
    }

    /// listElemBitsAny resolves a List[T] AnyType to T's bit width.
    fn listElemBitsAny(self: *Lowerer, at: myc.AnyType) !u24 {
        var mt = myc.ManagedType.init(self.io, self.alloc, self.reads, at) catch return error.NotImplemented;
        defer mt.deinit();
        return self.listElemBits(mt.x);
    }

    /// lowerListSlot lowers LIST_SLOT(list, idx) for a runtime index.
    fn lowerListSlot(self: *Lowerer, l_abs: usize, idx_abs: usize) !void {
        const l_ty = self.info.nodes[l_abs].type_;
        const l = switch (l_ty) {
            .list => |x| x,
            else => return error.NotImplemented,
        };
        var et = myc.ManagedType.init(self.io, self.alloc, self.reads, l.elem) catch return error.NotImplemented;
        defer et.deinit();
        const result_code = bc.codeFor(et.x, try self.sizeOfType(et.x));
        var inner_bits: u24 = 0;
        if (result_code == .LIST) {
            inner_bits = try self.listElemBits(et.x);
        }
        try self.node(l_abs);
        try self.node(idx_abs);
        try self.emit(.{ .opcode = .list_slot, .data = @bitCast(bc.IX.ListSlot{
            .result_code = result_code,
            .inner_bits = inner_bits,
        }) });
    }

    /// lowerListAppend lowers LIST_APPEND(list, x). A nested list element is
    /// appended as its canonical {ref, len} cell: the handler flushes the
    /// entry under the inner element's Run key, so this names the appended
    /// List[E] type for it.
    fn lowerListAppend(self: *Lowerer, l_abs: usize, x_abs: usize) !void {
        const l_ty = self.info.nodes[l_abs].type_;
        const l = switch (l_ty) {
            .list => |x| x,
            else => return error.NotImplemented,
        };
        var et = myc.ManagedType.init(self.io, self.alloc, self.reads, l.elem) catch return error.NotImplemented;
        defer et.deinit();
        const value_code = bc.codeFor(et.x, try self.sizeOfType(et.x));
        var typeidx: u32 = 0;
        if (value_code == .LIST) typeidx = try self.internAny(l.elem);
        try self.node(l_abs);
        try self.node(x_abs);
        try self.emit(.{ .opcode = .list_append, .data = @bitCast(bc.IX.ListAppend{
            .value_code = value_code,
            .typeidx = typeidx,
        }) });
    }

    /// lowerSlot lowers SLOT(array, idx) for a compile-time constant index.
    fn lowerSlot(self: *Lowerer, arr_abs: usize, idx_abs: usize) !void {
        const arr_ty = self.info.nodes[arr_abs].type_;
        const arr = switch (arr_ty) {
            .array => |a| a,
            else => return error.NotImplemented,
        };
        var mt = myc.ManagedType.init(self.io, self.alloc, self.reads, arr.elem) catch return error.NotImplemented;
        defer mt.deinit();
        const elem_bits = mt.x.sizeOf(self.io, self.alloc, self.reads) catch return error.NotImplemented;
        const result_code = bc.codeFor(mt.x, elem_bits);
        var list_bits: u24 = 0;
        if (result_code == .LIST) list_bits = try self.listElemBits(mt.x);
        const container_code = bc.codeFor(arr_ty, try self.sizeOfType(arr_ty));

        if (self.constIndex(idx_abs)) |idx| {
            try self.node(arr_abs);
            try self.emitPickRaw(container_code, result_code, list_bits, elem_bits, @as(u64, idx) * elem_bits);
            return;
        }
        // A runtime index uses the dynamic element pick; a list result there
        // would need its nested element width in the payload too.
        if (result_code == .LIST) return error.NotImplemented;
        try self.node(arr_abs);
        try self.node(idx_abs);
        try self.emit(.{ .opcode = .array_slot, .data = @bitCast(bc.IX.ArraySlot{
            .pool_code = container_code,
            .result_code = result_code,
            .elem_bits = std.math.cast(u24, elem_bits) orelse return error.NotImplemented,
            .len = std.math.cast(u24, arr.len) orelse return error.NotImplemented,
        }) });
    }

    /// lowerField lowers FIELD(product, idx) or FIELD(sum, idx) for a
    /// compile-time constant index.
    fn lowerField(self: *Lowerer, prod_abs: usize, idx_abs: usize) !void {
        const prod_ty = self.info.nodes[prod_abs].type_;
        const shape_ty = try self.shapeType(prod_ty);
        const raw_idx = self.constIndex(idx_abs) orelse return error.NotImplemented;
        switch (shape_ty) {
            .product => |fields| {
                const idx: usize = @intCast(raw_idx);
                if (idx >= fields.len) return error.NotImplemented;
                var off: u64 = 0;
                for (fields[0..idx]) |f| off += try self.sizeOfAny(f);
                var mt = myc.ManagedType.init(self.io, self.alloc, self.reads, fields[idx]) catch return error.NotImplemented;
                defer mt.deinit();
                const bits = mt.x.sizeOf(self.io, self.alloc, self.reads) catch return error.NotImplemented;
                try self.node(prod_abs);
                try self.emitPick(prod_ty, mt.x, bits, off);
            },
            .sum => |fields| {
                const tag: u24 = std.math.cast(u24, raw_idx) orelse return error.NotImplemented;
                if (tag >= fields.len) return error.NotImplemented;
                const typeidx = try self.internType(shape_ty);
                try self.node(prod_abs);
                try self.emit(.{ .opcode = .field_sum, .data = @bitCast(bc.IX.FieldSum{
                    .typeidx = typeidx,
                    .tag = tag,
                    .tag_bits = tagBits(fields.len),
                }) });
            },
            else => return error.NotImplemented,
        }
    }

    /// lowerSection lowers SECTION(array, beg, end) with constant bounds.
    fn lowerSection(self: *Lowerer, abs: usize, ix: myc.I3) !void {
        const arr_abs = rel(abs, ix.arg0);
        const arr_ty = self.info.nodes[arr_abs].type_;
        const elem_at = switch (arr_ty) {
            .array => |a| a.elem,
            else => return error.NotImplemented,
        };
        const beg = self.constIndex(rel(abs, ix.arg1)) orelse return error.NotImplemented;
        const end = self.constIndex(rel(abs, ix.arg2)) orelse return error.NotImplemented;
        if (end < beg) return error.NotImplemented;
        const elem_bits = try self.sizeOfAny(elem_at);
        const result = myc.DynType{ .array = .{ .elem = elem_at, .len = end - beg } };
        try self.node(arr_abs);
        try self.emitPick(arr_ty, result, (end - beg) * elem_bits, @as(u64, beg) * elem_bits);
    }

    /// emitPick emits the cheapest pick selecting `bits` bits starting at bit
    /// `beg` of a value of type `container`.
    fn emitPick(self: *Lowerer, container: myc.DynType, result: myc.DynType, bits: myc.Size, beg: u64) !void {
        const container_code = bc.codeFor(container, try self.sizeOfType(container));
        const result_code = bc.codeFor(result, try self.sizeOfType(result));
        var list_bits: u24 = 0;
        if (result_code == .LIST) list_bits = try self.listElemBits(result);
        try self.emitPickRaw(container_code, result_code, list_bits, bits, beg);
    }

    /// emitPickRaw emits the cheapest pick of `bits` bits at bit `beg`. A
    /// LIST result is picked out as the canonical cell bytes and then
    /// interned with list_init.
    fn emitPickRaw(self: *Lowerer, container_code: Pool.Code, result_code: Pool.Code, list_bits: u24, bits: myc.Size, beg: u64) !void {
        const pick_code: Pool.Code = if (result_code == .LIST) .MISC else result_code;
        const end = beg + bits;
        if (beg % 8 == 0 and end % 8 == 0) {
            const span = bc.IX.Span{
                .beg = std.math.cast(u24, beg / 8) orelse return error.NotImplemented,
                .end = std.math.cast(u24, end / 8) orelse return error.NotImplemented,
            };
            try self.emit(.{ .opcode = .pick_bytes, .data = @bitCast(bc.IX.Pick{
                .pool_code = container_code,
                .result_code = pick_code,
                .span = span,
            }) });
        } else {
            const span = bc.IX.Span{
                .beg = std.math.cast(u24, beg) orelse return error.NotImplemented,
                .end = std.math.cast(u24, end) orelse return error.NotImplemented,
            };
            try self.emit(.{ .opcode = .pick_bits, .data = @bitCast(bc.IX.Pick{
                .pool_code = container_code,
                .result_code = pick_code,
                .span = span,
            }) });
        }
        if (result_code == .LIST) {
            try self.emit(.{ .opcode = .list_init, .data = @bitCast(bc.IX.ListInit{ .elem_bits = list_bits }) });
        }
    }
};

/// tagBits returns the number of bits a Sum's tag needs to distinguish n
/// cases, mirroring dyn.zig and the analyzer.
fn tagBits(n: usize) u8 {
    if (n <= 1) return 0;
    var bits: u8 = 1;
    while ((@as(usize, 1) << @intCast(bits)) < n) bits += 1;
    return bits;
}
