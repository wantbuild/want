const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const io_mod = @import("io.zig");
const bytecode = @import("bytecode.zig");
const cache = @import("cache.zig");
const old_vm = @import("vm_typechecker.zig");
const accelerators = @import("accelerators.zig");

pub const Prog = old_vm.Prog;
pub const Value = old_vm.Value;

pub const VMState = enum {
    Uninitialized,
    Reset,
    Ready,
    Running,
    Halted,
    Panicking,
};

pub const StepResult = struct {
    steps_executed: usize,
    is_halted: bool,
};

pub const Frame = struct {
    prog: old_vm.Prog,
    bytecode: *const bytecode.BytecodeProg,
    pc: u32,
    frame_base: usize,
    dest_reg: u32,
    dest_loc: bytecode.Loc,
    is_intern: []bool,
    reg_len: []usize,
    self_bytes: ?[]const u8 = null,
    args: ?myc.AnyValue = null,
    interact_out_type: ?myc.AnyValue = null,
    last_out_type: ?myc.AnyType = null,
};

pub const VM = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    mem: stores.Mem,
    ro: stores.RO,
    /// rw_overlay backs writable(): reads fall through to the VM reader so a
    /// value the VM can already see need not be posted into `mem`. Rebuilt by
    /// every writable() call because it holds a pointer to `mem`.
    rw_overlay: stores.OverlayRW = undefined,

    io_handler: ?io_mod.IOHandler = null,

    state: VMState = .Uninitialized,

    data_stack: std.ArrayListUnmanaged(u32) = .empty,
    call_stack: std.ArrayListUnmanaged(u32) = .empty,
    intern_pool: std.ArrayListUnmanaged([]const u8) = .empty,
    frames: std.ArrayListUnmanaged(Frame) = .empty,

    fault_value: ?myc.AnyValue = null,
    result_value: ?myc.AnyValue = null,

    translation_cache: *cache.TranslationCache,
    checker: old_vm.VM,
    /// analyzer caches program analysis so a program is never analyzed twice.
    /// It owns the descriptors minted while analyzing, independent of the VM's
    /// reset-able scratch store.
    analyzer: myc.Analyzer,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, s: stores.RO) VM {
        const tcache = gpa.create(cache.TranslationCache) catch unreachable;
        tcache.* = cache.TranslationCache.init(gpa);
        return .{
            .allocator = gpa,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .mem = stores.Mem.init(gpa),
            .ro = s,
            .state = .Uninitialized,
            .fault_value = null,
            .result_value = null,
            .translation_cache = tcache,
            .checker = old_vm.VM.init(gpa, io, s),
            .analyzer = myc.Analyzer.init(gpa),
        };
    }

    pub fn deinit(self: *VM) void {
        self.data_stack.deinit(self.allocator);
        self.call_stack.deinit(self.allocator);
        self.intern_pool.deinit(self.allocator);
        self.frames.deinit(self.allocator);
        self.translation_cache.deinit();
        self.allocator.destroy(self.translation_cache);
        self.mem.deinit();
        self.arena.deinit();
        self.checker.deinit();
        self.analyzer.deinit();
    }

    pub fn reset(self: *VM) void {
        self.arena.deinit();
        self.arena = std.heap.ArenaAllocator.init(self.allocator);
        self.mem.deinit();
        self.mem = stores.Mem.init(self.allocator);
        self.data_stack.clearRetainingCapacity();
        self.call_stack.clearRetainingCapacity();
        self.intern_pool.clearRetainingCapacity();
        self.frames.clearRetainingCapacity();
        self.fault_value = null;
        self.result_value = null;
        self.state = .Reset;
    }

    fn alloc(self: *VM) std.mem.Allocator {
        return self.checker.alloc();
    }

    fn aa(self: *VM) std.mem.Allocator {
        return self.checker.aa();
    }

    pub fn reader(self: *VM) stores.RO {
        return .{
            .ptr = self,
            .getFn = roGet,
            .hashFn = roHash,
            .existsFn = roExists,
        };
    }

    /// writable returns the VM's store as a read-through view: posts go to the
    /// VM's memory store, reads fall back to the VM reader. Host callbacks
    /// receive this view so that syncing a result into the VM is a no-op for
    /// every blob the reader already sees (e.g. a result the child job posted
    /// into the shared system store), while a blob the reader cannot see is
    /// still copied into `mem`. That preserves the guarantee that any value
    /// handed to the VM is readable through the reader. The overlay is rebuilt
    /// per call because it holds a pointer into `self`.
    pub fn writable(self: *VM) stores.RW {
        self.rw_overlay = .{ .a = self.mem.rw(), .b = self.reader() };
        return self.rw_overlay.rw();
    }

    fn store(self: *VM) stores.RO {
        return self.mem.ro();
    }

    pub fn panic(self: *VM, fault: myc.AnyValue) void {
        self.state = .Panicking;
        self.fault_value = fault;
    }

    /// getFaultValue returns the fault value recorded by a PANIC, if any.
    pub fn getFaultValue(self: *VM) ?myc.AnyValue {
        return self.fault_value;
    }

    pub fn getResult(self: *VM, comptime Out: type, dst: stores.WO) anyerror!Out {
        if (self.state == .Panicking) return error.Panic;
        if (self.state != .Halted) return error.NotHalted;
        const res = self.result_value orelse return error.NoResult;
        try res.sync(self.io, self.allocator, self.reader(), dst);
        if (Out == myc.AnyValue) {
            return res;
        } else if (Out == void or Out == myc.Unit) {
            return {};
        } else {
            return try myc.load(Out, self.io, self.reader(), myc.Ref(Out){ .cid = res.ref.cid });
        }
    }

    pub const get_result = getResult;

    pub fn getStackTrace(self: *const VM) []const u32 {
        return self.call_stack.items;
    }

    pub fn setEval(self: *VM, comptime Out: type, lazy: myc.Lazy(Out)) !void {
        if (self.state != .Uninitialized and self.state != .Reset) {
            return error.InvalidState;
        }
        self.checker.ro = self.reader();
        self.checker.io_handler = self.io_handler;

        const any_prog: myc.AnyProg = lazy.prog;

        const prog = try self.loadProg(any_prog);
        if (prog.nodes.len == 0) {
            self.result_value = prog.data;
            self.state = .Halted;
            return;
        }

        // The lazy's own Lazy{out} type is the declared context the
        // program compiles (and analyzes) with.
        const lazy_dt = try myc.Lazy(Out).mtype(self.io, self.mem.wo());
        const ctx: myc.ProgCtx = .{ .lazy = lazy_dt.lazy };
        const bc = try self.getOrCompile(any_prog, prog, ctx);
        const lazy_bytes = try self.arena.allocator().dupe(u8, std.mem.asBytes(&lazy));

        try self.pushFrame(prog, bc, 0, .inl, lazy_bytes, null);
        self.state = .Ready;
    }

    /// setEvalAny is setEval for a dynamically-typed Lazy AnyValue: the output
    /// type is not named at comptime, so the lazy value's own descriptor
    /// (`Lazy[T]`) supplies the context its program compiles (and is analyzed)
    /// with, and the result is a value of exactly that type. This is what
    /// lets a compile-time constant be evaluated without knowing T in Zig.
    pub fn setEvalAny(self: *VM, lazy: myc.AnyValue) !void {
        if (self.state != .Uninitialized and self.state != .Reset) {
            return error.InvalidState;
        }
        self.checker.ro = self.reader();
        self.checker.io_handler = self.io_handler;

        // Every Lazy[T] has the same layout (a single AnyProg), so the value
        // can be loaded as Lazy[Opaque] regardless of its real T.
        const lz = try myc.load(
            myc.Lazy(myc.Opaque),
            self.io,
            self.reader(),
            myc.Ref(myc.Lazy(myc.Opaque)){ .cid = lazy.ref.cid },
        );
        const any_prog: myc.AnyProg = lz.prog;

        const prog = try self.loadProg(any_prog);
        if (prog.nodes.len == 0) {
            self.result_value = prog.data;
            self.state = .Halted;
            return;
        }

        // The lazy's own `Lazy{out}` descriptor is the declared context.
        const ctx: myc.ProgCtx = .{ .lazy = .{ .out = lazy._type } };
        const bc = try self.getOrCompile(any_prog, prog, ctx);
        const lazy_bytes = try self.arena.allocator().dupe(u8, std.mem.asBytes(&lz));

        try self.pushFrame(prog, bc, 0, .inl, lazy_bytes, null);
        self.state = .Ready;
    }

    pub fn setApply(self: *VM, comptime In: type, comptime Out: type, proc: myc.Proc(In, Out), args: In) !void {
        if (self.state != .Uninitialized and self.state != .Reset) {
            return error.InvalidState;
        }
        self.checker.ro = self.reader();
        self.checker.io_handler = self.io_handler;

        const any_prog: myc.AnyProg = proc.prog;

        const args_av: myc.AnyValue = if (In == myc.AnyValue)
            args
        else
            try myc.AnyValue.init(In, self.io, self.mem.wo(), args);

        if (try accelerators.Accels.lookup(any_prog)) |acc| {
            const arg_val = try self.checker.loadAnyValue(args_av);
            const res = try acc.f(&self.checker, arg_val);
            const cid = try self.postValueDyn(res.data, res._type);
            self.result_value = myc.AnyValue{ ._type = try self.checker.anyType(res._type), .ref = .{ .cid = cid } };
            self.state = .Halted;
            return;
        }

        const prog = try self.loadProg(any_prog);
        if (prog.nodes.len == 0) {
            self.result_value = prog.data;
            self.state = .Halted;
            return;
        }

        // The proc's declared Proc{In, Out} type is the context the program
        // compiles (and analyzes) with; the input side is pinned to the
        // actual args value's descriptor, which is what INPUT nodes type by.
        const proc_dt = try myc.Proc(In, Out).mtype(self.io, self.mem.wo());
        var proc_ctx = proc_dt.proc;
        proc_ctx.in = args_av._type;
        const ctx: myc.ProgCtx = .{ .proc = proc_ctx };
        const bc = try self.getOrCompile(any_prog, prog, ctx);
        const proc_bytes = try self.arena.allocator().dupe(u8, std.mem.asBytes(&proc));

        try self.pushFrame(prog, bc, 0, .inl, proc_bytes, args_av);
        self.state = .Ready;
    }

    pub fn step(self: *VM, max_steps: usize) !StepResult {
        if (self.state == .Halted or self.state == .Panicking) {
            return .{ .steps_executed = 0, .is_halted = true };
        }
        if (self.state != .Ready and self.state != .Running) {
            return error.NotReady;
        }
        self.state = .Running;

        var steps: usize = 0;
        while (steps < max_steps) {
            if (self.frames.items.len == 0) {
                self.state = .Halted;
                break;
            }

            var frame = &self.frames.items[self.frames.items.len - 1];
            if (frame.pc >= frame.bytecode.instructions.len) {
                try self.popFrame();
                steps += 1;
                if (self.frames.items.len == 0) {
                    self.state = .Halted;
                    break;
                }
                continue;
            }

            const inst = frame.bytecode.instructions[frame.pc];
            self.call_stack.items[self.call_stack.items.len - 1] = inst.node_idx;

            switch (inst.op) {
                .JMP => {
                    frame.pc = inst.aux;
                    steps += 1;
                    continue;
                },
                .JMP_FALSE => {
                    const gate = self.getReg(frame, inst.dest_reg)[0] & 1;
                    if (gate == 0) {
                        frame.pc = inst.aux;
                    } else {
                        frame.pc += 1;
                    }
                    steps += 1;
                    continue;
                },
                .JMP_TRUE => {
                    const gate = self.getReg(frame, inst.dest_reg)[0] & 1;
                    if (gate == 1) {
                        frame.pc = inst.aux;
                    } else {
                        frame.pc += 1;
                    }
                    steps += 1;
                    continue;
                },
                .MUX2 => {
                    const gate = self.getReg(frame, inst.arg0.reg)[0] & 1;
                    const val = if (gate == 1)
                        self.getReg(frame, inst.arg1.reg)
                    else
                        self.getReg(frame, inst.arg2.reg);
                    try self.setReg(frame, inst.dest_reg, val);
                },
                .ROOT => {
                    const t2 = myc.Type2._Type2;
                    try self.setReg(frame, inst.dest_reg, std.mem.asBytes(&t2));
                },
                .SELF => {
                    const s = frame.self_bytes orelse return error.NoSelfContext;
                    try self.setReg(frame, inst.dest_reg, s);
                },
                .INPUT => {
                    const arg_val = frame.args orelse return error.InvalidInputForLazy;
                    const data = try self.loadDataAlloc(arg_val.ref.cid);
                    try self.setReg(frame, inst.dest_reg, data);
                },
                .DATA => {
                    const data = try self.loadDataAlloc(frame.prog.data.ref.cid);
                    try self.setReg(frame, inst.dest_reg, data);
                },
                .ZERO => {
                    try self.setReg(frame, inst.dest_reg, &[_]u8{0});
                },
                .ONE => {
                    try self.setReg(frame, inst.dest_reg, &[_]u8{1});
                },
                .SIZE_TYPE => {
                    const ref = try myc.post(myc.BitType, self.io, self.mem.rw().wo(), .{});
                    const elem = myc.AnyType{ .ref = ref.castOpaque(), .type2 = myc.Type2.Bit };
                    const AT_BYTES = @bitSizeOf(myc.AnyType) / 8;
                    const buf = try self.arena.allocator().alloc(u8, AT_BYTES + 4);
                    @memcpy(buf[0..AT_BYTES], std.mem.asBytes(&elem)[0..AT_BYTES]);
                    const len: u32 = 32;
                    @memcpy(buf[AT_BYTES..][0..4], std.mem.asBytes(&len));
                    try self.setReg(frame, inst.dest_reg, buf);
                },
                .BITARRAY_LITERAL => {
                    const data = inst.aux;
                    const n = inst.aux2;
                    const buf = try self.arena.allocator().alloc(u8, (n + 7) / 8);
                    @memset(buf, 0);
                    for (0..n) |bit_i| {
                        if ((data >> @intCast(bit_i)) & 1 == 1) {
                            buf[bit_i / 8] |= @as(u8, 1) << @intCast(bit_i % 8);
                        }
                    }
                    try self.setReg(frame, inst.dest_reg, buf);
                },
                .SIZE_LITERAL => {
                    const v = inst.aux;
                    try self.setReg(frame, inst.dest_reg, std.mem.asBytes(&v));
                },
                .UNCRAFT => {
                    const v = self.getReg(frame, inst.arg0.reg);
                    try self.setReg(frame, inst.dest_reg, v);
                },
                .POST => {
                    const v = self.getReg(frame, inst.arg0.reg);
                    // The blob's salt derives from the posted value's own
                    // type (values.storeKey), recorded in aux_type at
                    // compile time.
                    const at = try inst.auxType();
                    // Registers may be padded to a byte, but the posted blob
                    // must be exactly the value: a zero-width value (e.g. an
                    // empty list's element array) posts no bytes at all.
                    const bits = self.checker.bitSizeType(at) catch v.len * 8;
                    const take = @min(v.len, (bits + 7) / 8);
                    const cid = try self.postValue(v[0..take], at);
                    try self.setReg(frame, inst.dest_reg, std.mem.asBytes(&cid));
                },
                .POST_RUN => {
                    const v = self.getReg(frame, inst.arg0.reg);
                    // aux_type is the Array[T, n] operand: its element type
                    // names the Run the blob is keyed by, and its size trims
                    // the register to exactly the packed element bits.
                    const arr_at = try inst.auxType();
                    const bits = self.checker.bitSizeType(arr_at) catch v.len * 8;
                    const take = @min(v.len, (bits + 7) / 8);
                    const elem_at = try self.checker.arrayElem(arr_at);
                    const run_at = try self.checker.runType(elem_at);
                    const sk: stores.CID = if (try self.checker.typeContainsRefs(arr_at)) run_at.ref.cid else 0;
                    const cid = try self.postData(v[0..take], sk);
                    try self.setReg(frame, inst.dest_reg, std.mem.asBytes(&cid));
                },
                .LOAD => {
                    const cid = readCID(self.getReg(frame, inst.arg0.reg));
                    const blob = try self.readBlob(cid);
                    try self.setReg(frame, inst.dest_reg, blob);
                },
                .LIST_CONCAT => {
                    const ls = self.getReg(frame, inst.arg0.reg);
                    const list_bytes = 36;
                    const n = ls.len / list_bytes;
                    var buf: std.ArrayListUnmanaged(u8) = .empty;
                    var total_len: u32 = 0;
                    for (0..n) |k| {
                        const l = try decodeList(ls[k * list_bytes .. (k + 1) * list_bytes]);
                        const blob = try self.readBlob(l.ref);
                        try buf.appendSlice(self.arena.allocator(), blob);
                        total_len += l.len;
                    }
                    const new_ref = try self.postListData(buf.items, try inst.auxType(), total_len);
                    const out = try self.makeListData(new_ref, total_len);
                    try self.setReg(frame, inst.dest_reg, out);
                },
                .EVAL => {
                    const lazy_val = self.getReg(frame, inst.arg0.reg);
                    const lazy = decodeLazy(lazy_val);
                    const callee_prog = try self.loadProg(lazy.prog);
                    const callee_ctx = inst.callee_ctx orelse return error.MissingCalleeContext;
                    const callee_bc = try self.getOrCompile(lazy.prog, callee_prog, callee_ctx);
                    frame.pc += 1;
                    try self.pushFrame(callee_prog, callee_bc, inst.dest_reg, inst.dest_loc, lazy_val, null);
                    steps += 1;
                    continue;
                },
                .PANIC => {
                    const x_bytes = self.getReg(frame, inst.arg0.reg);
                    const at = try inst.auxType();
                    const cid = try self.postValue(x_bytes, at);
                    const fault = myc.AnyValue{ ._type = at, .ref = .{ .cid = cid } };
                    self.panic(fault);
                    steps += 1;
                    break;
                },
                .CONCAT => {
                    const a = self.getReg(frame, inst.arg0.reg);
                    const b = self.getReg(frame, inst.arg1.reg);
                    const a_bits = inst.aux;
                    const b_bits = inst.aux2;
                    const total_bits = a_bits + b_bits;
                    const buf = try self.arena.allocator().alloc(u8, (total_bits + 7) / 8);
                    @memset(buf, 0);
                    writeBits(buf, 0, a_bits, a, 0);
                    writeBits(buf, a_bits, b_bits, b, 0);
                    try self.setReg(frame, inst.dest_reg, buf);
                },
                .SLOT => {
                    const arr = self.getReg(frame, inst.arg0.reg);
                    const idx = readU32(self.getReg(frame, inst.arg1.reg));
                    const e = inst.aux;
                    const data = try sliceBits(self.arena.allocator(), arr, idx * e, e);
                    try self.setReg(frame, inst.dest_reg, data);
                },
                .FIELD => {
                    const prod = self.getReg(frame, inst.arg0.reg);
                    const idx = readU32(self.getReg(frame, inst.arg1.reg));
                    if (inst.is_sum) {
                        const max_bits = inst.aux;
                        const tag_bits = inst.aux2;
                        var active = true;
                        if (tag_bits > 0) {
                            const tag_data = try sliceBits(self.arena.allocator(), prod, max_bits, tag_bits);
                            active = (readU32(tag_data) == idx);
                        }
                        const case_bits = if (idx < inst.field_sizes.len) inst.field_sizes[idx] else 0;
                        if (!active) {
                            const zero_buf = try self.arena.allocator().alloc(u8, (case_bits + 7) / 8);
                            @memset(zero_buf, 0);
                            try self.setReg(frame, inst.dest_reg, zero_buf);
                        } else {
                            const data = try sliceBits(self.arena.allocator(), prod, 0, case_bits);
                            try self.setReg(frame, inst.dest_reg, data);
                        }
                    } else {
                        if (inst.aux2 == 0 and inst.field_sizes.len == 0 and inst.arg0.reg == 0 and frame.args != null) {
                            var ht = try self.checker.heapType(frame.args.?._type);
                            defer ht.deinit();
                            if (ht.x == .product) {
                                const fields = ht.x.product;
                                var off: usize = 0;
                                for (0..idx) |k| {
                                    if (k < fields.len) off += try self.checker.bitSizeType(fields[k]);
                                }
                                const count = if (idx < fields.len) try self.checker.bitSizeType(fields[idx]) else 0;
                                const data = try sliceBits(self.arena.allocator(), prod, off, count);
                                try self.setReg(frame, inst.dest_reg, data);
                                frame.pc += 1;
                                steps += 1;
                                continue;
                            }
                        }
                        const bit_offset: usize = if (inst.aux2 > 0 and inst.aux > 0)
                            inst.aux
                        else blk: {
                            var off: usize = 0;
                            for (0..idx) |k| {
                                if (k < inst.field_sizes.len) off += inst.field_sizes[k];
                            }
                            break :blk off;
                        };
                        const count: usize = if (inst.aux2 > 0)
                            inst.aux2
                        else if (idx < inst.field_sizes.len)
                            inst.field_sizes[idx]
                        else
                            0;
                        const data = try sliceBits(self.arena.allocator(), prod, bit_offset, count);
                        try self.setReg(frame, inst.dest_reg, data);
                    }
                },
                .WHICH => {
                    const v = self.getReg(frame, inst.arg0.reg);
                    const max_bits = inst.aux;
                    const tag_bits = inst.aux2;
                    var buf: [4]u8 = @splat(0);
                    if (tag_bits > 0) {
                        const tag_data = try sliceBits(self.arena.allocator(), v, max_bits, tag_bits);
                        @memcpy(buf[0..tag_data.len], tag_data);
                    }
                    try self.setReg(frame, inst.dest_reg, &buf);
                },
                .APPLY => {
                    const proc_val = self.getReg(frame, inst.arg0.reg);
                    const proc = decodeProc(proc_val);
                    if (try accelerators.Accels.lookup(proc.prog)) |acc| {
                        const in_bytes = self.getReg(frame, inst.arg1.reg);
                        const arg_val = old_vm.Value{ ._type = .{ .type2 = myc.Type2._Type2 }, .data = in_bytes };
                        const res = try acc.f(&self.checker, arg_val);
                        try self.setReg(frame, inst.dest_reg, res.data);
                    } else {
                        const input_bytes = self.getReg(frame, inst.arg1.reg);
                        const at = try inst.auxType();
                        const input_cid = try self.postValue(input_bytes, at);
                        const input_av = myc.AnyValue{ ._type = at, .ref = .{ .cid = input_cid } };
                        const callee_prog = try self.loadProg(proc.prog);
                        const callee_ctx = inst.callee_ctx orelse return error.MissingCalleeContext;
                        const callee_bc = try self.getOrCompile(proc.prog, callee_prog, callee_ctx);
                        frame.pc += 1;
                        try self.pushFrame(callee_prog, callee_bc, inst.dest_reg, inst.dest_loc, proc_val, input_av);
                        steps += 1;
                        continue;
                    }
                },
                .INTERACT => {
                    const handler = self.io_handler orelse return error.NoIOHandler;
                    const port_val = self.getReg(frame, inst.arg0.reg);
                    if (port_val.len < 32) return error.InvalidDataLength;
                    var port: myc.Port(void, void) = undefined;
                    @memcpy(std.mem.asBytes(&port), port_val[0..32]);

                    const val_bytes = self.getReg(frame, inst.arg1.reg);
                    const at = try inst.auxType();
                    const value_cid = try self.postValue(val_bytes, at);
                    try at.sync(self.io, self.allocator, self.reader(), self.writable().wo());
                    const any_value = myc.AnyValue{
                        ._type = at,
                        .ref = .{ .cid = value_cid },
                    };
                    const result = try handler.interact(handler.ctx, port, any_value, self.writable());
                    frame.interact_out_type = result;
                    if (inst.aux2 == 1) {
                        // The port's sensor is AnyValue, so the response
                        // AnyValue is itself the value: the result register
                        // must hold the whole cell (ref + type), not just the
                        // bytes its ref points at. A later ANYVALUE_UNWRAP
                        // reads this cell's ref.
                        try self.setReg(frame, inst.dest_reg, std.mem.asBytes(&result));
                    } else {
                        const res_data = try self.loadDataAlloc(result.ref.cid);
                        try self.setReg(frame, inst.dest_reg, res_data);
                    }
                },
                .MAKE_ANYTYPE => {
                    // arg0 is a Ref to the type descriptor, arg1 the Type2
                    // code. Assemble the AnyType format (Ref ++ Type2).
                    const ref = self.getReg(frame, inst.arg0.reg);
                    const t2 = self.getReg(frame, inst.arg1.reg);
                    const at_bytes = @bitSizeOf(myc.AnyType) / 8;
                    const buf = try self.arena.allocator().alloc(u8, at_bytes);
                    @memset(buf, 0);
                    const rn = @min(ref.len, 32);
                    @memcpy(buf[0..rn], ref[0..rn]);
                    const tn = @min(t2.len, 4);
                    @memcpy(buf[32..][0..tn], t2[0..tn]);
                    try self.setReg(frame, inst.dest_reg, buf);
                },
                .MAKE_ANYVALUE => {
                    // arg0 is a Ref to the value, arg1 a Ref to its type
                    // descriptor, arg2 the descriptor's Type2 code. Assemble
                    // the AnyValue format (Ref[V] ++ Ref[T] ++ Type2).
                    const ref_v = self.getReg(frame, inst.arg0.reg);
                    const ref_t = self.getReg(frame, inst.arg1.reg);
                    const t2 = self.getReg(frame, inst.arg2.reg);
                    const av_bytes = @bitSizeOf(myc.AnyValue) / 8;
                    const buf = try self.arena.allocator().alloc(u8, av_bytes);
                    @memset(buf, 0);
                    const vn = @min(ref_v.len, 32);
                    @memcpy(buf[0..vn], ref_v[0..vn]);
                    const rn = @min(ref_t.len, 32);
                    @memcpy(buf[32..][0..rn], ref_t[0..rn]);
                    const tn = @min(t2.len, 4);
                    @memcpy(buf[64..][0..tn], t2[0..tn]);
                    try self.setReg(frame, inst.dest_reg, buf);
                },
                .ANYVALUE_UNWRAP => {
                    // arg0 is the compile-time type node (aux_type), arg1 the
                    // AnyValue cell. The cell already holds the Ref to the
                    // value, so this only checks the carried descriptor and
                    // returns that Ref; it never loads the value.
                    const av_val = self.getReg(frame, inst.arg1.reg);
                    const av_bytes = @bitSizeOf(myc.AnyValue) / 8;
                    if (av_val.len < av_bytes) return error.InvalidDataLength;
                    var av: myc.AnyValue = undefined;
                    @memcpy(std.mem.asBytes(&av)[0..av_bytes], av_val[0..av_bytes]);
                    const expected = try inst.auxType();
                    if (!old_vm.anyTypeEqual(av._type, expected)) {
                        self.panic(av);
                        steps += 1;
                        break;
                    }
                    const cid = readCID(av_val[0..32]);
                    try self.setReg(frame, inst.dest_reg, std.mem.asBytes(&cid));
                },
                .ANYTYPE_UNWRAP => {
                    // arg0 is the compile-time type node (aux_type), arg1 the
                    // AnyType box (a Ref to the descriptor plus its Type2 code).
                    // This only checks the Type2 and returns the box's Ref; it
                    // never loads the descriptor.
                    const at_val = self.getReg(frame, inst.arg1.reg);
                    const at_bytes = @bitSizeOf(myc.AnyType) / 8;
                    if (at_val.len < at_bytes) return error.InvalidDataLength;
                    var at: myc.AnyType = undefined;
                    @memcpy(std.mem.asBytes(&at)[0..at_bytes], at_val[0..at_bytes]);
                    const expected = try inst.auxType();
                    if (at.type2.code != expected.type2.code or at.type2.data != expected.type2.data) {
                        self.panic(myc.AnyValue{ ._type = at, .ref = at.ref });
                        steps += 1;
                        break;
                    }
                    const cid = readCID(at_val[0..32]);
                    try self.setReg(frame, inst.dest_reg, std.mem.asBytes(&cid));
                },
                .LIST_SLOT => {
                    const l_data = self.getReg(frame, inst.arg0.reg);
                    const list = try decodeList(l_data);
                    const slot = readU32(self.getReg(frame, inst.arg1.reg));
                    const e = inst.aux;
                    if (slot >= list.len) {
                        const zero_buf = try self.arena.allocator().alloc(u8, (e + 7) / 8);
                        @memset(zero_buf, 0);
                        try self.setReg(frame, inst.dest_reg, zero_buf);
                    } else {
                        const blob = try self.readBlob(list.ref);
                        const data = try sliceBits(self.arena.allocator(), blob, slot * e, e);
                        try self.setReg(frame, inst.dest_reg, data);
                    }
                },
                .LIST_APPEND => {
                    const l_data = self.getReg(frame, inst.arg0.reg);
                    const list = try decodeList(l_data);
                    const x = self.getReg(frame, inst.arg1.reg);
                    const old = try self.readBlob(list.ref);
                    const e = x.len * 8;
                    const total_bits = (list.len + 1) * e;
                    const buf = try self.arena.allocator().alloc(u8, (total_bits + 7) / 8);
                    @memset(buf, 0);
                    writeBits(buf, 0, list.len * e, old, 0);
                    writeBits(buf, list.len * e, e, x, 0);
                    const new_ref = try self.postListData(buf, try inst.auxType(), list.len + 1);
                    const out = try self.makeListData(new_ref, list.len + 1);
                    try self.setReg(frame, inst.dest_reg, out);
                },
                .EQ => {
                    const a = self.getReg(frame, inst.arg0.reg);
                    const b = self.getReg(frame, inst.arg1.reg);
                    const equal = (a.len == b.len and std.mem.eql(u8, a, b));
                    try self.setReg(frame, inst.dest_reg, &[_]u8{if (equal) 1 else 0});
                },
                .MUX => {
                    const table = self.getReg(frame, inst.arg0.reg);
                    const idx = readU32(self.getReg(frame, inst.arg1.reg));
                    const e = inst.aux;
                    const data = try sliceBits(self.arena.allocator(), table, idx * e, e);
                    try self.setReg(frame, inst.dest_reg, data);
                },
                .PROC => {
                    // The Proc value is the AnyProg operand; its type is the
                    // program's compiled out_type, so no descriptor needs to be
                    // rebuilt here.
                    const pv = self.getReg(frame, inst.arg2.reg);
                    try self.setReg(frame, inst.dest_reg, pv);
                },
                .SECTION => {
                    const arr = self.getReg(frame, inst.arg0.reg);
                    const start = readU32(self.getReg(frame, inst.arg1.reg));
                    const end = readU32(self.getReg(frame, inst.arg2.reg));
                    if (end < start) return error.OutOfRange;
                    const n = end - start;
                    const e = inst.aux;
                    const data = try sliceBits(self.arena.allocator(), arr, start * e, n * e);
                    try self.setReg(frame, inst.dest_reg, data);
                },
                .LIST_SECTION => {
                    const l_data = self.getReg(frame, inst.arg0.reg);
                    const list = try decodeList(l_data);
                    const start = readU32(self.getReg(frame, inst.arg1.reg));
                    const end = readU32(self.getReg(frame, inst.arg2.reg));
                    if (end < start or end > list.len) return error.OutOfRange;
                    const n = end - start;
                    const e = inst.aux;
                    const blob = try self.readBlob(list.ref);
                    const data = try sliceBits(self.arena.allocator(), blob, start * e, n * e);
                    try self.setReg(frame, inst.dest_reg, data);
                },
                .ARRAY_SLICE => {
                    const arr = self.getReg(frame, inst.arg0.reg);
                    const start = readU32(self.getReg(frame, inst.arg1.reg));
                    const end = readU32(self.getReg(frame, inst.arg2.reg));
                    if (end < start) return error.OutOfRange;
                    const n = end - start;
                    const e = inst.aux;
                    const bits = try sliceBits(self.arena.allocator(), arr, start * e, n * e);
                    const new_ref = try self.postListData(bits, try inst.auxType(), n);
                    const out = try self.makeListData(new_ref, n);
                    try self.setReg(frame, inst.dest_reg, out);
                },
                .LIST_SLICE => {
                    const l_data = self.getReg(frame, inst.arg0.reg);
                    const list = try decodeList(l_data);
                    const start = readU32(self.getReg(frame, inst.arg1.reg));
                    const end = readU32(self.getReg(frame, inst.arg2.reg));
                    if (end < start or end > list.len) return error.OutOfRange;
                    const n = end - start;
                    const e = inst.aux;
                    const blob = try self.readBlob(list.ref);
                    const bits = try sliceBits(self.arena.allocator(), blob, start * e, n * e);
                    const new_ref = try self.postListData(bits, try inst.auxType(), n);
                    const out = try self.makeListData(new_ref, n);
                    try self.setReg(frame, inst.dest_reg, out);
                },
                .SET_SLOT => {
                    const arr = self.getReg(frame, inst.arg0.reg);
                    const idx = readU32(self.getReg(frame, inst.arg1.reg));
                    const x = self.getReg(frame, inst.arg2.reg);
                    const e = inst.aux;
                    const total = arr.len * 8;
                    const buf = try self.arena.allocator().alloc(u8, (total + 7) / 8);
                    @memset(buf, 0);
                    writeBits(buf, 0, total, arr, 0);
                    writeBits(buf, idx * e, e, x, 0);
                    try self.setReg(frame, inst.dest_reg, buf);
                },
                .SET_FIELD => {
                    const prod = self.getReg(frame, inst.arg0.reg);
                    const x = self.getReg(frame, inst.arg2.reg);
                    const idx = readU32(self.getReg(frame, inst.arg1.reg));
                    const off: usize = if (inst.aux2 > 0 and inst.aux > 0)
                        inst.aux
                    else blk: {
                        var o: usize = 0;
                        for (0..idx) |k| {
                            if (k < inst.field_sizes.len) o += inst.field_sizes[k];
                        }
                        break :blk o;
                    };
                    const sz: usize = if (inst.aux2 > 0)
                        inst.aux2
                    else if (idx < inst.field_sizes.len)
                        inst.field_sizes[idx]
                    else
                        x.len * 8;
                    const total = prod.len * 8;
                    const buf = try self.arena.allocator().alloc(u8, (total + 7) / 8);
                    @memset(buf, 0);
                    writeBits(buf, 0, total, prod, 0);
                    writeBits(buf, off, sz, x, 0);
                    try self.setReg(frame, inst.dest_reg, buf);
                },
                .MAKE_SUM => {
                    const idx = readU32(self.getReg(frame, inst.arg1.reg));
                    const payload = self.getReg(frame, inst.arg2.reg);
                    const total_bits = inst.aux;
                    const tag_b = inst.aux2;
                    const buf = try self.arena.allocator().alloc(u8, (total_bits + 7) / 8);
                    @memset(buf, 0);
                    const max_payload_bits = if (total_bits >= tag_b) total_bits - tag_b else 0;
                    const payload_bits = @min(payload.len * 8, max_payload_bits);
                    if (payload_bits > 0) writeBits(buf, 0, payload_bits, payload, 0);
                    if (tag_b > 0) {
                        var tag_bytes: [4]u8 = undefined;
                        @memset(&tag_bytes, 0);
                        tag_bytes[0] = @truncate(idx);
                        tag_bytes[1] = @truncate(idx >> 8);
                        writeBits(buf, max_payload_bits, tag_b, &tag_bytes, 0);
                    }
                    try self.setReg(frame, inst.dest_reg, buf);
                },
            }

            frame.pc += 1;
            steps += 1;
        }

        return .{
            .steps_executed = steps,
            .is_halted = (self.state == .Halted or self.state == .Panicking),
        };
    }

    fn pushFrame(
        self: *VM,
        prog: old_vm.Prog,
        bc: *const bytecode.BytecodeProg,
        dest_reg: u32,
        dest_loc: bytecode.Loc,
        self_bytes: ?[]const u8,
        args: ?myc.AnyValue,
    ) !void {
        const frame_base = self.data_stack.items.len;
        try self.data_stack.appendNTimes(self.allocator, 0, bc.num_locals);

        const is_intern = try self.arena.allocator().alloc(bool, bc.num_locals);
        @memset(is_intern, false);
        const reg_len = try self.arena.allocator().alloc(usize, bc.num_locals);
        @memset(reg_len, 0);

        try self.frames.append(self.allocator, .{
            .prog = prog,
            .bytecode = bc,
            .pc = 0,
            .frame_base = frame_base,
            .dest_reg = dest_reg,
            .dest_loc = dest_loc,
            .is_intern = is_intern,
            .reg_len = reg_len,
            .self_bytes = self_bytes,
            .args = args,
        });
        try self.call_stack.append(self.allocator, 0);
    }

    fn popFrame(self: *VM) !void {
        const frame = self.frames.pop().?;
        _ = self.call_stack.pop();

        const out_reg = frame.bytecode.out_reg;
        const is_intern = frame.is_intern[out_reg];
        const raw = self.data_stack.items[frame.frame_base + out_reg];

        const out_bytes = if (!is_intern)
            std.mem.asBytes(&self.data_stack.items[frame.frame_base + out_reg])[0..frame.reg_len[out_reg]]
        else
            self.intern_pool.items[raw];

        if (self.frames.items.len == 0) {
            if (frame.interact_out_type) |ia| {
                self.data_stack.shrinkRetainingCapacity(frame.frame_base);
                self.result_value = ia;
            } else {
                // The result's type: the last callee's declared out type only
                // when the program ends with that apply; otherwise the
                // program's static out type, which accounts for any ops that
                // follow the last apply (UNCRAFT, FIELD, LIST_SLOT, ...).
                const out_type = if (frame.bytecode.out_from_callee)
                    (frame.last_out_type orelse frame.bytecode.out_type)
                else
                    frame.bytecode.out_type;
                try out_type.sync(self.io, self.allocator, self.reader(), self.writable().wo());
                const cid = try self.postValue(out_bytes, out_type);
                self.data_stack.shrinkRetainingCapacity(frame.frame_base);
                self.result_value = myc.AnyValue{
                    ._type = out_type,
                    .ref = .{ .cid = cid },
                };
            }
            self.state = .Halted;
        } else {
            var out_buf: [4]u8 = undefined;
            const copy_bytes: []const u8 = if (!is_intern) blk: {
                @memcpy(out_buf[0..out_bytes.len], out_bytes);
                break :blk out_buf[0..out_bytes.len];
            } else out_bytes;
            self.data_stack.shrinkRetainingCapacity(frame.frame_base);
            const caller = &self.frames.items[self.frames.items.len - 1];
            caller.last_out_type = frame.bytecode.out_type;
            try self.setReg(caller, frame.dest_reg, copy_bytes);
        }
    }

    fn getReg(self: *const VM, frame: *const Frame, reg: u32) []const u8 {
        const raw = self.data_stack.items[frame.frame_base + reg];
        if (!frame.is_intern[reg]) {
            const len = if (frame.reg_len[reg] == 0) 1 else frame.reg_len[reg];
            return std.mem.asBytes(&self.data_stack.items[frame.frame_base + reg])[0..len];
        } else {
            return self.intern_pool.items[raw];
        }
    }

    fn setReg(self: *VM, frame: *Frame, reg: u32, bytes: []const u8) !void {
        frame.reg_len[reg] = bytes.len;
        if (bytes.len <= 4) {
            var x: u32 = 0;
            @memcpy(std.mem.asBytes(&x)[0..bytes.len], bytes);
            self.data_stack.items[frame.frame_base + reg] = x;
            frame.is_intern[reg] = false;
        } else {
            const duped = try self.arena.allocator().dupe(u8, bytes);
            try self.intern_pool.append(self.allocator, duped);
            self.data_stack.items[frame.frame_base + reg] = @intCast(self.intern_pool.items.len - 1);
            frame.is_intern[reg] = true;
        }
    }

    fn loadProg(self: *VM, any_prog: myc.AnyProg) anyerror!old_vm.Prog {
        return self.checker.loadProg(any_prog);
    }

    fn getOrCompile(self: *VM, any_prog: myc.AnyProg, prog: old_vm.Prog, ctx: myc.ProgCtx) !*const bytecode.BytecodeProg {
        // The compiled code depends on the declared input type (INPUT nodes
        // take it from ctx), so cache entries are keyed by (prog cid, in cid).
        const in_cid: stores.CID = switch (ctx) {
            .proc => |p| p.in.ref.cid,
            .lazy => 0,
        };
        const key = cache.CacheKey{ .prog = any_prog.ref.cid, .in = in_cid };
        if (self.translation_cache.get(key)) |cached| {
            return cached;
        }
        // mycelium's analyzer is the source of truth for per-node types (and
        // conds/known_at/effects); the analyzer caches the result so the same
        // program is never analyzed twice. A failure means the program is
        // invalid.
        const info = try self.analyzer.analyze(self.io, self.analysisStore(), ctx, any_prog);
        var bc = try bytecode.compile(self.allocator, prog, &self.checker, info.nodes);
        bc.infos = info.nodes;
        return try self.translation_cache.put(key, bc);
    }

    fn loadData(self: *VM, cid: stores.CID, buf: []u8) anyerror!?[]const u8 {
        if (self.mem.ro().get(self.io, cid, buf)) |n| {
            return buf[0..n];
        } else |err| switch (err) {
            error.BlobNotFound, error.EndOfStream => {},
            else => return err,
        }
        if (self.translation_cache.mem.ro().get(self.io, cid, buf)) |n| {
            return buf[0..n];
        } else |err| switch (err) {
            error.BlobNotFound, error.EndOfStream => {},
            else => return err,
        }
        if (self.checker.mem.ro().get(self.io, cid, buf)) |n| {
            return buf[0..n];
        } else |err| switch (err) {
            error.BlobNotFound, error.EndOfStream => {},
            else => return err,
        }
        if (self.analyzer.memRO().get(self.io, cid, buf)) |n| {
            return buf[0..n];
        } else |err| switch (err) {
            error.BlobNotFound, error.EndOfStream => {},
            else => return err,
        }
        if (self.ro.get(self.io, cid, buf)) |n| {
            return buf[0..n];
        } else |err| switch (err) {
            error.BlobNotFound, error.EndOfStream => {},
            else => return err,
        }
        return null;
    }

    fn loadDataAlloc(self: *VM, cid: stores.CID) ![]const u8 {
        var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
        const res = try self.loadData(cid, &buf);
        const data = res orelse return error.UnknownRef;
        return try self.arena.allocator().dupe(u8, data);
    }

    fn postData(self: *VM, data: []const u8, key: stores.CID) !stores.CID {
        return self.mem.rw().post(self.io, key, data);
    }

    /// postListData posts a list's packed element data: keyed 0 for ref-less
    /// element types, else by the cid of the element's Run type (so every list
    /// of a given element type shares one storeKey). `elem_at` is the element
    /// type the compile pass recorded in the instruction's aux_type.
    fn postListData(self: *VM, data: []const u8, elem_at: myc.AnyType, len: u32) !stores.CID {
        _ = len;
        var mt = try self.checker.heapType(elem_at);
        defer mt.deinit();
        const sk: stores.CID = if (try mt.x.containsRefs(self.io, self.allocator, self.reader())) blk: {
            const at = try self.checker.runType(elem_at);
            break :blk at.ref.cid;
        } else 0;
        return self.postData(data, sk);
    }

    /// postValue posts `data` as the blob of a value whose type descriptor is
    /// `ty` (an AnyType), keying the hash by the type's cid when the value can
    /// carry refs (see values.storeKey).
    fn postValue(self: *VM, data: []const u8, ty: myc.AnyType) !stores.CID {
        const sk: stores.CID = blk: {
            var mt = self.checker.heapType(ty) catch break :blk 0;
            defer mt.deinit();
            if (!try mt.x.containsRefs(self.io, self.allocator, self.reader())) break :blk 0;
            break :blk ty.ref.cid;
        };
        return self.postData(data, sk);
    }

    /// postValueDyn is postValue for an erased runtime type.
    fn postValueDyn(self: *VM, data: []const u8, ty: myc.DynType) !stores.CID {
        const sk: stores.CID = if (try ty.containsRefs(self.io, self.arena.allocator(), self.reader())) blk: {
            const at = try self.checker.anyType(ty);
            break :blk at.ref.cid;
        } else 0;
        return self.postData(data, sk);
    }

    fn readBlob(self: *VM, cid: stores.CID) ![]u8 {
        var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
        const res = try self.loadData(cid, &buf);
        const data = res orelse return error.BlobNotFound;
        return try self.arena.allocator().dupe(u8, data);
    }

    fn makeListData(self: *VM, ref: stores.CID, len: u32) ![]u8 {
        const out = try self.arena.allocator().alloc(u8, 36);
        @memcpy(out[0..32], std.mem.asBytes(&ref));
        @memcpy(out[32..36], std.mem.asBytes(&len));
        return out;
    }

    /// analysisStore is the RW store myc.analyze runs against: reads go
    /// through the VM's blob overlay (mem + cache + checker + external ro),
    /// posts land in the VM's own mem store so descriptors minted during
    /// analysis stay readable.
    fn analysisStore(self: *VM) stores.RW {
        return .{
            .ptr = self,
            .getFn = roGet,
            .postFn = vmPost,
            .hashFn = roHash,
            .existsFn = roExists,
        };
    }
};

fn vmPost(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const u8) anyerror!stores.CID {
    const self: *VM = @ptrCast(@alignCast(ptr));
    return self.mem.wo().post(io, key, data);
}

fn roGet(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
    const self: *VM = @ptrCast(@alignCast(ptr));

    if (self.mem.ro().get(io, cid, buf)) |n| {
        return n;
    } else |err| switch (err) {
        error.BlobNotFound => {},
        error.EndOfStream => return 0,
        else => return err,
    }
    if (self.translation_cache.mem.ro().get(io, cid, buf)) |n| {
        return n;
    } else |err| switch (err) {
        error.BlobNotFound => {},
        error.EndOfStream => return 0,
        else => return err,
    }
    if (self.checker.mem.ro().get(io, cid, buf)) |n| {
        return n;
    } else |err| switch (err) {
        error.BlobNotFound => {},
        error.EndOfStream => return 0,
        else => return err,
    }
    if (self.analyzer.memRO().get(io, cid, buf)) |n| {
        return n;
    } else |err| switch (err) {
        error.BlobNotFound => {},
        error.EndOfStream => return 0,
        else => return err,
    }
    return self.ro.get(io, cid, buf) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => err,
    };
}

fn roHash(salt: stores.CID, data: []const u8) stores.CID {
    return stores.hash(salt, data);
}

fn roExists(ptr: *anyopaque, io: std.Io, cids: []const stores.CID) anyerror!bool {
    const self: *VM = @ptrCast(@alignCast(ptr));
    if (try self.mem.ro().exists(io, cids)) return true;
    if (try self.translation_cache.mem.ro().exists(io, cids)) return true;
    if (try self.checker.mem.ro().exists(io, cids)) return true;
    if (try self.analyzer.memRO().exists(io, cids)) return true;
    return self.ro.exists(io, cids);
}

fn readCID(data: []const u8) stores.CID {
    var cid: stores.CID = 0;
    @memcpy(std.mem.asBytes(&cid), data[0..@min(data.len, 32)]);
    return cid;
}

fn readU32(data: []const u8) u32 {
    if (data.len >= 4) return std.mem.readInt(u32, data[0..4], .little);
    var x: u32 = 0;
    @memcpy(std.mem.asBytes(&x)[0..data.len], data);
    return x;
}

const DecodedList = struct { ref: stores.CID, len: u32 };

fn decodeList(data: []const u8) !DecodedList {
    if (data.len < 36) return error.ShortList;
    return .{ .ref = readCID(data[0..32]), .len = readU32(data[32..36]) };
}

fn decodeLazy(data: []const u8) myc.Lazy(anyopaque) {
    var lz: myc.Lazy(anyopaque) = undefined;
    @memset(std.mem.asBytes(&lz), 0);
    @memcpy(std.mem.asBytes(&lz)[0..@min(data.len, @sizeOf(myc.Lazy(anyopaque)))], data[0..@min(data.len, @sizeOf(myc.Lazy(anyopaque)))]);
    return lz;
}

fn decodeProc(data: []const u8) myc.Proc(anyopaque, anyopaque) {
    var pr: myc.Proc(anyopaque, anyopaque) = undefined;
    @memset(std.mem.asBytes(&pr), 0);
    @memcpy(std.mem.asBytes(&pr)[0..@min(data.len, @sizeOf(myc.Proc(anyopaque, anyopaque)))], data[0..@min(data.len, @sizeOf(myc.Proc(anyopaque, anyopaque)))]);
    return pr;
}

fn sliceBits(allocator: std.mem.Allocator, src: []const u8, bit_off: usize, count: usize) ![]u8 {
    const bytes = (count + 7) / 8;
    const buf = try allocator.alloc(u8, bytes);
    @memset(buf, 0);
    for (0..count) |i| {
        const s = bit_off + i;
        if (s / 8 < src.len) {
            const b = (src[s / 8] >> @intCast(s % 8)) & 1;
            if (b == 1) buf[i / 8] |= @as(u8, 1) << @intCast(i % 8);
        }
    }
    return buf;
}

fn writeBits(out: []u8, out_off: usize, count: usize, src: []const u8, src_off: usize) void {
    for (0..count) |i| {
        const s = src_off + i;
        const d = out_off + i;
        var b: u1 = 0;
        if (s / 8 < src.len) {
            b = @truncate((src[s / 8] >> @intCast(s % 8)) & 1);
        }
        const mask = @as(u8, 1) << @intCast(d % 8);
        out[d / 8] &= ~mask;
        if (b == 1) out[d / 8] |= mask;
    }
}
