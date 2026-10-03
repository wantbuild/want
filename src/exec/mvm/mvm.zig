const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const mvm = @import("mvm");

/// The marshaled JobReq/JobResp the sys port carries: the spore-side
/// (Port JobReq JobResp) descriptor names exactly these shapes.
const MarshaledJobReq = exec_root.task_marshaller.typeOfMarshal(JobReq);
const MarshaledJobResp = exec_root.task_marshaller.typeOfMarshal(JobResp);

/// NSEntry maps a symbol in a namespace to its value.
pub const NSEntry = zigcelium.assertType(struct {
    key: myc.String,
    value: myc.AnyValue,
});

/// ns_marshaller keeps the namespace boundary types plain: NSEntry marshals
/// as a plain Product so it matches the spore stdlib's ns.NS
/// (`(#List (#Product String AnyValue))`) exactly. The annotate-always
/// default would wrap entries in a Distinct mark the spore side does not
/// declare.
pub const ns_marshaller: zigcelium.Marshaller = .{ .do_not_annotate = &.{NSEntry} };

/// NS is a marshallable namespace: a list of key/value entries, the same
/// representation the spore Session produces.
pub const NS = myc.List(ns_marshaller.typeOfMarshal(NSEntry));

pub const Task = struct {
    /// main is a mycelium.Proc[NS, AnyValue]
    main: myc.Proc(myc.String, myc.AnyValue),
    /// env is used to specify the env that is passed to the mvm.
    env: NS,
};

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
    limits: sys.Resources,
    task: sys.Task,
};

/// JobReq is the job port's motor: what a VM program asks the host to do.
/// `spawn` carries a SpawnReq; `inspect` and `awaitAny` operate on the 32-bit
/// child job index (`sys.Ctx.JobID`). `limits` takes no payload and asks for the
/// requesting job's own spawn-time ceiling.
pub const JobReq = union(enum) {
    spawn: SpawnReq,
    inspect: sys.Ctx.JobID,
    awaitAny: []const sys.Ctx.JobID,
    limits: void,
};

/// JobResp is the job port's sensor: the host's response. The active case
/// mirrors the request that produced it.
pub const JobResp = union(enum) {
    spawned: sys.Ctx.JobID,
    inspected: JobState,
    awaited: sys.Ctx.JobID,
    limits: sys.Resources,
};

pub const OP_RUN = "mvm.run";

pub const Executor = struct {
    state_dir: std.Io.Dir,
    /// domain is the long-lived translation domain shared by every job this
    /// executor runs: compiled programs stay cached between jobs. It is
    /// created on the first job and released by deinit.
    domain: ?mvm.Domain = null,
    /// domain_lock serializes the lazy creation in domainGet. Jobs run
    /// concurrently (a test run starts every test before awaiting any), and an
    /// unguarded `if (domain == null)` would let two jobs build a domain and
    /// drop one.
    domain_lock: std.Io.Mutex = .init,

    pub fn init(state_dir: std.Io.Dir) Executor {
        return .{ .state_dir = state_dir };
    }

    /// domainGet returns the shared translation domain, creating it on first
    /// use. Every job of one executor has the same system store and allocator,
    /// so whichever job wins the race builds the domain on everyone's behalf.
    fn domainGet(self: *Executor, jc: *sys.Ctx) !*mvm.Domain {
        self.domain_lock.lockUncancelable(jc.io);
        defer self.domain_lock.unlock(jc.io);
        if (self.domain == null) self.domain = try mvm.Domain.init(jc.io, jc.allocator, jc.store);
        return &self.domain.?;
    }

    /// deinit releases the translation domain. The owner (exec/root.zig) is
    /// responsible for calling it before closing state_dir.
    pub fn deinit(self: *Executor) void {
        if (self.domain) |*d| d.deinit();
        self.domain = null;
    }

    pub const op_names = [_][]const u8{
        OP_RUN,
        "mvm.identity",
        "mvm.apply",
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
                .{ "run", OP_RUN, RunTask },
                .{ "apply", "mvm.apply", ApplyTask },
            },
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .run => |t| run(self, jc, t),
            .apply => |t| apply(self, jc, t),
        };
    }
};

/// RunTask is the input to the mvm.run op: a Proc (as an AnyValue) applied
/// to `env`, the namespace it runs against (e.g. a build context: the
/// well-known ports plus the target's input tree). Both fields are
/// pre-marshalled values so their descriptors are carried exactly: the
/// build driver builds the env with the canonical ns.NS descriptor and the
/// main proc with its compiled Proc descriptor. When the Proc's declared
/// output is AnyValue (a build do proc's is: `Proc build.Ctx build.FS`
/// compiles against the permissive Work shape), the op returns the value
/// the output cell references directly rather than wrapping it a second
/// time.
pub const RunTask = struct {
    main: myc.AnyValue,
    env: myc.AnyValue,
};

/// run applies `t.main` (a Proc given as an AnyValue) to `t.env` (the
/// namespace the proc runs against), returning the result. Ports resolve
/// through the job's system (see serveIO), so a do proc can spawn sub-jobs
/// and write to the host's streams.
fn run(self: *Executor, jc: *sys.Ctx, t: RunTask) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();

    // `main` must be a Proc value; its type descriptor carries the Proc's
    // In/Out types.
    if (t.main._type.type2.code != .PROC) return error.NotAProc;
    var ht = try myc.ManagedType.init(io, std.heap.page_allocator, ro, t.main._type);
    defer ht.deinit();
    const pd = switch (ht.x) {
        .proc => |p| p,
        else => return error.NotAProc,
    };

    // The env's descriptor must match the Proc's declared input type. A
    // Proc whose input is an AnyValue accepts any marshalled value.
    if (pd.in.type2.code != .ANY_VALUE and !sameType(t.env._type, pd.in)) return error.InputTypeMismatch;

    // An AnyValue output (the permissive Work shape) flattens: the result
    // is the value the output cell references, not the cell itself.
    const flatten: u1 = if (pd.out.type2.code == .ANY_VALUE) 1 else 0;
    return runProc(self, jc, t.main, t.env, flatten);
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
    var ht = try myc.ManagedType.init(io, std.heap.page_allocator, ro, t.main._type);
    defer ht.deinit();
    const pd = switch (ht.x) {
        .proc => |p| p,
        else => return error.NotAProc,
    };
    const in_at = pd.in;
    const out_at = pd.out;

    // flatten_anyvalue is only meaningful for a Proc whose output is an
    // AnyValue; fail immediately otherwise.
    if (t.flatten_anyvalue == 1 and out_at.type2.code != .ANY_VALUE) return error.FlattenRequiresAnyValueOutput;

    // The input's descriptor must match the Proc's declared input type. A Proc
    // whose input is an AnyValue accepts any marshalled value (it is used as
    // the argument directly).
    if (in_at.type2.code != .ANY_VALUE and !sameType(t.input._type, in_at)) return error.InputTypeMismatch;

    return runProc(self, jc, t.main, t.input, t.flatten_anyvalue);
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

/// writeExemplar fills buf at bit_off with a valid zero value of `at`.
/// Concrete components stay zero, but an AnyValue or AnyType leaf names a
/// real blob, so it is written as an erased Unit cell / Unit descriptor. The
/// call-graph analyzer walks a program's constant data, and a zero descriptor
/// there would fail to load; exemplars are type operands the lowerer never
/// emits, so only the walk needs them to be valid.
fn writeExemplar(io: std.Io, reads: stores.RO, wo: stores.WO, alloc: std.mem.Allocator, at: myc.AnyType, buf: []u8, bit_off: u64, depth: u32) anyerror!void {
    if (depth > 32) return;
    var mt = myc.ManagedType.init(io, alloc, reads, at) catch return;
    defer mt.deinit();
    switch (mt.x) {
        .any_value => {
            const unit_at = try myc.AnyType.initDyn(io, wo, .{ .product = &.{} });
            const empty = try wo.post(io, 0, &.{});
            var av = myc.AnyValue{ .ref = .{ .cid = empty }, ._type = unit_at };
            writeBitsAt(buf, bit_off, myc.ANY_VALUE_BITS, myc.asBytes(myc.AnyValue, &av));
        },
        .any_type => {
            var unit_at = try myc.AnyType.initDyn(io, wo, .{ .product = &.{} });
            writeBitsAt(buf, bit_off, myc.ANY_TYPE_BITS, myc.asBytes(myc.AnyType, &unit_at));
        },
        .product => |fields| {
            var off = bit_off;
            for (fields) |f| {
                var ft = myc.ManagedType.init(io, alloc, reads, f) catch continue;
                defer ft.deinit();
                const sz = ft.x.sizeOf(io, alloc, reads) catch 0;
                try writeExemplar(io, reads, wo, alloc, f, buf, off, depth + 1);
                off += sz;
            }
        },
        .array => |a| {
            var et = myc.ManagedType.init(io, alloc, reads, a.elem) catch return;
            defer et.deinit();
            const es = try et.x.sizeOf(io, alloc, reads);
            var off = bit_off;
            for (0..a.len) |_| {
                try writeExemplar(io, reads, wo, alloc, a.elem, buf, off, depth + 1);
                off += es;
            }
        },
        .distinct => |d| try writeExemplar(io, reads, wo, alloc, d.base, buf, bit_off, depth + 1),
        .tree => |t| try writeExemplar(io, reads, wo, alloc, t.node, buf, bit_off, depth + 1),
        .sum => |cases| {
            if (cases.len == 0) return;
            try writeExemplar(io, reads, wo, alloc, cases[0], buf, bit_off, depth + 1);
        },
        // Refs, lists, procs and further leaves: a zero ref cid is fine for a
        // type operand that is never emitted (the walker reads a zero cid and
        // gives up on it).
        else => {},
    }
}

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
    // any other input is unwrapped to in_at and loaded. The exemplar is a
    // type operand only; it still has to be a valid zero for the call-graph
    // walk, which reads the program's constant data.
    const input_node = try pb.input();
    const arg = if (in_at.type2.code == .ANY_VALUE) input_node else blk: {
        var ht = try myc.ManagedType.init(io, alloc, reads, in_at);
        defer ht.deinit();
        var bits = try ht.x.sizeOf(io, alloc, reads);
        if (bits == 0) bits = 1;
        const zeros = try alloc.alloc(u8, (bits + 7) / 8);
        defer alloc.free(zeros);
        @memset(zeros, 0);
        try writeExemplar(io, reads, wo, alloc, in_at, zeros, 0, 0);
        const exemplar = try consts.add(alloc, pb, zeros, in_at);
        break :blk try pb.loadRef(try pb.anyValueUnwrap(exemplar, input_node));
    };

    // The result: box a concretely typed result into an AnyValue cell; an
    // AnyValue result is already a cell and passes through. The cell's type
    // ref and Type2 come from an AnyType constant (unwrapped at runtime),
    // mirroring anyValueCell: materializing the descriptor ref directly would
    // make the call-graph walker read a descriptor blob as a value.
    const applied = try pb.apply(proc_node, arg);
    const body: myc.Builder.Node = if (out_at.type2.code == .ANY_VALUE) applied else blk: {
        const ref_v = try pb.postRef(applied);
        var at = out_at;
        const at_bytes = myc.asBytes(myc.AnyType, &at);
        const any_type_at = try myc.AnyType.initDyn(io, wo, .{ .any_type = .{} });
        const at_node = try consts.add(alloc, pb, at_bytes, any_type_at);
        var ot = try myc.ManagedType.init(io, alloc, reads, out_at);
        defer ot.deinit();
        var obits = try ot.x.sizeOf(io, alloc, reads);
        if (obits == 0) obits = 1;
        const ozero = try alloc.alloc(u8, (obits + 7) / 8);
        defer alloc.free(ozero);
        @memset(ozero, 0);
        try writeExemplar(io, reads, wo, alloc, out_at, ozero, 0, 0);
        const out_exemplar = try consts.add(alloc, pb, ozero, out_at);
        const ref_t = try pb.anyTypeUnwrap(out_exemplar, at_node);
        const t2_at = try myc.AnyType.initDyn(io, wo, .{ .type2 = myc.Type2._Type2 });
        const t2 = try consts.add(alloc, pb, at_bytes[myc.REF_BITS / 8 ..][0..4], t2_at);
        break :blk try pb.makeAnyValue(ref_v, ref_t, t2);
    };
    if (body != pb.n - 1) _ = try pb.identity(body);

    pb.setData(try consts.finish(io, reads, wo, alloc));
    return pb.flushProc(myc.AnyValue, myc.AnyValue, io, wo);
}

/// runProc boots the VM on `proc` (a Proc AnyValue whose In/Out have already
/// been type-checked by the caller) with `input` as its argument and runs it
/// to halt. While the program waits on a port, serveIO resolves the request
/// and delivers it to the typed handler. When `flatten` is set (only valid
/// for a Proc whose output is an AnyValue) the result unwraps the inner
/// AnyValue: the Proc's output cell is replaced by the value it references.
fn runProc(self: *Executor, jc: *sys.Ctx, proc: myc.AnyValue, input: myc.AnyValue, flatten: u1) !sys.Result {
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
    const out_at = procBodyOut(tr, io, jc.allocator, jc.store.wo(), ro, prog, pd.in, pd.out);

    // Descriptors found by analysis may live in the analyzer's private store;
    // read through both it and the job store while building the adapter.
    var read_chain = [2]stores.RO{ ro, tr.analyzer.memRO() };
    const chain: []const stores.RO = &read_chain;
    const reads = stores.unionRO(&chain);
    const adapter = try buildAdapter(io, reads, jc.store.wo(), jc.allocator, proc, pd.in, out_at);

    var vm = mvm.VM.init(domain.*, jc.allocator, jc.store);
    defer vm.deinit();
    try vm.setApply(myc.AnyValue, myc.AnyValue, adapter, input);

    const budget = mvm.Cost{ .steps = std.math.maxInt(u64) };
    while (true) {
        try vm.run(io, budget);
        if (vm.status != .IO) break;
        try serveIO(&vm, jc);
    }
    // PANIC has no VM fault state yet; once the lowering lands, the faulting
    // value should be returned as the job's .err here.
    var result = try vm.output(myc.AnyValue);

    // flatten (set by the caller for a Proc with an AnyValue output): an
    // erased AnyValue result is loaded once; a concretely typed body already
    // yields the cell the caller expects.
    if (flatten == 1 and out_at.type2.code == .ANY_VALUE) {
        result = try myc.load(myc.AnyValue, io, ro, .{ .cid = result.ref.cid });
    }
    return .{ .ok = .{ .value = result } };
}

/// procBodyOut returns the type of `prog`'s final node, analyzed under the
/// proc's declared input. A permissive AnyValue output (the Work shape) does
/// not match a concretely typed body, and only the body's real result type
/// lets the adapter compile and box correctly.
///
/// The probe uses the free analyzer rather than Lyzer.analyze: it must not
/// enter the shared analysis cache (that would record the body under the
/// permissive output and poison the real compile), and it must not touch the
/// analyzer's maps, which parallel jobs already synchronize through the
/// translator's mutex.
fn procBodyOut(tr: anytype, io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, ro: stores.RO, prog: myc.AnyProg, in_at: myc.AnyType, fallback: myc.AnyType) myc.AnyType {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    // Load the program's data value and instruction slots (the analyzer's
    // loader is private, so this mirrors its decoding).
    const buf = a.alloc(u8, prog.payloadBytes()) catch return fallback;
    const n = ro.get(io, prog.ref.cid, buf) catch return fallback;
    if (n < buf.len) return fallback;
    const data: ?myc.AnyValue = if (prog.has_data) blk: {
        var av: myc.AnyValue = undefined;
        const dst: *[myc.ANY_VALUE_BYTES]u8 = @ptrCast(&av);
        @memcpy(dst, buf[0..myc.ANY_VALUE_BYTES]);
        break :blk av;
    } else null;
    const base: usize = if (prog.has_data) myc.ANY_VALUE_BYTES else 0;
    const nodes = a.alloc(myc.I, prog.len) catch return fallback;
    for (nodes, 0..) |*node, k| {
        const off = base + k * @sizeOf(u32);
        node.* = myc.Builder.decode(std.mem.readInt(u32, buf[off..][0..4], .little));
    }
    const infos = a.alloc(myc.NodeInfo, prog.len) catch return fallback;

    // Body types may reference descriptors minted into the analyzer's private
    // store while loading the program, so read through it and the job store;
    // descriptors minted by the probe land there too, as Lyzer.analyze would.
    var reads = stores.OverlayRW{ .a = tr.analyzer.mem.rw(), .b = ro };
    myc.analyze(io, a, reads.rw(), .{ .proc = .{ .in = in_at, .out = fallback } }, data, nodes, infos) catch return fallback;
    if (infos.len == 0) return fallback;
    return myc.AnyType.initDyn(io, wo, infos[infos.len - 1].type_) catch return fallback;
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
fn serveIO(vm: *mvm.VM, jc: *sys.Ctx) !void {
    const system = jc.system();
    const cap = system.get_port(.{ .token = vm.io_state.wait_on }) orelse return error.UnknownPort;
    switch (cap) {
        .sys => try vm.serveIOTyped(MarshaledJobReq, MarshaledJobResp, .{ .userdata = jc, .ask = askSys }),
        .stdout => |w| try serveWrite(vm, jc, w),
        .stderr => |w| try serveWrite(vm, jc, w),
        // stdin stays inert until a payload type is wired for it.
        .stdin => try serveInert(vm),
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
    const n = try wc.jc.get(value.ref.cid, &buf);
    if (n != value.len) return error.InvalidLoadSize;
    try wc.writer.writeAll(buf[0..n]);
    try wc.writer.flush();
    return .{ .data = .{} };
}

/// askSys is the typed JobCtx handler: recover the JobReq motor, run the
/// requested job operation (spawn(Task) -> JobID, inspect(JobID) -> JobState,
/// awaitAny(List[JobID]) -> JobID, limits() -> Resources), and marshal the
/// JobResp sensor. The request's value blobs were posted into the job store
/// by the VM, so child jobs can read them directly.
fn askSys(ctx: *anyopaque, motor: MarshaledJobReq) anyerror!MarshaledJobResp {
    const jc: *sys.Ctx = @ptrCast(@alignCast(ctx));
    const io = jc.io;
    var arena = std.heap.ArenaAllocator.init(jc.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const req = try exec_root.task_marshaller.unmarshal(JobReq, alloc, io, jc.store.ro(), motor);
    const resp: JobResp = switch (req) {
        .spawn => |spawn_req| blk: {
            // The task's refs live in the job store (the VM writes through to
            // it), so the child can read its input without a sync.
            const id = try jc.spawn(spawn_req.task, spawn_req.limits);
            try jc.start(id);
            break :blk .{ .spawned = id };
        },
        .inspect => |id| blk: {
            const info = try jc.inspect(id);
            // A queued child is not done yet, so VM programs see it as
            // running: the wasm guest protocol has no queued state.
            const state: JobState = switch (info.state) {
                .spawned, .queued, .running => .running,
                .done => |d| done_blk: {
                    const res = d.result catch |e| return e;
                    const result: JobResult = switch (res) {
                        .ok => |ok| .{ .ok = ok.value },
                        .err => |v| .{ .err = v },
                    };
                    break :done_blk .{ .done = result };
                },
            };
            break :blk .{ .inspected = state };
        },
        .awaitAny => |ids| .{ .awaited = try jc.awaitAny(ids) },
        // The caller's own spawn-time ceiling, so a child spawned with it
        // inherits the parent's limit unchanged.
        .limits => .{ .limits = jc.limits },
    };
    return try exec_root.task_marshaller.marshal(JobResp, io, jc.store.wo(), resp);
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
        .op_name = try myccanon.SmallString.init("mvm.apply"),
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
    const ns = try ns_marshaller.marshal([]NSEntry, std.testing.io, store.wo(), entries[0..]);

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

/// testParent builds an unstarted parent Job. System.spawn starts root jobs
/// immediately, and an exiting parent cancels children spawned after it
/// finishes, so the sys port's child-job operations need a parent that stays
/// inert for the test's duration.
fn testParent(system: *sys.System) !*sys.Job {
    const io = system.io;
    const rw = system.fsstore.rw();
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
    parent.* = try sys.Job.init(system, null, dir, rw.ro(), task, fqid, try sys.systemLimit());
    return parent;
}

test "JobCtx port: spawn, awaitAny, inspect, limits" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(std.testing.io, std.testing.allocator));
    defer system.deinit();

    const rw = system.fsstore.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // An unstarted parent job supplies the Ctx the sys port operations run
    // through.
    const parent = try testParent(&system);
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }
    const parent_limit = try sys.systemLimit();

    var jc = parent.ctx();

    // The task the port spawns: mvm.identity returns its input (42).
    const child_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 42)),
    };

    // spawn(Task) -> JobID. Requests are marshaled into the job store, as the
    // VM's ASK leaves them for the typed handler, and responses are unmarshaled
    // from the same store.
    const req_spawn = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .spawn = .{ .limits = try sys.systemLimit(), .task = child_task } });
    const resp_spawn = try exec_root.task_marshaller.unmarshal(JobResp, alloc, io, rw.ro(), try askSys(@ptrCast(&jc), req_spawn));
    const id = switch (resp_spawn) {
        .spawned => |x| x,
        else => return error.Unexpected,
    };

    // awaitAny([JobID]) -> JobID
    const ids = [_]sys.Ctx.JobID{id};
    const req_await = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .awaitAny = ids[0..] });
    const resp_await = try exec_root.task_marshaller.unmarshal(JobResp, alloc, io, rw.ro(), try askSys(@ptrCast(&jc), req_await));
    const id2 = switch (resp_await) {
        .awaited => |x| x,
        else => return error.Unexpected,
    };
    try std.testing.expectEqual(id, id2);

    // inspect(JobID) -> JobState.done(ok(42))
    const req_inspect = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .inspect = id2 });
    const resp_inspect = try exec_root.task_marshaller.unmarshal(JobResp, alloc, io, rw.ro(), try askSys(@ptrCast(&jc), req_inspect));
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

    // limits() -> Resources: the requesting job's own spawn-time ceiling, the
    // value a spore caller passes straight back to spawn to propagate it down.
    const req_limits = try exec_root.task_marshaller.marshal(JobReq, io, rw.wo(), .{ .limits = {} });
    const resp_limits = try exec_root.task_marshaller.unmarshal(JobResp, alloc, io, rw.ro(), try askSys(@ptrCast(&jc), req_limits));
    const got_limits = switch (resp_limits) {
        .limits => |l| l,
        else => return error.Unexpected,
    };
    try std.testing.expectEqual(parent_limit.memory, got_limits.memory);
    try std.testing.expectEqual(parent_limit.cpu, got_limits.cpu);
    try std.testing.expectEqual(parent_limit.max_duration, got_limits.max_duration);
}

test "serveIO writes stdout strings and is inert on Unit ports" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var out_file = try tmp.dir.createFile(std.testing.io, "out.txt", .{ .truncate = true });
    defer out_file.close(std.testing.io);

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(std.testing.io, std.testing.allocator));
    defer system.deinit();

    const rw = system.fsstore.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // The stdout port borrows the file interface created here; the test frame
    // owns both, so they stay alive (and unmoved) for the whole test.
    var out_buf: [4096]u8 = undefined;
    var out_writer = std.Io.File.Writer.init(out_file, io, &out_buf);
    const stdout_port = try system.add_port(.{ .stdout = &out_writer.interface });

    // A parent job supplies the Ctx serveIO resolves capabilities through.
    const parent_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 0)),
    };
    var jc = (try system.spawn(rw.ro(), parent_task))[1].ctx();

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
    try serveIO(&vm, &jc);
    try std.testing.expectEqual(mvm.Status.RUNNING, vm.status);
    _ = try vm.popT(myc.Unit);

    // A (Port Unit Unit) ask on the same port is inert: it succeeds with Unit
    // and writes nothing.
    try vm.push(0);
    vm.status = .IO;
    vm.io_state = .{ .wait_on = stdout_port.token, .motor_bits = 0, .sensor_bits = 0 };
    try serveIO(&vm, &jc);
    try std.testing.expectEqual(mvm.Status.RUNNING, vm.status);
    _ = try vm.popT(myc.Unit);

    // An unknown token is rejected.
    vm.status = .IO;
    vm.io_state = .{ .wait_on = 0xdead, .motor_bits = 0, .sensor_bits = 0 };
    try std.testing.expectError(error.UnknownPort, serveIO(&vm, &jc));
    vm.status = .RESET;

    // The String was written through and flushed.
    var buf: [64]u8 = undefined;
    const written = try tmp.dir.readFile(io, "out.txt", &buf);
    try std.testing.expectEqualStrings("hi-out\n", written);
}
