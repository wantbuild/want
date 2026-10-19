const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");

const Translator = @import("Translator.zig");
const Pool = @import("Pool.zig");
const bc = @import("bytecode.zig");

/// Status is the most significant state of the VM
pub const Status = enum(u3) {
    /// The VM has been reset
    RESET = 0,
    /// The VM is performing computation
    RUNNING = 1,
    /// The VM is waiting on an IO result.
    IO = 2,
    /// The VM has halted, unless action is taken it will
    /// not advance its state when run.
    HALT = 3,
    /// A PANIC stopped the computation. `fault` holds the panic's payload,
    /// which the host reports as the job's error.
    FAULT = 4,
};

pub const Cost = struct {
    steps: u64 = 0,
    /// bits_stored is the number of bits stored at a given time.
    bits_stored: u64 = 0,
    /// items_stored is the number of items in the store at a give time.
    items_stored: u64 = 0,

    /// max returns a Cost with the maximum value for each dimension.
    pub fn max() Cost {
        return .{
            .steps = std.math.maxInt(u64),
            .bits_stored = std.math.maxInt(u64),
            .items_stored = std.math.maxInt(u64),
        };
    }

    pub fn allowed(budget: Cost, task: Cost) bool {
        if (budget.bits_stored < task.bits_stored) return false;
        if (budget.steps < task.steps) return false;
        return true;
    }
};

pub const Word = u32;
pub const WORD_BITS = @bitSizeOf(Word);
pub const WORD_BYTES = WORD_BITS / 8;

/// Domain is a set of resources shared across multiple VMs.
pub const Domain = struct {
    translator: *Translator,
    /// owns is the allocator that allocated `translator`, when this Domain
    /// created it. Domain.deinit frees the translator only when set, so a
    /// caller may also supply its own translator and skip deinit.
    owns: ?std.mem.Allocator = null,

    /// init allocates a translator for `store` and installs the domain's
    /// accelerators (the native implementations of canonical procs).
    pub fn init(io: std.Io, a: std.mem.Allocator, store: stores.RW) !Domain {
        const tr = try a.create(Translator);
        errdefer a.destroy(tr);
        tr.* = try Translator.init(io, a, store);
        errdefer tr.deinit();
        try @import("accelerators.zig").install(io, tr);
        return .{ .translator = tr, .owns = a };
    }

    /// deinit releases the translator if this Domain allocated it.
    pub fn deinit(self: *Domain) void {
        const a = self.owns orelse return;
        self.translator.deinit();
        a.destroy(self.translator);
        self.owns = null;
    }
};

/// STF is a state-transition-function
pub const STF = fn (vm: *VM, userdata: *const anyopaque) anyerror!void;

/// Cont is a resumable continuation: the function to enter, the instruction
/// to start at, the frame base (the input's index on the data stack), and the
/// COMPILED_PROC handle that keeps the function alive. Every continuation
/// owns the reference of the function it names, so ownership travels with
/// control.
pub const Cont = struct {
    stf: *const STF,
    userdata: *const anyopaque,
    /// pc is the instruction index to (re)enter at; base is the frame
    /// input's index on the data stack. Both are bounded by memory, so u32
    /// keeps the continuation compact.
    pc: u32 = 0,
    base: u32 = 0,
    handle: ?u32 = null,
};

pub const VM = struct {
    domain: Domain,
    store: stores.RW,
    alloc: std.mem.Allocator,

    /// status is the most significant state
    status: Status = .RESET,
    /// fault carries a PANIC's payload while status is FAULT. The AnyValue
    /// references store blobs, not VM pool entries, so it stays readable
    /// after the VM is deinitialized.
    fault: ?myc.AnyValue = null,
    /// meter records the cummulative cost of this VM since the last
    /// call to reset
    meter: Cost = .{},
    /// run_io is the io passed to the most recent run call. Handlers use it
    /// to access the store while running.
    run_io: std.Io = undefined,
    /// io_state is what the VM expects from the outside world while status
    /// is IO.
    io_state: IOState = .{},
    /// next is the continuation to invoke while status is RUNNING. It names
    /// where to (re)enter the current function and owns that function's
    /// compiled reference, so a frame suspended on IO resumes instead of
    /// restarting.
    next: Cont = undefined,

    /// stack is the runtime state of the VM.
    stack: std.ArrayList(Word) = .empty,
    /// values larger than a single Word are stored here.
    /// they are reference from the stack.
    values: Pool,
    /// frames is the return-address stack: one entry per active call, each
    /// owning its function's compiled reference.
    frames: std.ArrayList(Cont) = .empty,
    /// data_cache memoizes the pooled copy of each function's immutable
    /// data-section value, keyed by the function pointer. The cache owns one
    /// reference to every entry; it is dropped on reset and deinit.
    data_cache: std.AutoHashMapUnmanaged(usize, DataRef) = .empty,
    /// maps is the stack of live map states: map_init pushes a state and the
    /// map's final map_next pops it. It is a stack rather than a single slot
    /// so nested (and recursive) maps each track their own progress; reset and
    /// deinit release whatever a suspension left behind.
    maps: std.ArrayListUnmanaged(*MapState) = .empty,
    /// catches is the stack of live BRACE_APPLY fault boundaries, innermost
    /// last. A catch records where to resume and how to build the Sum result
    /// when its callee faults or completes.
    catches: std.ArrayListUnmanaged(bc.Catch) = .empty,

    /// DataRef names a memoized data value: its pool and slot.
    pub const DataRef = struct {
        code: Pool.Code,
        slot: u32,
    };

    /// MapState is the live state of one MAP loop. It owns a reference to the
    /// input array when it is pooled and the accumulating output buffer. A
    /// map whose body suspends on IO keeps its state on the map stack until
    /// the loop completes.
    pub const MapState = struct {
        /// array_code/array_raw name the input Array[T, n] value.
        array_code: Pool.Code,
        array_raw: u32,
        array_total_bits: u64,
        /// elem_* describe T, the proc's declared input.
        elem_bits: u32,
        elem_code: Pool.Code,
        elem_list_bits: u32,
        /// out_* describe U, the proc's declared output. out_list_key is the
        /// Run store key for flushing a List result.
        out_bits: u32,
        out_code: Pool.Code,
        out_list_key: stores.CID,
        /// n is the array's length; i is the next element to apply.
        n: u32,
        i: u32,
        /// out accumulates the mapped elements: n * out_bits bits, zeroed.
        out: []u8,
    };

    /// IOState is what the VM is expecting from the outside world
    pub const IOState = struct {
        /// wait_on is the token for the port that we are waiting on.
        wait_on: u256 = 0,
        // sizeOf(Motor) for the port
        motor_bits: u32 = 0,
        // sizeOf(Sensor) for the port
        sensor_bits: u32 = 0,
    };

    pub fn init(d: Domain, a: std.mem.Allocator, s: stores.RW) VM {
        return .{
            .domain = d,
            .store = s,
            .alloc = a,

            .values = Pool.init(a),
        };
    }

    /// deinit is the last call that should be made to the VM
    /// before it goes out of scope.
    /// It releases all VM-owned memory.
    pub fn deinit(vm: *VM) void {
        vm.dropContinuations();
        vm.dropDataCache();
        vm.dropMaps();
        vm.catches.deinit(vm.alloc);
        vm.maps.deinit(vm.alloc);
        vm.frames.deinit(vm.alloc);
        vm.stack.deinit(vm.alloc);
        vm.values.deinit(vm.alloc);
    }

    /// reset clears and resets all the state in the VM,
    /// but does not necessarily release resources.
    pub fn reset(vm: *VM) void {
        vm.dropContinuations();
        vm.dropDataCache();
        vm.dropMaps();
        vm.catches.clearRetainingCapacity();
        vm.stack.clearRetainingCapacity();
        vm.values.clear(vm.alloc);
        vm.status = .RESET;
        vm.fault = null;
        vm.meter = .{};
    }

    /// dropMaps releases every live map state: the input array reference it
    /// owns, plus its output buffer and allocation.
    fn dropMaps(vm: *VM) void {
        vm.dropMapsFrom(0);
        vm.maps.clearRetainingCapacity();
    }

    /// dropMapsFrom releases every live map state above depth `len`, in
    /// reverse order. An unwind drops the loops its abandoned frames left
    /// behind so they cannot be mistaken for running scopes.
    pub fn dropMapsFrom(vm: *VM, len: u32) void {
        while (vm.maps.items.len > @as(usize, len)) {
            const m = vm.maps.pop().?;
            if (m.array_code == .MISC) vm.values.incrCode(m.array_code, m.array_raw, -1);
            vm.alloc.free(m.out);
            vm.alloc.destroy(m);
        }
    }

    /// dropDataCache releases the reference the VM holds on every memoized data
    /// value and empties the cache.
    fn dropDataCache(vm: *VM) void {
        var it = vm.data_cache.valueIterator();
        while (it.next()) |ref| vm.values.incrCode(ref.code, ref.slot, -1);
        vm.data_cache.deinit(vm.alloc);
        // deinit leaves the map undefined; keep it usable for a later deinit.
        vm.data_cache = .empty;
    }

    /// dropContinuations releases every live continuation's compiled handle.
    /// A HALTed VM already dropped them while unwinding, and a RESET VM has
    /// none, so only the RUNNING, IO, and FAULT states have anything to
    /// release.
    fn dropContinuations(vm: *VM) void {
        if (vm.status == .RUNNING or vm.status == .IO or vm.status == .FAULT) {
            if (vm.next.handle) |h| vm.values.incrRC(Pool.Index(.COMPILED_PROC){ .data = h }, -1);
            vm.next.handle = null;
        }
        for (vm.frames.items) |c| {
            if (c.handle) |h| vm.values.incrRC(Pool.Index(.COMPILED_PROC){ .data = h }, -1);
        }
        vm.frames.clearRetainingCapacity();
    }

    /// setApply sets the VM to apply a Proc to input
    /// the computation will happen during the next call to run.
    pub fn setApply(vm: *VM, comptime In: type, comptime Out: type, proc: myc.Proc(In, Out), input: In) !void {
        if (vm.status != .RESET) return error.NotReset;
        const io = vm.domain.translator.io;
        const proc_ty = try myc.Proc(In, Out).syncMType(io, vm.store.wo());
        // The descriptor already carries the resolved in/out AnyTypes, so
        // compile against them directly instead of re-resolving DynTypes.
        const compiled = try vm.domain.translator.compileProcAny(proc_ty.proc.in, proc_ty.proc.out, proc.prog);
        // The pool entry owns the compiled reference from here on; disposing
        // it releases the reference back to the translator.
        const handle = try vm.values.addT(Translator.Compiled, compiled);
        // The callee's input is the value beneath the proc handle; push it
        // before the entry STF runs.
        try vm.pushT(In, input);
        const base: u32 = if (vm.stack.items.len > 0) @intCast(vm.stack.items.len - 1) else 0;
        vm.next = .{ .stf = compiled.stf, .userdata = compiled.userdata, .pc = 0, .base = base, .handle = handle };
        vm.status = .RUNNING;
    }

    /// setEval sets the VM to evaluate a Lazy.
    /// the computation will happen during the next call to run.
    pub fn setEval(vm: *VM, comptime Out: type, lazy: myc.Lazy(Out)) !void {
        if (vm.status != .RESET) return error.NotReset;
        const io = vm.domain.translator.io;
        const lazy_ty = try myc.Lazy(Out).syncMType(io, vm.store.wo());
        const compiled = try vm.domain.translator.compileLazyAny(lazy_ty.lazy.out, lazy.prog);
        const handle = try vm.values.addT(Translator.Compiled, compiled);
        vm.next = .{ .stf = compiled.stf, .userdata = compiled.userdata, .pc = 0, .base = 0, .handle = handle };
        vm.status = .RUNNING;
    }

    /// setEvalAny is setEval for a type-erased Lazy: the output descriptor
    /// comes from the lazy itself rather than a comptime type.
    /// the computation will happen during the next call to run.
    pub fn setEvalAny(vm: *VM, lazy: myc.AnyLazy) !void {
        if (vm.status != .RESET) return error.NotReset;
        const compiled = try vm.domain.translator.compileLazyAny(lazy.out, lazy.prog);
        const handle = try vm.values.addT(Translator.Compiled, compiled);
        vm.next = .{ .stf = compiled.stf, .userdata = compiled.userdata, .pc = 0, .base = 0, .handle = handle };
        vm.status = .RUNNING;
    }

    /// output reads the output of the last returned call.
    pub fn output(vm: *VM, comptime Out: type) !Out {
        switch (vm.status) {
            .RESET => return error.NoOutput,
            .IO => return error.NoOutput,
            .RUNNING => return error.NoOutput,

            .FAULT => return error.Faulted,
            .HALT => return vm.popT(Out),
        }
    }

    /// outputAny reads the output of the last returned call as an AnyValue
    /// tagged with `out_at`, the descriptor the Lazy was evaluated under. An
    /// AnyValue output is returned directly (it is already the boxed result);
    /// every other output is boxed under `out_at`.
    pub fn outputAny(vm: *VM, io: std.Io, out_at: myc.AnyType) !myc.AnyValue {
        return bc.popAnyValue(vm, io, out_at);
    }

    /// popList pops a List value off the stack. The LIST pool holds packed
    /// element bytes, so popList flushes them to the store and returns the
    /// canonical myc.List(T): a Ref[Run[T]] plus the element count.
    pub fn popList(vm: *VM, comptime T: type) !myc.List(T) {
        const raw = try vm.pop();
        defer vm.values.incrRC(Pool.Index(.LIST){ .data = raw }, -1);
        const io = vm.domain.translator.io;
        const key = try myc.storeKey(myc.Run(T), io, vm.store.wo());
        const cell = try vm.values.flushList(io, vm.store.wo(), key, .{ .data = raw });
        return @bitCast(cell);
    }

    /// run advances the VM.
    /// - budget is compared against the VM's total meter.
    ///
    /// Each frame runs until it completes, suspends on IO, or enters a
    /// callee. A frame that completes resumes its caller from the return
    /// stack; when no caller remains the VM halts. A frame that stops for IO
    /// leaves the status IO and is resumed by the next run after the host
    /// serves the request (see serveIOTyped).
    pub fn run(vm: *VM, io: std.Io, budget: Cost) !void {
        if (vm.status != .RUNNING) return;
        vm.run_io = io;

        while (vm.status == .RUNNING and vm.meter.steps < budget.steps) {
            try vm.next.stf(vm, vm.next.userdata);
            // A FAULT with a live catch is a brace's callee faulting after it
            // resumed from IO: resolve the catch and keep running from after
            // the brace.
            if (vm.status == .FAULT and vm.catches.items.len > 0) {
                try bc.IX.catchFault(vm);
                continue;
            }
            // IO leaves the continuation in place for serveIOTyped to resume;
            // FAULT abandons it (deinit releases its handle) carrying the
            // panic's payload in `fault`.
            if (vm.status != .RUNNING) return;
            // The continuation finished. Release its compiled reference and
            // resume its caller if there is one; otherwise the whole
            // computation is complete.
            if (vm.next.handle) |h| vm.values.incrRC(Pool.Index(.COMPILED_PROC){ .data = h }, -1);
            vm.next.handle = null;
            const caller = vm.frames.pop() orelse {
                vm.status = .HALT;
                return;
            };
            // A brace's callee that completed normally after resuming from
            // IO: the frame just popped is the brace's caller, so consume the
            // catch and replace the result with the Sum's case 0.
            if (vm.catches.items.len > 0) {
                const c = vm.catches.items[vm.catches.items.len - 1];
                if (c.frames_len == vm.frames.items.len) {
                    vm.next = caller;
                    _ = vm.catches.pop();
                    try bc.IX.finishBraceOkay(vm, c);
                    continue;
                }
            }
            vm.next = caller;
        }
    }

    /// apply pops a COMPILED_PROC handle off the top of the stack, looks up
    /// the compiled proc it names in the pool, and invokes its
    /// state-transition function.
    ///
    /// The callee's input is the word beneath the handle: it stays on the
    /// stack in place, so the callee consumes it directly and leaves its
    /// result where the input was (input, proc -- result).
    pub fn apply(vm: *VM) !void {
        const handle = vm.stack.pop() orelse return error.StackUnderflow;
        const compiled = vm.values.getCompiledProc(.{ .data = handle });
        const base: u32 = if (vm.stack.items.len > 0) @intCast(vm.stack.items.len - 1) else 0;
        // Ownership of the handle moves from the stack word to the callee's
        // continuation.
        vm.next = .{ .stf = compiled.stf, .userdata = compiled.userdata, .pc = 0, .base = base, .handle = handle };
        try compiled.stf(vm, compiled.userdata);
    }

    /// IO is the type of IO handlers
    pub fn IO(comptime Motor: type, comptime Sensor: type) type {
        return struct {
            userdata: *anyopaque,
            ask: *const fn (userdata: *anyopaque, x: Motor) anyerror!Sensor,
        };
    }

    /// serveIOTyped serves an IO request
    pub fn serveIOTyped(vm: *VM, comptime Motor: type, comptime Sensor: type, ioh: IO(Motor, Sensor)) !void {
        if (vm.status != .IO) return error.NotDoingIO;
        if (@bitSizeOf(Motor) != vm.io_state.motor_bits) return error.IOWrongMotorBits;
        if (@bitSizeOf(Sensor) != vm.io_state.sensor_bits) return error.IOWrongSensorBits;

        const motor = try vm.popT(Motor);
        const sensor = try ioh.ask(ioh.userdata, motor);
        try vm.pushT(Sensor, sensor);
        // next still points just after the ask; the following run resumes it.
        vm.status = .RUNNING;
    }

    /// push pushes a raw word onto the stack.
    pub fn push(vm: *VM, w: Word) !void {
        try vm.stack.append(vm.alloc, w);
    }

    /// pop pops a raw word off the stack.
    pub fn pop(vm: *VM) !Word {
        return vm.stack.pop() orelse error.StackUnderflow;
    }

    /// peek returns the top word without popping it.
    pub fn peek(vm: *VM) !Word {
        if (vm.stack.items.len == 0) return error.StackUnderflow;
        return vm.stack.items[vm.stack.items.len - 1];
    }

    /// pushT pushes a value of type T. Values that fit in a word go inline;
    /// larger values are interned in the pool and their slot index is pushed.
    pub fn pushT(vm: *VM, comptime T: type, x: T) !void {
        if (comptime !isInterned(T)) return vm.push(convertToWord(T, x));
        try vm.push(try vm.values.addT(T, x));
    }

    /// popT pops a value of type T off the top of the stack.
    pub fn popT(vm: *VM, comptime T: type) !T {
        if (comptime isListType(T)) return vm.popList(T.elem);
        const w = try vm.pop();
        if (comptime !isInterned(T)) return convertFromWord(T, w);
        return vm.values.getT(T, w);
    }
};

/// isListType reports whether T is a mycelium List type (a ref + len cell).
inline fn isListType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasDecl(T, "elem") and @hasField(T, "ref"),
        else => false,
    };
}

// vmSizeOf returns the size of the type in VM Words.
inline fn vmSizeOf(comptime T: type) u32 {
    return @intCast(@divCeil(@as(u32, @bitSizeOf(T)), WORD_BITS));
}

pub inline fn isInterned(comptime T: type) bool {
    return vmSizeOf(T) > 1;
}

// convertToWord packs a value that fits in a word into its low bits.
inline fn convertToWord(comptime T: type, x: T) Word {
    const bits = @bitSizeOf(T);
    if (bits == 0) return 0;
    const U = @Int(.unsigned, bits);
    return @intCast(@as(U, @bitCast(x)));
}

// convertFromWord unpacks a word into a value of type T.
pub inline fn convertFromWord(comptime T: type, w: Word) T {
    const bits = @bitSizeOf(T);
    if (bits == 0) return std.mem.zeroes(T);
    const U = @Int(.unsigned, bits);
    return @bitCast(@as(U, @truncate(w)));
}
