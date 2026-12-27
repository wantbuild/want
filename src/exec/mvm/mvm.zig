const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const mvm = @import("mvm");
const http = @import("http.zig");
const cache_dir = @import("../cache_dir.zig");

/// HttpPort is the typed mvm HTTP port a VM program holds (see http.zig).
pub const HttpPort = http.HttpPort;

/// The marshaled JobReq/JobResp the sys port carries: the spore-side
/// (Port JobReq JobResp) descriptor names exactly these shapes.
const MarshaledJobReq = exec_root.task_marshaller.typeOfMarshal(JobReq);
const MarshaledJobResp = exec_root.task_marshaller.typeOfMarshal(JobResp);

/// NSEntry maps a symbol in a namespace to its value. It is myccanon's
/// canonical entry type, which marshals plain under every marshaller, so a
/// namespace built here and one built by the spore compiler are the same
/// shape.
pub const NSEntry = myccanon.NSEntry;

/// NS is a marshallable namespace: a list of key/value entries, the same
/// representation the spore Session produces and the spore stdlib's ns.NS
/// declares (`(#List (#Product String AnyValue))`).
pub const NS = myccanon.NS;

/// ApplyTask is the input to the mvm.apply op: a Proc (as an AnyValue) to run
/// and the AnyValue it is applied to. `main` must be a Proc value whose type
/// descriptor carries its In/Out types (checked at the top of the executor);
/// `input` is the marshalled value the Proc receives as its argument, unwrapped
/// when main is called. When `flatten_anyvalue` is true (valid only for a Proc
/// whose output is an AnyValue) the op returns the inner AnyValue directly
/// rather than wrapping the Proc's result a second time.
pub const ApplyTask = struct {
    main: myc.AnyValue,
    input: myc.AnyValue,
    /// 1 to flatten an AnyValue output (valid only for a Proc whose output is
    /// an AnyValue); 0 to leave the output as-is. A u1 rather than a bool so
    /// the struct is marshallable.
    flatten_anyvalue: u1 = 0,
    /// 1 to drop the do_not_cache mark this apply would inherit from a child
    /// that read a cache mount (see exec_root.ALLOW_NON_HERMETIC). Only the
    /// build composites (a want.build target, a want.plan dep proc) set it:
    /// their result is what the enclosing composite caches, so it must stay
    /// reusable when an unrelated source file changes. The default 0 keeps
    /// every other apply (spore.run, download.checked, a test session)
    /// conservative. A u1 rather than a bool so the struct is marshallable.
    allow_non_hermetic: u1 = 0,
};

/// JobResult is the outcome of a finished child job: the value the op produced
/// (ok) or a marshalled application error (err).
pub const JobResult = union(enum) {
    ok: myc.AnyValue,
    err: myc.AnyValue,
};

/// JobState describes a child job as seen by a VM program: still running, or
/// finished with a result. A job waiting in the queue is reported as running,
/// because it is admitted and not done yet.
pub const JobState = union(enum) {
    running: void,
    done: JobResult,
};

/// SpawnReq is a job port spawn request: the child's resource ceiling plus the
/// plain `sys.Task` Product (task_marshaller never annotates sys.Task),
/// matching build.sp's spawn shape.
pub const SpawnReq = struct {
    budget: sys.Cost,
    task: sys.Task,
};

/// LogReq is the log motor case's payload: which child job's log to read and
/// the stream name (a SmallString, so it needs no store reference).
pub const LogReq = struct {
    job: sys.Ctx.JobHandle,
    name: myccanon.SmallString,
};

/// CacheReq is the payload of the cache motor case: the name of a persistent
/// build cache volume the caller wants a capability port for.
pub const CacheReq = struct {
    name: []const u8,
};

/// JobReq is the job port's motor: what a VM program asks the host to do.
/// `spawn` carries a SpawnReq; `inspect` and `awaitAny` operate on the 32-bit
/// child job index (`sys.Ctx.JobHandle`). `budget` takes no payload and asks for the
/// requesting job's own spawn-time ceiling. `log` reads a child's named log
/// stream (see LogReq). `cache` opens a named persistent cache volume as a
/// port.
pub const JobReq = union(enum) {
    spawn: SpawnReq,
    inspect: sys.Ctx.JobHandle,
    awaitAny: []const sys.Ctx.JobHandle,
    budget: void,
    log: LogReq,
    cache: CacheReq,
};

/// JobResp is the job port's sensor: the host's response. The active case
/// mirrors the request that produced it.
pub const JobResp = union(enum) {
    spawned: sys.Ctx.JobHandle,
    inspected: JobState,
    awaited: sys.Ctx.JobHandle,
    budget: sys.Cost,
    log: myc.AnyValue,
    cache: sys.System.MycPort,
};

/// EvalTask is the input to the mvm.eval op: a type-erased Lazy to evaluate.
/// `prog` is the program and `output_type` the descriptor of the value it
/// produces. Encoding the type with the program keeps the task (and so its
/// cache key) self-contained.
/// This is equivalent to myc.AnyLazy
pub const EvalTask = struct {
    prog: myc.AnyProg,
    output_type: myc.AnyType,
};

pub const OP_APPLY = "mvm.apply";
pub const OP_EVAL = "mvm.eval";

pub const Executor = struct {
    state_dir: std.Io.Dir,
    /// domain is the long-lived translation domain shared by every job this
    /// executor runs: compiled programs stay cached between jobs. It is
    /// created on the first job and released by deinit. It uses the executor's
    /// allocator, not a job's, because it outlives every job.
    domain: ?mvm.Domain = null,
    /// alloc is the executor's (System) allocator, for state that outlives a
    /// job.
    alloc: std.mem.Allocator,
    /// domain_lock serializes the lazy creation in domainGet. Jobs run
    /// concurrently (a test run starts every test before awaiting any), and an
    /// unguarded `if (domain == null)` would let two jobs build a domain and
    /// drop one.
    domain_lock: std.Io.Mutex = .init,
    /// adapter_cache memoizes the generated Proc[AnyValue, AnyValue] adapter
    /// for a (proc, in, out) descriptor set: the adapter program is content-
    /// addressed, so reapplying the same proc across jobs reuses it instead of
    /// rebuilding and re-posting the program. adapter_lock guards the map.
    adapter_cache: std.AutoHashMapUnmanaged(AdapterKey, myc.Proc(myc.AnyValue, myc.AnyValue)) = .empty,
    adapter_lock: std.Io.Mutex = .init,

    pub fn init(state_dir: std.Io.Dir, alloc: std.mem.Allocator) Executor {
        return .{ .state_dir = state_dir, .alloc = alloc };
    }

    /// domainGet returns the shared translation domain, creating it on first
    /// use. It is executor state and outlives the job that first creates it,
    /// so it uses the executor allocator.
    fn domainGet(self: *Executor, jc: *sys.Ctx) !*mvm.Domain {
        self.domain_lock.lockUncancelable(jc.io);
        defer self.domain_lock.unlock(jc.io);
        if (self.domain == null) self.domain = try mvm.Domain.init(jc.io, self.alloc, jc.store);
        return &self.domain.?;
    }

    /// deinit releases the translation domain. The owner (exec/root.zig) is
    /// responsible for calling it before closing state_dir.
    pub fn deinit(self: *Executor) void {
        if (self.domain) |*d| d.deinit();
        self.domain = null;
        self.adapter_cache.deinit(self.alloc);
    }

    pub const op_names = [_][]const u8{
        OP_APPLY,
        OP_EVAL,
        "mvm.identity",
    };

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myccanon.SmallString)) !void {
        _ = io;
        _ = s;
        for (op_names) |name| {
            try out.append(try myccanon.SmallString.init(name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.Ctx, task: sys.Task) !sys.Result {
        // Copy the packed field out before slicing: a pointer into the packed
        // Task cannot coerce to a normal pointer in Zig 0.17.
        const op_name = task.op_name;
        if (std.mem.eql(u8, op_name.str(), "mvm.identity")) {
            return .{ .ok = .{ .value = task.input } };
        }
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{
                .{ "apply", OP_APPLY, ApplyTask },
                .{ "eval", OP_EVAL, EvalTask },
            },
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .apply => |t| apply(self, jc, t),
            .eval => |t| evalOp(self, jc, t),
        };
    }

    /// applyInline runs `proc` (a Proc AnyValue whose In/Out the caller has
    /// already checked) on `input` through this executor's VM, serving port IO
    /// against `jc`. It exposes the in-process apply path (see runProc) to
    /// executors whose ops apply a proc with their own job context instead of
    /// spawning an mvm.apply child (e.g. want.sink). The result is the op-shaped
    /// Result; a caller that must not be cached sets do_not_cache on it.
    pub fn applyInline(self: *Executor, jc: *sys.Ctx, proc: myc.AnyValue, input: myc.AnyValue, flatten: u1) !sys.Result {
        return runProc(self, jc, proc, input, flatten, false);
    }
};

/// evalOp runs the VM on a type-erased Lazy and returns the value it produced
/// as an AnyValue. Ports are not set up, so a lazy that interacts faults like
/// doEval's IONotSetup. It reuses the executor's shared Domain, so every eval
/// (constant folds are the common case) shares one compiled-program cache;
/// `mvm.doEvalAny` would build a fresh Translator for each one.
fn evalOp(self: *Executor, jc: *sys.Ctx, t: EvalTask) !sys.Result {
    const lazy = myc.AnyLazy{ .prog = t.prog, .out = t.output_type };
    const domain = try self.domainGet(jc);
    var vm = mvm.VM.init(domain.*, jc.allocator, jc.store);
    defer vm.deinit();
    try vm.setEvalAny(lazy);

    const budget = mvm.Cost{ .steps = std.math.maxInt(u64) };
    while (vm.status == .RUNNING) try vm.run(jc.io, budget);
    if (vm.status == .IO) return error.IONotSetup;
    if (vm.status == .FAULT) return error.Faulted;
    return .{ .ok = .{ .value = try vm.outputAny(jc.io, lazy.out) } };
}

/// apply runs the mycelium VM on `t.main` (a Proc given as an AnyValue) with
/// `t.input` as its argument. Ports resolve through the job's system (see
/// serveIO), so `interact` can spawn sub-jobs.
fn apply(self: *Executor, jc: *sys.Ctx, t: ApplyTask) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();

    // `main` must be a Proc value; its type descriptor carries the Proc's
    // In/Out types.
    if (t.main._type.type2.code != .PROC) return error.NotAProc;
    var ht = try myc.ManagedType.init(io, jc.allocator, ro, t.main._type);
    defer ht.deinit();
    const pd = switch (ht.x) {
        .proc => |p| p,
        else => return error.NotAProc,
    };
    const in_at = pd.in;
    const out_at = pd.out;

    // flatten_anyvalue is only meaningful for a Proc whose output is an
    // AnyValue; fail immediately otherwise.
    if (t.flatten_anyvalue == 1 and out_at.type2 != myc.Type2.AnyValue) return error.FlattenRequiresAnyValueOutput;

    // The input's descriptor must match the Proc's declared input type. A Proc
    // whose input is an AnyValue accepts any marshalled value (it is used as
    // the argument directly).
    if (in_at.type2 != myc.Type2.AnyValue and !sameType(t.input._type, in_at)) return error.InputTypeMismatch;

    return runProc(self, jc, t.main, t.input, t.flatten_anyvalue, t.allow_non_hermetic == 1);
}

/// AdapterConsts accumulates the data-section constants of a generated
/// adapter program. It mirrors spore codegen's constant pool (addConst /
/// buildConstProduct) for the handful of constants the adapter needs, so the
/// adapter can be built here without exporting codegen internals.
const AdapterConsts = struct {
    const Field = struct {
        bytes: []u8,
        at: myc.AnyType,
    };

    fields: std.ArrayListUnmanaged(Field) = .empty,

    fn deinit(self: *AdapterConsts, alloc: std.mem.Allocator) void {
        for (self.fields.items) |f| alloc.free(f.bytes);
        self.fields.deinit(alloc);
    }

    /// add records a constant and returns the node that reads it back out of
    /// the program's data product.
    fn add(self: *AdapterConsts, alloc: std.mem.Allocator, pb: *myc.Builder, bytes: []const u8, at: myc.AnyType) !myc.Builder.Node {
        const owned = try alloc.dupe(u8, bytes);
        errdefer alloc.free(owned);
        try self.fields.append(alloc, .{ .bytes = owned, .at = at });
        const dn = try pb.data();
        return pb.field(dn, try pb.indexConst(@intCast(self.fields.items.len - 1)));
    }

    /// finish packs the recorded constants into the data product and posts it,
    /// keyed by its own descriptor cid when the product carries refs.
    fn finish(self: *AdapterConsts, io: std.Io, reads: stores.RO, wo: stores.WO, alloc: std.mem.Allocator) !myc.AnyValue {
        const n = self.fields.items.len;
        const tys = try alloc.allocWithOptions(myc.AnyType, n, std.mem.Alignment.@"1", null);
        defer alloc.free(tys);
        const sizes = try alloc.alloc(myc.Size, n);
        defer alloc.free(sizes);
        var total_bits: myc.Size = 0;
        for (self.fields.items, 0..) |f, i| {
            tys[i] = f.at;
            var ht = try myc.ManagedType.init(io, alloc, reads, f.at);
            defer ht.deinit();
            sizes[i] = try ht.x.sizeOf(io, alloc, reads);
            total_bits += sizes[i];
        }
        const prod_at = try myc.AnyType.initDyn(io, wo, .{ .product = tys });
        const value = try alloc.alloc(u8, @max(@as(usize, (total_bits + 7) / 8), 1));
        defer alloc.free(value);
        @memset(value, 0);
        var bit_off: myc.Size = 0;
        for (self.fields.items, 0..) |f, i| {
            writeBitsAt(value, bit_off, sizes[i], f.bytes);
            bit_off += sizes[i];
        }
        var ht = try myc.ManagedType.init(io, alloc, reads, prod_at);
        defer ht.deinit();
        const key: stores.CID = if (try ht.x.containsRefs(io, alloc, reads)) prod_at.ref.cid else 0;
        const cid = try wo.post(io, key, value);
        return .{ .ref = .{ .cid = cid }, ._type = prod_at };
    }
};

/// writeBitsAt copies len bits from src into dst at bit_off, least
/// significant bit first, leaving dst's other bits unchanged.
fn writeBitsAt(dst: []u8, bit_off: u64, len: u64, src: []const u8) void {
    var i: u64 = 0;
    while (i < len) : (i += 1) {
        const d = bit_off + i;
        const bit: u8 = if (i / 8 < src.len) (src[@intCast(i / 8)] >> @intCast(i % 8)) & 1 else 0;
        const mask = @as(u8, 1) << @intCast(d % 8);
        if (bit != 0) dst[@intCast(d / 8)] |= mask else dst[@intCast(d / 8)] &= ~mask;
    }
}

/// AdapterKey identifies a generated adapter: the proc it wraps and the
/// input/output descriptors it compiles under, all content-addressed.
const AdapterKey = struct {
    proc: stores.CID,
    in: stores.CID,
    out: stores.CID,
};

/// buildAdapter generates a Proc[AnyValue, AnyValue] adapter around `proc`:
/// it unwraps the AnyValue input to the proc's input type `in_at`, applies
/// the proc, and returns the result as an AnyValue (boxing a concretely typed
/// result, passing an AnyValue result through). The program depends only on
/// (proc, in_at, out_at), so the translator caches it across jobs; mkproc
/// re-analyzes the inner proc under the same descriptors, so a mismatch is a
/// mycelium type error rather than a VM special case.
fn buildAdapter(io: std.Io, reads: stores.RO, wo: stores.WO, alloc: std.mem.Allocator, proc: myc.AnyValue, in_at: myc.AnyType, out_at: myc.AnyType) !myc.Proc(myc.AnyValue, myc.AnyValue) {
    const pb = try alloc.create(myc.Builder);
    defer alloc.destroy(pb);
    pb.* = myc.Builder.init(alloc);
    defer pb.deinit();

    var consts: AdapterConsts = .{};
    defer consts.deinit(alloc);

    // The proc value is the AnyProg it runs; its constant is typed by the
    // proc type so mkproc compiles it under the input/output descriptors.
    var prog_buf: [myc.ANY_PROG_BITS / 8]u8 = undefined;
    const got = try reads.get(io, proc.ref.cid, &prog_buf);
    if (got != prog_buf.len) return error.ShortRead;
    const proc_at = try myc.AnyType.initDyn(io, wo, .{ .proc = .{ .in = in_at, .out = out_at } });
    const proc_node = try consts.add(alloc, pb, &prog_buf, proc_at);

    // The argument: a proc whose input is AnyValue consumes the cell itself;
    // any other input is unwrapped to in_at and loaded. The type operand is a
    // descriptor constant: the AnyType value itself, so the analyzer resolves
    // it with staticType (an exemplar would be rejected as a value).
    const input_node = try pb.input();
    const any_type_at = try myc.AnyType.initDyn(io, wo, .{ .any_type = .{} });
    const arg = if (in_at.type2 == myc.Type2.AnyValue) input_node else blk: {
        var in_box = in_at;
        const in_desc = try consts.add(alloc, pb, myc.asBytes(myc.AnyType, &in_box), any_type_at);
        break :blk try pb.unwrap(in_desc, input_node);
    };

    // The result: box a concretely typed result into an AnyValue cell; an
    // AnyValue result is already a cell and passes through. The AnyType
    // operand names the value's type; MAKE_ANYVALUE resolves it at compile
    // time, so materializing the descriptor ref directly (which would make
    // the call-graph walker read a descriptor blob as a value) is avoided.
    const applied = try pb.apply(proc_node, arg);
    const body: myc.Builder.Node = if (out_at.type2 == myc.Type2.AnyValue) applied else blk: {
        const ref_v = try pb.postRef(applied);
        var out_box = out_at;
        const out_desc = try consts.add(alloc, pb, myc.asBytes(myc.AnyType, &out_box), any_type_at);
        break :blk try pb.makeAnyValue(ref_v, out_desc);
    };
    if (body != pb.len() - 1) _ = try pb.identity(body);

    pb.setData(try consts.finish(io, reads, wo, alloc));
    return pb.flushProc(myc.AnyValue, myc.AnyValue, io, wo);
}

/// adapterGet returns the cached adapter for (proc, in_at, out_at), building
/// and posting it on first use. The adapter program is content-addressed, so
/// the cached value is valid wherever the trusted store is. Building runs
/// outside the lock; a race computes the same adapter twice.
fn adapterGet(self: *Executor, jc: *sys.Ctx, reads: stores.RO, proc: myc.AnyValue, in_at: myc.AnyType, out_at: myc.AnyType) !myc.Proc(myc.AnyValue, myc.AnyValue) {
    const key = AdapterKey{ .proc = proc.ref.cid, .in = in_at.ref.cid, .out = out_at.ref.cid };
    self.adapter_lock.lockUncancelable(jc.io);
    if (self.adapter_cache.get(key)) |a| {
        self.adapter_lock.unlock(jc.io);
        return a;
    }
    self.adapter_lock.unlock(jc.io);

    const a = try buildAdapter(jc.io, reads, jc.store.wo(), jc.allocator, proc, in_at, out_at);

    self.adapter_lock.lockUncancelable(jc.io);
    defer self.adapter_lock.unlock(jc.io);
    const gop = self.adapter_cache.getOrPut(self.alloc, key) catch return a;
    if (gop.found_existing) return gop.value_ptr.*;
    gop.value_ptr.* = a;
    return a;
}

/// runProc boots the VM on `proc` (a Proc AnyValue whose In/Out have already
/// been type-checked by the caller) with `input` as its argument and runs it
/// to halt. While the program waits on a port, serveIO resolves the request
/// and delivers it to the typed handler. When `flatten` is set (only valid
/// for a Proc whose output is an AnyValue) the result unwraps the inner
/// AnyValue: the Proc's output cell is replaced by the value it references.
fn runProc(self: *Executor, jc: *sys.Ctx, proc: myc.AnyValue, input: myc.AnyValue, flatten: u1, allow_non_hermetic: bool) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();

    // The translation domain outlives the job, so compiled programs stay
    // cached across the jobs this executor runs. Concurrent jobs share it.
    const domain = try self.domainGet(jc);

    // The proc's descriptor carries its declared In. Its Out may be the
    // permissive AnyValue (the Work shape) while the body actually produces a
    // concrete type, so recover the body's result type before generating the
    // adapter: the proc must compile under the type it was written against,
    // and the result must be boxed under that type's descriptor.
    const tr = domain.translator;
    var pt = try myc.ManagedType.init(io, jc.allocator, ro, proc._type);
    defer pt.deinit();
    const pd = switch (pt.x) {
        .proc => |p| p,
        else => return error.NotAProc,
    };
    const prog = try myc.load(myc.AnyProg, io, ro, .{ .cid = proc.ref.cid });
    // The body-output probe is memoized per (prog, in, fallback): repeated
    // applies of the same proc reuse it (see Translator.bodyOutCached).
    const out_at = tr.bodyOutCached(prog, pd.in, pd.out, jc.store.wo()) catch pd.out;

    // Descriptors found by analysis live in the translator's shared analyzer
    // store; read through it and the job store while building the adapter.
    var read_chain = [2]stores.RO{ ro, tr.memRO() };
    const chain: []const stores.RO = &read_chain;
    const reads = stores.unionRO(&chain);
    const adapter = try adapterGet(self, jc, reads, proc, pd.in, out_at);

    var vm = mvm.VM.init(domain.*, jc.allocator, jc.store);
    defer vm.deinit();
    try vm.setApply(myc.AnyValue, myc.AnyValue, adapter, input);

    // If the program consumed a child result marked do_not_cache (it read a
    // cache mount), this result is do_not_cache too. When the caller is a
    // build composite that opts in (allow_non_hermetic), ALLOW_NON_HERMETIC
    // drops that mark so the apply's result stays cacheable even though
    // something below it used a persistent cache; the leaf cspawn that read
    // the mount is still never cached.
    var do_not_cache = false;
    const budget = mvm.Cost{ .steps = std.math.maxInt(u64) };
    while (true) {
        try vm.run(io, budget);
        if (vm.status != .IO) break;
        try serveIO(&vm, jc, &do_not_cache);
    }
    // A PANIC stops the VM with its payload as the fault value; that payload
    // becomes the job's error (a failing sink hands its child's Failure up
    // instead of surfacing the panic mechanism itself).
    if (vm.status == .FAULT) return .{ .err = vm.fault orelse return error.PanicWithoutPayload };

    var result = try vm.output(myc.AnyValue);

    // flatten (set by the caller for a Proc with an AnyValue output): an
    // erased AnyValue result is loaded once; a concretely typed body already
    // yields the cell the caller expects.
    if (flatten == 1 and out_at.type2 == myc.Type2.AnyValue) {
        result = try myc.load(myc.AnyValue, io, ro, .{ .cid = result.ref.cid });
    }
    return .{ .ok = .{ .value = result, .do_not_cache = do_not_cache and !(allow_non_hermetic and exec_root.ALLOW_NON_HERMETIC) } };
}

/// sameType reports whether two AnyType descriptors name the same type, by
/// their static type code and payload. (Content-address refs are ignored, so
/// the same type re-posted in the store still matches.)
fn sameType(a: myc.AnyType, b: myc.AnyType) bool {
    return a.type2.code == b.type2.code and a.type2.data == b.type2.data;
}

/// makeProcValueAt builds a Proc value (as an AnyValue) with the given input and
/// output type descriptors around `anyprog`, mirroring spore's makeProcValue.
fn makeProcValueAt(io: std.Io, wo: stores.WO, in_at: myc.AnyType, out_at: myc.AnyType, anyprog: myc.AnyProg) !myc.AnyValue {
    const proc_at = try myc.AnyType.init(myc.ProcType, io, wo, .{ .in = in_at, .out = out_at });
    const PT = myc.Proc(anyopaque, anyopaque);
    const val = PT{ .prog = anyprog };
    // The value blob is keyed by the cid of posting the value's type
    // descriptor (values.storeKey), matching the erased sync's recovery.
    const cid = try wo.post(io, proc_at.ref.cid, std.mem.asBytes(&val)[0 .. myc.ANY_PROG_BITS / 8]);
    return .{ ._type = proc_at, .ref = .{ .cid = cid } };
}

/// serveIO services the VM's pending port request: the request token is
/// resolved through the job's system to a capability, which selects the typed
/// handler that receives the motor and produces the sensor.
fn serveIO(vm: *mvm.VM, jc: *sys.Ctx, do_not_cache: *bool) !void {
    const cap = jc.lookupPort(.{ .token = vm.io_state.wait_on }) orelse return error.UnknownPort;
    switch (cap) {
        .sys => {
            var sys_ctx = SysIOCtx{ .jc = jc, .do_not_cache = do_not_cache };
            try vm.serveIOTyped(MarshaledJobReq, MarshaledJobResp, .{ .userdata = &sys_ctx, .ask = askSys });
        },
        .bytes_out => |w| try serveWrite(vm, jc, w),
        .http_client => |client| try http.serve(vm, jc, client),
        // bytes_in stays inert until a payload type is wired for it.
        .bytes_in => try serveInert(vm),
        else => return error.UnsupportedPort,
    }
}

/// serveWrite services stdout/stderr. A (Port Unit Unit) ask is inert; a
/// (Port String Unit) ask writes the string's bytes and acknowledges with
/// Unit.
fn serveWrite(vm: *mvm.VM, jc: *sys.Ctx, writer: *std.Io.Writer) !void {
    if (vm.io_state.motor_bits == 0 and vm.io_state.sensor_bits == 0) return serveInert(vm);
    if (vm.io_state.motor_bits == myc.LIST_BITS and vm.io_state.sensor_bits == 0) {
        var wctx = WriteCtx{ .jc = jc, .writer = writer };
        return vm.serveIOTyped(myc.String, myc.Unit, .{ .userdata = @ptrCast(&wctx), .ask = askWrite });
    }
    return error.UnsupportedPort;
}

/// serveInert acknowledges an inert capability: both motor and sensor are Unit.
fn serveInert(vm: *mvm.VM) !void {
    if (vm.io_state.motor_bits != 0 or vm.io_state.sensor_bits != 0) return error.UnsupportedPort;
    return vm.serveIOTyped(myc.Unit, myc.Unit, .{ .userdata = undefined, .ask = askInert });
}

fn askInert(_: *anyopaque, _: myc.Unit) anyerror!myc.Unit {
    return .{ .data = .{} };
}

const WriteCtx = struct {
    jc: *sys.Ctx,
    writer: *std.Io.Writer,
};

/// askWrite decodes a String motor and writes its bytes, flushing through to
/// the underlying file, then acknowledges with Unit. The String's byte blob
/// was flushed into the job store by the VM before the request.
fn askWrite(ctx: *anyopaque, value: myc.String) anyerror!myc.Unit {
    const wc: *WriteCtx = @ptrCast(@alignCast(ctx));
    var buf: [4096]u8 = undefined;
    const n = try wc.jc.store.get(wc.jc.io, value.ref.cid, &buf);
    if (n != value.len) return error.InvalidLoadSize;
    try wc.writer.writeAll(buf[0..n]);
    try wc.writer.flush();
    return .{ .data = .{} };
}

/// SysIOCtx is the per-apply context for the jobs port: the job's Ctx plus a
/// slot that records whether any child result the program consumed was marked
/// do_not_cache (see Result.Ok.do_not_cache), so the apply's own result can
/// carry the mark.
const SysIOCtx = struct {
    jc: *sys.Ctx,
    do_not_cache: *bool,
};

/// askSys is the typed JobCtx handler: recover the JobReq motor, run the
/// requested job operation (spawn(Task) -> JobID, inspect(JobID) -> JobState,
/// awaitAny(List[JobID]) -> JobID, budget() -> Cost), and marshal the
/// JobResp sensor. The request's value blobs were posted into the job store
/// by the VM, so child jobs can read them directly.
fn askSys(ctx: *anyopaque, motor: MarshaledJobReq) anyerror!MarshaledJobResp {
    const self: *SysIOCtx = @ptrCast(@alignCast(ctx));
    const jc = self.jc;
    const io = jc.io;
    var arena = std.heap.ArenaAllocator.init(jc.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const req = try exec_root.task_marshaller.unmarshal(JobReq, alloc, io, jc.store.ro(), motor);
    const resp: JobResp = switch (req) {
        .spawn => |spawn_req| blk: {
            // The task's refs live in the job store (the VM writes through to
            // it), so the child can read its input without a sync.
            const id = try jc.spawn(spawn_req.task, spawn_req.budget);
            try jc.start(id);
            break :blk .{ .spawned = id };
        },
        .inspect => |id| blk: {
            const info = try jc.inspect(id);
            // A child waiting in a claim is not done yet, so VM programs see
            // it as running: the wasm guest protocol has no queuing state.
            const state: JobState = switch (info.state) {
                .spawned, .running => .running,
                .done => |d| done_blk: {
                    const res = d.result catch |e| return e;
                    const result: JobResult = switch (res) {
                        .ok => |ok| ok_blk: {
                            if (ok.do_not_cache) self.do_not_cache.* = true;
                            break :ok_blk .{ .ok = ok.value };
                        },
                        .err => |v| .{ .err = v },
                    };
                    break :done_blk .{ .done = result };
                },
            };
            break :blk .{ .inspected = state };
        },
        .awaitAny => |ids| .{ .awaited = try jc.awaitAny(ids) },
        // The caller's own spawn-time ceiling, so a child spawned with it
        // inherits the parent's budget unchanged.
        .budget => .{ .budget = jc.budget },
        .log => |l| blk: {
            // Resolve only this job's own children, so the port's access
            // control holds (future reports error.InvalidJobID otherwise).
            const child = (try jc.future(l.job)).job;
            const name = l.name;
            // A job served from the task cache (or deduplicated by
            // single-flight) never ran, so its own log is empty; read the
            // producer recorded on its result instead. computed_by covers both
            // cache hits and single-flight followers; producerFor is a
            // fallback for a cached job whose record lacks it.
            const producer = computedBy(child) orelse
                jc.system().producerFor(alloc, io, child.task);
            const bytes = if (producer) |p|
                try jc.system().collectJobLogs(alloc, io, p, name)
            else blk2: {
                _ = child.flushLog(name);
                break :blk2 try jc.system().collectJobLogs(alloc, io, child.fqid, name);
            };
            // The response carries the bytes boxed as an AnyValue: the VM
            // pools a union's fixed-size cell, and a bare List payload is not
            // a pool representation. The spore API unwraps it back to String.
            break :blk .{ .log = try jc.system().makeAnyValue(myc.String, io, bytes) };
        },
        .cache => |c| blk: {
            const name = c.name;
            try cache_dir.validateCacheName(name);
            // Cache ports are installed by host setup before any job runs. A
            // job can only resolve one of those by name; it must never be able
            // to add a new capability to the System.
            const port = jc.system().findCachePort(name) orelse return error.UnknownPort;
            break :blk .{ .cache = port };
        },
    };
    return try exec_root.task_marshaller.marshal(JobResp, io, jc.store.wo(), resp);
}

/// computedBy returns the producer of this job's cached result, or null when
/// the job computed its own. The producer is the FQJobID the cache stored with
/// the task (Cache.Entry.fqid, surfaced as Result.Ok.computed_by).
fn computedBy(job: *sys.Job) ?sys.FQJobID {
    if (job.done) |d| {
        if (d.result) |res| switch (res) {
            .ok => |ok| return ok.computed_by,
            .err => {},
        } else |_| {}
    } else if (job.done_record) |rec| switch (rec.outcome) {
        .ok => |ok| return ok.computed_by,
        else => {},
    };
    return null;
}

/// spawn marshals an mvm.apply task into `wo` and schedules it as a root job.
pub fn spawn(
    io: std.Io,
    bsys: *sys.System,
    ro: stores.RO,
    wo: stores.WO,
    x: ApplyTask,
) !struct { sys.FQJobID, *sys.Job } {
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_APPLY),
        .input = try exec_root.task_marshaller.makeAnyValue(ApplyTask, io, wo, x),
    };
    return try bsys.spawn(ro, task);
}

test "mvm.apply Task marshals and unmarshals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    // Build a tiny namespace with one entry.
    const entry = NSEntry{
        .key = try myc.String.init(std.testing.io, store.wo(), "x"),
        .value = try zigcelium.makeAnyValue(u8, std.testing.io, store.wo(), @as(u8, 7)),
    };
    var entries = [_]NSEntry{entry};
    const ns = try myccanon.makeNS(std.testing.io, store.wo(), entries[0..]);

    // Build a Proc value referencing an (empty) program.
    var builder = myc.Builder.init(alloc);
    defer builder.deinit();
    // The prog data must be well-formed: a posted Opaque descriptor and a
    // posted (empty) value blob — no zero CIDs.
    const prog_data: myc.AnyValue = .{
        ._type = try myc.AnyType.initDyn(std.testing.io, store.wo(), .{ .opaque_ = .{} }),
        .ref = .{ .cid = try store.wo().post(std.testing.io, 0, &.{}) },
    };
    builder.setData(prog_data);
    const prog = try builder.flush(std.testing.io, store.wo());
    const in_av = try zigcelium.makeAnyValue(NS, std.testing.io, store.wo(), ns);
    const out_av = try zigcelium.makeAnyValue(myc.AnyValue, std.testing.io, store.wo(), in_av);
    const main = try makeProcValueAt(std.testing.io, store.wo(), in_av._type, out_av._type, prog);

    const task = ApplyTask{ .main = main, .input = in_av };
    const av = try exec_root.task_marshaller.makeAnyValue(ApplyTask, std.testing.io, store.wo(), task);
    const got = try exec_root.task_marshaller.unwrapAnyValue(ApplyTask, std.testing.io, alloc, store.ro(), av);

    try std.testing.expectEqual(main.ref.cid, got.main.ref.cid);
    try std.testing.expectEqual(myc.TypeCode.PROC, got.main._type.type2.code);
    // The input is the NS marshalled into an AnyValue (a List).
    try std.testing.expectEqual(myc.TypeCode.LIST, got.input._type.type2.code);
}

test "mvm.eval runs a type-erased lazy and boxes the result" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // A tiny lazy program: evaluate to Byte 0x2A.
    var b = myc.Builder.init(alloc);
    defer b.deinit();
    _ = try b.bitArray(8, 0x2A);
    const prog = try b.flush(io, rw.wo());

    // The lazy's output descriptor, as a caller-compiled Lazy would carry it.
    const out = (try myc.Lazy(u8).syncMType(io, rw.wo())).lazy.out;
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_EVAL),
        .input = try exec_root.task_marshaller.makeAnyValue(EvalTask, io, rw.wo(), .{ .prog = prog, .output_type = out }),
    };

    const spawned = try system.spawn(rw.ro(), task);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const value = try zigcelium.unwrapAnyValue(u8, io, alloc, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 0x2A), value);
}

test "System port: cache resolves only pre-registered ports" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const installed = try system.add_port(.{ .cache = "test-cache" });

    const parent = try testParent(&system);
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }
    var jc = parent.ctx();
    var do_not_cache = false;
    var sys_ctx = SysIOCtx{ .jc = &jc, .do_not_cache = &do_not_cache };

    const req = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .cache = .{ .name = "test-cache" } });
    const resp = try exec_root.task_marshaller.unmarshal(JobResp, alloc, io, rw.ro(), try askSys(@ptrCast(&sys_ctx), req));
    const port = switch (resp) {
        .cache => |p| p,
        else => return error.Unexpected,
    };
    try std.testing.expectEqual(installed.token, port.token);
    const cap = system.get_port(port) orelse return error.UnknownPort;
    try std.testing.expect(std.mem.eql(u8, cap.cache, "test-cache"));

    // A job cannot mint a cache capability that host setup did not install.
    const missing = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .cache = .{ .name = "not-installed" } });
    try std.testing.expectError(error.UnknownPort, askSys(@ptrCast(&sys_ctx), missing));
    try std.testing.expect(system.findCachePort("not-installed") == null);
}

/// testParent builds an unstarted parent Job. System.spawn starts root jobs
/// immediately, and an exiting parent cancels children spawned after it
/// finishes, so the sys port's child-job operations need a parent that stays
/// inert for the test's duration.
fn testParent(system: *sys.System) !*sys.Job {
    const io = system.io;
    const rw = system.store.rw();
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 0)),
    };
    const fqid = sys.FQJobID.init(io);
    const hex = fqid.toString();
    var path_buf: [4 + 32 + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "job/{s}", .{hex[0..]});
    try system.state_dir.createDirPath(io, path);
    const dir = try system.state_dir.openDir(io, path, .{ .iterate = true });
    const parent = try system.alloc.create(sys.Job);
    parent.* = try sys.Job.init(system, null, .initReady(dir), rw.ro(), task, fqid, try sys.hostCost());
    return parent;
}

test "JobCtx port: spawn, awaitAny, inspect, budget" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // An unstarted parent job supplies the Ctx the sys port operations run
    // through.
    const parent = try testParent(&system);
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }
    const parent_budget = try sys.hostCost();

    var jc = parent.ctx();
    var do_not_cache = false;
    var sys_ctx = SysIOCtx{ .jc = &jc, .do_not_cache = &do_not_cache };

    // The task the port spawns: mvm.identity returns its input (42).
    const child_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 42)),
    };

    // spawn(Task) -> JobID. Requests are marshaled into the job store, as the
    // VM's ASK leaves them for the typed handler, and responses are unmarshaled
    // from the same store.
    const req_spawn = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .spawn = .{ .budget = try sys.hostCost(), .task = child_task } });
    const resp_spawn = try exec_root.task_marshaller.unmarshal(JobResp, alloc, io, rw.ro(), try askSys(@ptrCast(&sys_ctx), req_spawn));
    const id = switch (resp_spawn) {
        .spawned => |x| x,
        else => return error.Unexpected,
    };

    // awaitAny([JobID]) -> JobID
    const ids = [_]sys.Ctx.JobHandle{id};
    const req_await = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .awaitAny = ids[0..] });
    const resp_await = try exec_root.task_marshaller.unmarshal(JobResp, alloc, io, rw.ro(), try askSys(@ptrCast(&sys_ctx), req_await));
    const id2 = switch (resp_await) {
        .awaited => |x| x,
        else => return error.Unexpected,
    };
    try std.testing.expectEqual(id, id2);

    // inspect(JobID) -> JobState.done(ok(42))
    const req_inspect = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .inspect = id2 });
    const resp_inspect = try exec_root.task_marshaller.unmarshal(JobResp, alloc, io, rw.ro(), try askSys(@ptrCast(&sys_ctx), req_inspect));
    const state = switch (resp_inspect) {
        .inspected => |s| s,
        else => return error.Unexpected,
    };
    const result = switch (state) {
        .done => |d| d,
        .running => return error.Unexpected,
    };
    const ok = switch (result) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };
    const value = try zigcelium.unwrapAnyValue(u8, io, alloc, rw.ro(), ok);
    try std.testing.expectEqual(@as(u8, 42), value);

    // budget() -> Cost: the requesting job's own spawn-time ceiling, the
    // value a spore caller passes straight back to spawn to propagate it down.
    const req_budget = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .budget = {} });
    const resp_budget = try exec_root.task_marshaller.unmarshal(JobResp, alloc, io, rw.ro(), try askSys(@ptrCast(&sys_ctx), req_budget));
    const got_budget = switch (resp_budget) {
        .budget => |l| l,
        else => return error.Unexpected,
    };
    try std.testing.expectEqual(parent_budget.memory, got_budget.memory);
    try std.testing.expectEqual(parent_budget.cpu, got_budget.cpu);
    try std.testing.expectEqual(parent_budget.timeout, got_budget.timeout);
}

/// expectJobLog sends a `.log` request for one stream through the sys port and
/// asserts the decoded bytes equal `want`.
fn expectJobLog(
    alloc: std.mem.Allocator,
    sys_ctx: *SysIOCtx,
    io: std.Io,
    rw: stores.RW,
    id: sys.Ctx.JobHandle,
    name: []const u8,
    want: []const u8,
) !void {
    const lname = try myccanon.SmallString.init(name);
    const req = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .log = .{ .job = id, .name = lname } });
    const resp = try exec_root.task_marshaller.unmarshal(JobResp, alloc, io, rw.ro(), try askSys(@ptrCast(sys_ctx), req));
    const av = switch (resp) {
        .log => |x| x,
        else => return error.Unexpected,
    };
    const s = try zigcelium.unwrapAnyValue(myc.String, io, alloc, rw.ro(), av);
    var buf: [256]u8 = undefined;
    const n = try myc.readString(io, rw.ro(), s, &buf);
    try std.testing.expectEqualStrings(want, buf[0..n]);
}

test "JobCtx port: log reads a child stream, the empty string, and a cached producer" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const parent = try testParent(&system);
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }

    var jc = parent.ctx();
    var do_not_cache = false;
    var sys_ctx = SysIOCtx{ .jc = &jc, .do_not_cache = &do_not_cache };

    const child_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 7)),
    };
    const req_spawn = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .spawn = .{ .budget = try sys.hostCost(), .task = child_task } });
    const resp_spawn = try exec_root.task_marshaller.unmarshal(JobResp, alloc, io, rw.ro(), try askSys(@ptrCast(&sys_ctx), req_spawn));
    const id = switch (resp_spawn) {
        .spawned => |x| x,
        else => return error.Unexpected,
    };
    const child = try parent.getChild(id);
    _ = try child.await();

    // Write the two streams directly, as a container's fds would.
    const out = child.openLog(sys.logName("stdout"));
    try out.file_writer.interface.writeAll("OUT-LINE\n");
    try out.file_writer.flush();
    const err = child.openLog(sys.logName("stderr"));
    try err.file_writer.interface.writeAll("ERR-LINE\n");
    try err.file_writer.flush();

    try expectJobLog(alloc, &sys_ctx, io, rw, id, "stdout", "OUT-LINE\n");
    try expectJobLog(alloc, &sys_ctx, io, rw, id, "stderr", "ERR-LINE\n");
    // A stream that was never written reads as the empty string.
    try expectJobLog(alloc, &sys_ctx, io, rw, id, "console", "");

    // Spawning the identical task again is a cache hit: the second child's
    // result names the first as its producer, and the log read follows it.
    const req_spawn2 = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .spawn = .{ .budget = try sys.hostCost(), .task = child_task } });
    const resp_spawn2 = try exec_root.task_marshaller.unmarshal(JobResp, alloc, io, rw.ro(), try askSys(@ptrCast(&sys_ctx), req_spawn2));
    const id2 = switch (resp_spawn2) {
        .spawned => |x| x,
        else => return error.Unexpected,
    };
    const child2 = try parent.getChild(id2);
    _ = try child2.await();
    const done = switch (child2.info().state) {
        .done => |d| d,
        else => return error.Unexpected,
    };
    const ok = try done.result;
    try std.testing.expectEqual(child.fqid, ok.ok.computed_by.?);
    try expectJobLog(alloc, &sys_ctx, io, rw, id2, "stdout", "OUT-LINE\n");
}

test "serveIO writes stdout strings and is inert on Unit ports" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var out_file = try tmp.dir.createFile(std.testing.io, "out.txt", .{ .truncate = true });
    defer out_file.close(std.testing.io);

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // The stdout port borrows the file interface created here; the test frame
    // owns both, so they stay alive (and unmoved) for the whole test.
    var out_buf: [4096]u8 = undefined;
    var out_writer = std.Io.File.Writer.init(out_file, io, &out_buf);
    const stdout_port = try system.add_port(.{ .bytes_out = &out_writer.interface });

    // A parent job supplies the Ctx serveIO resolves capabilities through.
    const parent_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 0)),
    };
    var jc = (try system.spawn(rw.ro(), parent_task))[1].ctx();
    var do_not_cache = false;

    var domain = try mvm.Domain.init(io, alloc, rw);
    defer domain.deinit();
    var vm = mvm.VM.init(domain, alloc, rw);
    defer vm.deinit();
    // Deinit reads next.handle when the VM is not RESET; this test drives the
    // IO state directly, so keep the continuation inert.
    vm.next.handle = null;

    // Prime the VM as the ASK instruction leaves it: a String (LIST entry)
    // motor on the stack for the stdout port, waiting for IO.
    var items: std.ArrayList(u8) = .empty;
    try items.appendSlice(alloc, "hi-out\n");
    const slot = try vm.values.lists.create(alloc, .{ .items = items, .elem_bits = 8 });
    try vm.push(slot);
    vm.status = .IO;
    vm.io_state = .{ .wait_on = stdout_port.token, .motor_bits = myc.LIST_BITS, .sensor_bits = 0 };
    try serveIO(&vm, &jc, &do_not_cache);
    try std.testing.expectEqual(mvm.Status.RUNNING, vm.status);
    _ = try vm.popT(myc.Unit);

    // A (Port Unit Unit) ask on the same port is inert: it succeeds with Unit
    // and writes nothing.
    try vm.push(0);
    vm.status = .IO;
    vm.io_state = .{ .wait_on = stdout_port.token, .motor_bits = 0, .sensor_bits = 0 };
    try serveIO(&vm, &jc, &do_not_cache);
    try std.testing.expectEqual(mvm.Status.RUNNING, vm.status);
    _ = try vm.popT(myc.Unit);

    // An unknown token is rejected.
    vm.status = .IO;
    vm.io_state = .{ .wait_on = 0xdead, .motor_bits = 0, .sensor_bits = 0 };
    try std.testing.expectError(error.UnknownPort, serveIO(&vm, &jc, &do_not_cache));
    vm.status = .RESET;

    // The String was written through and flushed.
    var buf: [64]u8 = undefined;
    const written = try tmp.dir.readFile(io, "out.txt", &buf);
    try std.testing.expectEqualStrings("hi-out\n", written);
}

/// httpServeClient runs one request through serveIO and returns the response.
/// The VM is primed exactly as the ASK instruction leaves it: a marshaled
/// ClientReq motor on the stack for the client port, waiting for IO.
fn httpServeClient(system: *sys.System, vm: *mvm.VM, jc: *sys.Ctx, port: sys.System.MycPort, req: http.ClientReq) !http.ClientResp {
    const io = std.testing.io;
    const rw = system.store.rw();
    const alloc = std.testing.allocator;
    var do_not_cache = false;

    const Motor = exec_root.task_marshaller.typeOfMarshal(http.ClientReq);
    const Sensor = exec_root.task_marshaller.typeOfMarshal(http.ClientResp);
    const motor = try exec_root.task_marshaller.marshal(http.ClientReq, io, rw.wo(), req);
    try vm.pushT(Motor, motor);
    vm.status = .IO;
    vm.io_state = .{
        .wait_on = port.token,
        .motor_bits = @bitSizeOf(Motor),
        .sensor_bits = @bitSizeOf(Sensor),
    };
    try serveIO(vm, jc, &do_not_cache);
    try std.testing.expectEqual(mvm.Status.RUNNING, vm.status);

    const sensor = try vm.popT(Sensor);
    const resp = try exec_root.task_marshaller.unmarshal(http.ClientResp, alloc, io, rw.ro(), sensor);
    vm.status = .RESET;
    return resp;
}

test "serveIO serves an http client port" {
    const mock = @import("../io/http_mock.zig");

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // A loopback server answers every path with "pong". The client allows
    // only the server's origin, so the request URL is the only host reachable.
    var server = try mock.MockServer.init(alloc, io, "127.0.0.1", "pong");
    defer server.deinit();
    try server.start();

    var std_http = std.http.Client{ .allocator = alloc, .io = io };
    defer std_http.deinit();
    var client = sys.HTTPClient{ .client = &std_http, .prefixes = &.{server.base_host}, .headers = &.{} };
    const port = try system.add_port(.{ .http_client = &client });
    defer system.drop_port(port);

    // A parent job supplies the Ctx serveIO resolves capabilities through.
    const parent_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, system.store.rw().wo(), @as(u8, 0)),
    };
    var jc = (try system.spawn(system.store.rw().ro(), parent_task))[1].ctx();

    var domain = try mvm.Domain.init(io, alloc, system.store.rw());
    defer domain.deinit();
    var vm = mvm.VM.init(domain, alloc, system.store.rw());
    defer vm.deinit();
    vm.next.handle = null;

    const resp = try httpServeClient(&system, &vm, &jc, port, .{ .ReqString = .{
        .url = server.base_host,
        .method = .GET,
        .path = "/hello",
        .headers = &.{},
        .body = "",
    } });
    switch (resp) {
        .RespString => |r| {
            defer r.deinit(alloc);
            try std.testing.expectEqual(@as(u16, 200), r.status);
            try std.testing.expectEqualStrings("pong", r.body);
            try std.testing.expect(r.headers.len > 0);
        },
        else => return error.UnexpectedResponse,
    }
}

test "serveIO reads an FS request body from the store" {
    const mock = @import("../io/http_mock.zig");
    const wantfs = @import("wantfs");

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const rw = system.store.rw();

    var server = try mock.MockServer.init(alloc, io, "127.0.0.1", "pong");
    defer server.deinit();
    try server.start();

    var std_http = std.http.Client{ .allocator = alloc, .io = io };
    defer std_http.deinit();
    var client = sys.HTTPClient{ .client = &std_http, .prefixes = &.{server.base_host}, .headers = &.{} };
    const port = try system.add_port(.{ .http_client = &client });
    defer system.drop_port(port);

    // A flat single-file segment: the root file (path "") is the upload body.
    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.putFile(io, "", 0o100644, "asset-bytes");
    const seg = try (try w.flush(io)).clone(alloc);
    defer seg.deinit(alloc);

    const parent_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 0)),
    };
    var jc = (try system.spawn(rw.ro(), parent_task))[1].ctx();

    var domain = try mvm.Domain.init(io, alloc, rw);
    defer domain.deinit();
    var vm = mvm.VM.init(domain, alloc, rw);
    defer vm.deinit();
    vm.next.handle = null;

    // The mock answers non-GET methods with 405 and an empty body; reaching
    // that response proves the FS body was read and the request was sent.
    const resp = try httpServeClient(&system, &vm, &jc, port, .{ .ReqFS = .{
        .url = server.base_host,
        .method = .POST,
        .path = "/upload",
        .headers = &.{},
        .fs = seg,
    } });
    switch (resp) {
        .RespString => |r| {
            defer r.deinit(alloc);
            try std.testing.expectEqual(@as(u16, 405), r.status);
            try std.testing.expectEqualStrings("", r.body);
        },
        else => return error.UnexpectedResponse,
    }
}

test "serveIO decodes a JSON response into the supplied type" {
    const mock = @import("../io/http_mock.zig");
    const JsonResp = struct { id: u64, name: []const u8 };

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const rw = system.store.rw();

    var server = try mock.MockServer.init(alloc, io, "127.0.0.1", "{\"id\":42,\"name\":\"hello\"}");
    defer server.deinit();
    try server.start();

    var std_http = std.http.Client{ .allocator = alloc, .io = io };
    defer std_http.deinit();
    var client = sys.HTTPClient{ .client = &std_http, .prefixes = &.{server.base_host}, .headers = &.{} };
    const port = try system.add_port(.{ .http_client = &client });
    defer system.drop_port(port);

    const parent_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 0)),
    };
    var jc = (try system.spawn(rw.ro(), parent_task))[1].ctx();

    var domain = try mvm.Domain.init(io, alloc, rw);
    defer domain.deinit();
    var vm = mvm.VM.init(domain, alloc, rw);
    defer vm.deinit();
    vm.next.handle = null;

    const out_at = try zigcelium.deriveAnyType(exec_root.task_marshaller.typeOfMarshal(JsonResp), io, rw.wo());
    const resp = try httpServeClient(&system, &vm, &jc, port, .{ .StringJSON = .{
        .url = server.base_host,
        .method = .GET,
        .path = "/json",
        .headers = &.{},
        .body = "",
        .out_type = out_at,
    } });
    switch (resp) {
        .JSONResult => |res| switch (res) {
            .ok => |av| {
                const got = try exec_root.task_marshaller.unwrapAnyValue(JsonResp, io, alloc, rw.ro(), av);
                defer alloc.free(got.name);
                try std.testing.expectEqual(@as(u64, 42), got.id);
                try std.testing.expectEqualStrings("hello", got.name);
            },
            .err => return error.JsonDecodeFailed,
        },
        else => return error.UnexpectedResponse,
    }
}

test "serveIO decodes an FS-body JSON request" {
    const mock = @import("../io/http_mock.zig");
    const wantfs = @import("wantfs");
    const JsonResp = struct { id: u64, name: []const u8 };

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const rw = system.store.rw();

    var server = try mock.MockServer.init(alloc, io, "127.0.0.1", "{\"id\":7,\"name\":\"asset\"}");
    defer server.deinit();
    try server.start();

    var std_http = std.http.Client{ .allocator = alloc, .io = io };
    defer std_http.deinit();
    var client = sys.HTTPClient{ .client = &std_http, .prefixes = &.{server.base_host}, .headers = &.{} };
    const port = try system.add_port(.{ .http_client = &client });
    defer system.drop_port(port);

    // An empty single-file segment: GET takes no body, so the mock can answer
    // with its JSON content while the FS body is still read and sent.
    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.putFile(io, "", 0o100644, "");
    const seg = try (try w.flush(io)).clone(alloc);
    defer seg.deinit(alloc);

    const parent_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 0)),
    };
    var jc = (try system.spawn(rw.ro(), parent_task))[1].ctx();

    var domain = try mvm.Domain.init(io, alloc, rw);
    defer domain.deinit();
    var vm = mvm.VM.init(domain, alloc, rw);
    defer vm.deinit();
    vm.next.handle = null;

    // The mock answers every GET with its JSON content, so this exercises the
    // FS-body read and the JSON decode together.
    const out_at = try zigcelium.deriveAnyType(exec_root.task_marshaller.typeOfMarshal(JsonResp), io, rw.wo());
    const resp = try httpServeClient(&system, &vm, &jc, port, .{ .FSJSON = .{
        .url = server.base_host,
        .method = .GET,
        .path = "/asset",
        .headers = &.{},
        .fs = seg,
        .out_type = out_at,
    } });
    switch (resp) {
        .JSONResult => |res| switch (res) {
            .ok => |av| {
                const got = try exec_root.task_marshaller.unwrapAnyValue(JsonResp, io, alloc, rw.ro(), av);
                defer alloc.free(got.name);
                try std.testing.expectEqual(@as(u64, 7), got.id);
                try std.testing.expectEqualStrings("asset", got.name);
            },
            .err => return error.JsonDecodeFailed,
        },
        else => return error.UnexpectedResponse,
    }
}

test "serveIO decodes a JSON array of structs" {
    const mock = @import("../io/http_mock.zig");
    const JsonItem = struct { id: u64, name: []const u8 };

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const rw = system.store.rw();

    var server = try mock.MockServer.init(alloc, io, "127.0.0.1", "[{\"id\":1,\"name\":\"a\"},{\"id\":2,\"name\":\"b\"}]");
    defer server.deinit();
    try server.start();

    var std_http = std.http.Client{ .allocator = alloc, .io = io };
    defer std_http.deinit();
    var client = sys.HTTPClient{ .client = &std_http, .prefixes = &.{server.base_host}, .headers = &.{} };
    const port = try system.add_port(.{ .http_client = &client });
    defer system.drop_port(port);

    const parent_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 0)),
    };
    var jc = (try system.spawn(rw.ro(), parent_task))[1].ctx();

    var domain = try mvm.Domain.init(io, alloc, rw);
    defer domain.deinit();
    var vm = mvm.VM.init(domain, alloc, rw);
    defer vm.deinit();
    vm.next.handle = null;

    const out_at = try zigcelium.deriveAnyType(exec_root.task_marshaller.typeOfMarshal([]const JsonItem), io, rw.wo());
    const resp = try httpServeClient(&system, &vm, &jc, port, .{ .StringJSON = .{
        .url = server.base_host,
        .method = .GET,
        .path = "/list",
        .headers = &.{},
        .body = "",
        .out_type = out_at,
    } });
    switch (resp) {
        .JSONResult => |res| switch (res) {
            .ok => |av| {
                const got = try exec_root.task_marshaller.unwrapAnyValue([]const JsonItem, io, alloc, rw.ro(), av);
                defer {
                    for (got) |item| alloc.free(item.name);
                    alloc.free(got);
                }
                try std.testing.expectEqual(@as(usize, 2), got.len);
                try std.testing.expectEqual(@as(u64, 1), got[0].id);
                try std.testing.expectEqualStrings("a", got[0].name);
                try std.testing.expectEqual(@as(u64, 2), got[1].id);
                try std.testing.expectEqualStrings("b", got[1].name);
            },
            .err => return error.JsonDecodeFailed,
        },
        else => return error.UnexpectedResponse,
    }
}
