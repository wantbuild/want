//! vm is the riscv64 user-mode machine: a hart, its address space, the ecall
//! handler, and the host-side run state.
//!
//! It executes the user-mode half of RV64GC: the base integer ISA, the M, A,
//! F, D, and C extensions. It never touches a privileged CSR, never walks a
//! page table, and never takes a real trap: `ecall` is dispatched to the
//! handler, and every other fault stops the machine with `fault` recorded.
//!
//! `HARTState` is exactly what user code can see: pc, the integer and
//! floating-point register files, fcsr, the `cycle` and `instret` counters,
//! and the LR/SC reservation. Everything else — whether the machine is
//! stopped, the last fault, the platform `time` counter, and the ecall
//! handler — is host/platform state on `VM`, because no unprivileged
//! instruction can observe it as hart state.

const std = @import("std");
const root = @import("root.zig");

const ThreadState = root.ThreadState;
const Space = root.Space;

/// Exception is a synchronous condition the hart could not resolve. The
/// machine catches it as a trap and records it in `VM.run_state`; the embedder
/// decides what to do with it. (A usermode hart has no trap vector of its
/// own.)
pub const Exception = error{
    /// The instruction word does not decode, or names a privileged feature.
    IllegalInstruction,
    /// An instruction fetch touched an unmapped page.
    InstructionFault,
    /// A load touched an unmapped page or a misaligned boundary.
    LoadFault,
    /// A store touched an unmapped page or a misaligned boundary.
    StoreFault,
    /// The hart executed `ebreak`; there is no debugger here to field it.
    Breakpoint,
    /// The machine was already stopped; there is nothing to step.
    Halted,
};

/// EcallResult is what an Ecall handler returns to the hart.
pub const EcallResult = union(enum) {
    /// ret is placed in a0 (x10) and execution continues.
    ret: i64,
    /// halt stops the machine.
    halt,
};

/// Ecall is the environment-call handler. The hart calls `handler` with the
/// syscall number (from a7) and its six arguments (a0..a5) and expects a
/// result in a0. The handler is given the hart's address space, which is all an
/// unprivileged call may touch, so it can read strings out of the guest and
/// push results back.
pub const ECallee = struct {
    pub const Handler = fn (ctx: ?*anyopaque, space: *Space, number: u64, args: [6]u64) EcallResult;
    handler: *const Handler,
    ctx: ?*anyopaque = null,
};

/// VM pairs a hart with its address space and the host-side run state.
pub const VM = struct {
    memory: Space,
    /// ecall is the environment-call handler; when null an `ecall` returns
    /// -ENOSYS in a0.
    ecall: ?ECallee = null,

    state: ThreadState,
    /// time backs the read-only `time` CSR. It is a platform-provided
    /// wall-clock counter, not hart state, so the embedder owns it; the
    /// default of 0 is a valid (if uninteresting) platform timer.
    time: u64,

    /// run_state is the machine's execution state. The states are mutually
    /// exclusive, so they are one value rather than a flag plus a reason;
    /// `halted` is derived from it.
    run_state: RunState = .running,

    /// Fault describes a synchronous exception the hart could not resolve.
    /// It is host state: an unprivileged hart has no architectural trap
    /// vector of its own.
    pub const Fault = struct {
        pc: u64,
        kind: Exception,
        value: u64 = 0,
    };

    /// RunState is the machine's execution state.
    pub const RunState = union(enum) {
        /// The hart can fetch and execute.
        running,
        /// A synchronous exception the hart could not resolve; `Fault` says
        /// which and where.
        trapped: Fault,
        /// The embedder asked the machine to stop, e.g. an ecall handler
        /// returned `.halt` for a process exit.
        halted,
    };

    pub fn init(state: ThreadState, memory: Space) VM {
        return .{
            .state = state,
            .memory = memory,
            .time = 0,
        };
    }

    /// halted reports whether the machine has stopped. It is derived from
    /// `run_state`, so there is no separate boolean to keep in sync.
    pub fn halted(self: *const VM) bool {
        return switch (self.run_state) {
            .running => false,
            else => true,
        };
    }

    /// fault returns the exception that trapped the machine, if one did.
    pub fn fault(self: *const VM) ?Fault {
        return switch (self.run_state) {
            .trapped => |f| f,
            else => null,
        };
    }

    /// unhalt clears a host-requested halt so the machine can run again. An
    /// ecall handler uses it to unblock another hart after a NOTIFY. A
    /// trapped machine is left alone, so a fault cannot be resumed away.
    pub fn unhalt(self: *VM) void {
        switch (self.run_state) {
            .halted => self.run_state = .running,
            else => {},
        }
    }

    /// run returns the number of cycles run.
    /// if run returns 0 it means the machine was halted before the call to run.
    pub fn run(self: *VM, max_cycles: u64) u64 {
        var count: u64 = 0;
        while (count < max_cycles) {
            if (self.halted()) break;
            self.step() catch break;
            count += 1;
        }
        return count;
    }

    /// step executes one instruction. On a trap it records the fault once and
    /// returns the error; a successful step retires an instruction.
    pub fn step(self: *VM) Exception!void {
        const state = &self.state;
        if (self.halted()) return error.Halted;

        const pc = state.pc;
        const raw = self.memory.loadH(pc) catch return record(self, pc, error.InstructionFault);

        var len: u64 = 4;
        var inst: u32 = undefined;
        if ((raw & 0x3) != 0x3) {
            inst = expand(raw) orelse return record(self, pc, error.IllegalInstruction);
            len = 2;
        } else {
            inst = @truncate(self.memory.loadW(pc) catch return record(self, pc, error.InstructionFault));
        }

        execute(self, inst, len) catch |err| return record(self, pc, err);
        state.cycle +%= 1;
        state.instret +%= 1;
    }
};

fn record(vm: *VM, pc: u64, err: Exception) Exception {
    switch (vm.run_state) {
        .running => vm.run_state = .{ .trapped = .{ .pc = pc, .kind = err } },
        else => {},
    }
    return err;
}

// --- bit helpers -----------------------------------------------------------

inline fn bits(inst: u32, comptime hi: u5, comptime lo: u5) u32 {
    return (inst >> lo) & ((@as(u32, 1) << (hi - lo + 1)) - 1);
}

inline fn rd(inst: u32) usize {
    return @intCast(bits(inst, 11, 7));
}
inline fn rs1(inst: u32) usize {
    return @intCast(bits(inst, 19, 15));
}
inline fn rs2(inst: u32) usize {
    return @intCast(bits(inst, 24, 20));
}

fn sext(value: u64, comptime width: u6) i64 {
    const shift: u6 = @intCast(64 - @as(u7, width));
    return @as(i64, @bitCast(value << shift)) >> shift;
}

fn immI(inst: u32) i64 {
    return sext(bits(inst, 31, 20), 12);
}
fn immS(inst: u32) i64 {
    return sext((@as(u64, bits(inst, 31, 25)) << 5) | bits(inst, 11, 7), 12);
}
fn immB(inst: u32) i64 {
    const v = (@as(u64, bits(inst, 31, 31)) << 12) |
        (@as(u64, bits(inst, 7, 7)) << 11) |
        (@as(u64, bits(inst, 30, 25)) << 5) |
        (@as(u64, bits(inst, 11, 8)) << 1);
    return sext(v, 13);
}
fn immU(inst: u32) i64 {
    return @as(i32, @bitCast(inst & 0xffff_f000));
}
fn immJ(inst: u32) i64 {
    const v = (@as(u64, bits(inst, 31, 31)) << 20) |
        (@as(u64, bits(inst, 19, 12)) << 12) |
        (@as(u64, bits(inst, 20, 20)) << 11) |
        (@as(u64, bits(inst, 30, 21)) << 1);
    return sext(v, 21);
}

inline fn asU(v: i64) u64 {
    return @bitCast(v);
}
inline fn asI(v: u64) i64 {
    return @bitCast(v);
}

// --- register file ---------------------------------------------------------

inline fn get(state: *const ThreadState, i: usize) u64 {
    return state.x(i);
}
inline fn put(state: *ThreadState, i: usize, v: u64) void {
    state.setX(i, v);
}
inline fn getf(state: *const ThreadState, i: usize) u64 {
    return state.ext_F.f(i);
}
inline fn putf(state: *ThreadState, i: usize, v: u64) void {
    state.ext_F.setF(i, v);
}

// --- memory ----------------------------------------------------------------

fn load8(vm: *VM, addr: u64, signed: bool) Exception!u64 {
    const b = vm.memory.loadB(addr) catch return error.LoadFault;
    return if (signed) asU(@as(i64, @as(i8, @bitCast(b)))) else b;
}
fn load16(vm: *VM, addr: u64, signed: bool) Exception!u64 {
    const h = vm.memory.loadH(addr) catch return error.LoadFault;
    return if (signed) asU(@as(i64, @as(i16, @bitCast(h)))) else h;
}
fn load32(vm: *VM, addr: u64, signed: bool) Exception!u64 {
    var v: u32 = 0;
    for (0..4) |i| v |= @as(u32, vm.memory.loadB(addr + i) catch return error.LoadFault) << @intCast(8 * i);
    return if (signed) asU(@as(i64, @as(i32, @bitCast(v)))) else v;
}
fn load64(vm: *VM, addr: u64) Exception!u64 {
    return vm.memory.loadW(addr) catch error.LoadFault;
}
fn store8(vm: *VM, addr: u64, v: u64) Exception!void {
    vm.memory.storeB(addr, @truncate(v)) catch return error.StoreFault;
}
fn store16(vm: *VM, addr: u64, v: u64) Exception!void {
    for (0..2) |i| vm.memory.storeB(addr + i, @truncate(v >> @intCast(8 * i))) catch return error.StoreFault;
}
fn store32(vm: *VM, addr: u64, v: u64) Exception!void {
    for (0..4) |i| vm.memory.storeB(addr + i, @truncate(v >> @intCast(8 * i))) catch return error.StoreFault;
}
fn store64(vm: *VM, addr: u64, v: u64) Exception!void {
    vm.memory.storeW(addr, v) catch return error.StoreFault;
}

// --- dispatch --------------------------------------------------------------

fn execute(vm: *VM, inst: u32, len: u64) Exception!void {
    const state = &vm.state;
    const opcode = bits(inst, 6, 0);
    const next = state.pc +% len;
    switch (opcode) {
        0x37 => { // LUI
            put(state, rd(inst), asU(immU(inst)));
            state.pc = next;
        },
        0x17 => { // AUIPC
            put(state, rd(inst), state.pc +% asU(immU(inst)));
            state.pc = next;
        },
        0x6f => { // JAL
            const target = state.pc +% asU(immJ(inst));
            put(state, rd(inst), next);
            state.pc = target;
        },
        0x67 => { // JALR
            const target = (get(state, rs1(inst)) +% asU(immI(inst))) & ~@as(u64, 1);
            put(state, rd(inst), next);
            state.pc = target;
        },
        0x63 => { // BRANCH
            const a = get(state, rs1(inst));
            const b = get(state, rs2(inst));
            const taken = switch (bits(inst, 14, 12)) {
                0b000 => a == b,
                0b001 => a != b,
                0b100 => asI(a) < asI(b),
                0b101 => asI(a) >= asI(b),
                0b110 => a < b,
                0b111 => a >= b,
                else => return error.IllegalInstruction,
            };
            state.pc = if (taken) state.pc +% asU(immB(inst)) else next;
        },
        0x03 => { // LOAD
            const addr = get(state, rs1(inst)) +% asU(immI(inst));
            const v: u64 = switch (bits(inst, 14, 12)) {
                0b000 => try load8(vm, addr, true),
                0b001 => try load16(vm, addr, true),
                0b010 => try load32(vm, addr, true),
                0b011 => try load64(vm, addr),
                0b100 => try load8(vm, addr, false),
                0b101 => try load16(vm, addr, false),
                0b110 => try load32(vm, addr, false),
                else => return error.IllegalInstruction,
            };
            put(state, rd(inst), v);
            state.pc = next;
        },
        0x23 => { // STORE
            const addr = get(state, rs1(inst)) +% asU(immS(inst));
            const v = get(state, rs2(inst));
            switch (bits(inst, 14, 12)) {
                0b000 => try store8(vm, addr, v),
                0b001 => try store16(vm, addr, v),
                0b010 => try store32(vm, addr, v),
                0b011 => try store64(vm, addr, v),
                else => return error.IllegalInstruction,
            }
            // Any store can invalidate an outstanding load-reserved set.
            state.ext_A.clear();
            state.pc = next;
        },
        0x13 => { // OP-IMM
            const a = get(state, rs1(inst));
            const imm = immI(inst);
            const shamt: u6 = @intCast(bits(inst, 25, 20) & 0x3f);
            const v: u64 = switch (bits(inst, 14, 12)) {
                0b000 => a +% asU(imm),
                0b010 => asU(if (asI(a) < imm) @as(i64, 1) else 0),
                0b011 => @intFromBool(a < asU(imm)),
                0b100 => a ^ asU(imm),
                0b110 => a | asU(imm),
                0b111 => a & asU(imm),
                0b001 => a << shamt,
                0b101 => if (bits(inst, 31, 26) == 0) a >> shamt else asU(asI(a) >> shamt),
                else => return error.IllegalInstruction,
            };
            put(state, rd(inst), v);
            state.pc = next;
        },
        0x1b => { // OP-IMM-32
            const a = get(state, rs1(inst));
            const shamt: u5 = @intCast(bits(inst, 24, 20));
            const aw: u32 = @truncate(a);
            const v: u32 = switch (bits(inst, 14, 12)) {
                0b000 => aw +% @as(u32, @bitCast(@as(i32, @truncate(immI(inst))))),
                0b001 => aw << shamt,
                0b101 => if (bits(inst, 31, 25) == 0) aw >> shamt else @bitCast(@as(i32, @bitCast(aw)) >> shamt),
                else => return error.IllegalInstruction,
            };
            put(state, rd(inst), asU(@as(i64, @as(i32, @bitCast(v)))));
            state.pc = next;
        },
        0x33 => { // OP
            const a = get(state, rs1(inst));
            const b = get(state, rs2(inst));
            const f3 = bits(inst, 14, 12);
            const f7 = bits(inst, 31, 25);
            var v: u64 = undefined;
            if (f7 == 0x01) {
                v = switch (f3) {
                    0b000 => a *% b,
                    0b001 => @bitCast(@as(i64, @truncate(@as(i128, asI(a)) * @as(i128, asI(b)) >> 64))),
                    0b010 => @bitCast(@as(i64, @truncate(@as(i128, asI(a)) * @as(i128, b) >> 64))),
                    0b011 => @as(u64, @truncate(@as(u128, a) * @as(u128, b) >> 64)),
                    0b100 => if (b == 0) ~@as(u64, 0) else if (a == asU(std.math.minInt(i64)) and b == ~@as(u64, 0)) a else asU(@divTrunc(asI(a), asI(b))),
                    0b101 => if (b == 0) ~@as(u64, 0) else a / b,
                    0b110 => if (b == 0) a else if (a == asU(std.math.minInt(i64)) and b == ~@as(u64, 0)) 0 else asU(@rem(asI(a), asI(b))),
                    0b111 => if (b == 0) a else a % b,
                    else => return error.IllegalInstruction,
                };
            } else {
                const alt = (f7 & 0x20) != 0;
                v = switch (f3) {
                    0b000 => if (alt) a -% b else a +% b,
                    0b001 => if (alt) return error.IllegalInstruction else a << @intCast(b & 0x3f),
                    0b010 => @intFromBool(asI(a) < asI(b)),
                    0b011 => @intFromBool(a < b),
                    0b100 => a ^ b,
                    0b101 => if (alt) asU(asI(a) >> @intCast(b & 0x3f)) else a >> @intCast(b & 0x3f),
                    0b110 => a | b,
                    0b111 => a & b,
                    else => return error.IllegalInstruction,
                };
            }
            put(state, rd(inst), v);
            state.pc = next;
        },
        0x3b => { // OP-32
            const a: u32 = @truncate(get(state, rs1(inst)));
            const b: u32 = @truncate(get(state, rs2(inst)));
            const f3 = bits(inst, 14, 12);
            const f7 = bits(inst, 31, 25);
            const alt = (f7 & 0x20) != 0;
            const v: u32 = switch (f3) {
                0b000 => if (alt) a -% b else a +% b,
                0b001 => a << @intCast(b & 0x1f),
                0b101 => if (alt) @bitCast(@as(i32, @bitCast(a)) >> @intCast(b & 0x1f)) else a >> @intCast(b & 0x1f),
                else => if (f7 == 0x01) switch (f3) {
                    0b000 => a *% b,
                    0b100 => if (b == 0) @as(u32, @bitCast(@as(i32, -1))) else @bitCast(@divTrunc(@as(i32, @bitCast(a)), @as(i32, @bitCast(b)))),
                    0b101 => if (b == 0) @as(u32, @bitCast(@as(i32, -1))) else a / b,
                    0b110 => if (b == 0) a else @bitCast(@rem(@as(i32, @bitCast(a)), @as(i32, @bitCast(b)))),
                    0b111 => if (b == 0) a else a % b,
                    else => return error.IllegalInstruction,
                } else return error.IllegalInstruction,
            };
            put(state, rd(inst), asU(@as(i64, @as(i32, @bitCast(v)))));
            state.pc = next;
        },
        0x0f => { // MISC-MEM: fence/fence.i are no-ops on a single hart
            state.pc = next;
        },
        0x73 => try executeSystem(vm, inst, len),
        0x2f => { // AMO
            try executeAmo(vm, inst);
        },
        0x07 => { // LOAD-FP
            const addr = get(state, rs1(inst)) +% asU(immI(inst));
            switch (bits(inst, 14, 12)) {
                0b010 => {
                    const raw = try load32(vm, addr, false);
                    putf(state, rd(inst), 0xffff_ffff_0000_0000 | raw);
                },
                0b011 => putf(state, rd(inst), try load64(vm, addr)),
                else => return error.IllegalInstruction,
            }
            state.pc = next;
        },
        0x27 => { // STORE-FP
            const addr = get(state, rs1(inst)) +% asU(immS(inst));
            switch (bits(inst, 14, 12)) {
                0b010 => try store32(vm, addr, getf(state, rs2(inst))),
                0b011 => try store64(vm, addr, getf(state, rs2(inst))),
                else => return error.IllegalInstruction,
            }
            state.ext_A.clear();
            state.pc = next;
        },
        0x43, 0x47, 0x4b, 0x4f => { // FMADD family
            try executeFma(vm, inst, opcode);
        },
        0x53 => { // OP-FP
            try executeFp(vm, inst);
        },
        else => return error.IllegalInstruction,
    }
}

// --- SYSTEM ----------------------------------------------------------------

fn executeSystem(vm: *VM, inst: u32, len: u64) Exception!void {
    const state = &vm.state;
    const next = state.pc +% len;
    switch (bits(inst, 14, 12)) {
        0b000 => switch (bits(inst, 31, 20)) {
            0 => try executeEcall(vm),
            1 => return error.Breakpoint, // ebreak: an unhandled breakpoint exception
            else => return error.IllegalInstruction,
        },
        else => try executeCsr(vm, inst),
    }
    switch (vm.run_state) {
        .running => state.pc = next,
        else => {},
    }
}

fn executeEcall(vm: *VM) Exception!void {
    const state = &vm.state;
    const number = get(state, 17); // a7
    var args: [6]u64 = undefined;
    for (0..6) |i| args[i] = get(state, 10 + i);
    const result: EcallResult = if (vm.ecall) |e|
        e.handler(e.ctx, &vm.memory, number, args)
    else
        .{ .ret = -38 }; // -ENOSYS
    switch (result) {
        .ret => |v| state.setX(10, asU(v)),
        .halt => vm.run_state = .halted,
    }
}

fn executeCsr(vm: *VM, inst: u32) Exception!void {
    const state = &vm.state;
    const csr = bits(inst, 31, 20);
    const f3 = bits(inst, 14, 12);
    const current: ?u64 = switch (csr) {
        0x001 => state.ext_F.fcsr & 0x1f,
        0x002 => (state.ext_F.fcsr >> 5) & 0x7,
        0x003 => state.ext_F.fcsr,
        0xc00 => state.cycle,
        0xc01 => vm.time, // platform-provided wall clock
        0xc02 => state.instret,
        else => if (csr >= 0xc03 and csr <= 0xc1f) 0 else null,
    };
    if (current == null) return error.IllegalInstruction;
    const old = current.?;

    const is_imm = (f3 & 0b100) != 0;
    const source: u64 = if (is_imm) bits(inst, 19, 15) else get(state, rs1(inst));

    var new = old;
    const write = switch (f3) {
        0b001, 0b101 => true,
        0b010, 0b011, 0b110, 0b111 => source != 0,
        else => return error.IllegalInstruction,
    };
    switch (f3 & 0b011) {
        0b01 => new = source,
        0b10 => new = old | source,
        0b11 => new = old & ~source,
        else => unreachable,
    }

    if (write or (f3 & 0b011) == 0b01) switch (csr) {
        0x001 => state.ext_F.fcsr = (state.ext_F.fcsr & ~@as(u32, 0x1f)) | @as(u32, @truncate(new & 0x1f)),
        0x002 => state.ext_F.fcsr = (state.ext_F.fcsr & ~@as(u32, 0xe0)) | (@as(u32, @truncate(new & 0x7)) << 5),
        0x003 => state.ext_F.fcsr = @truncate(new),
        else => {},
    };

    // rd == x0 suppresses the read.
    if (rd(inst) != 0) put(state, rd(inst), old);
}

// --- Atomics ---------------------------------------------------------------

fn executeAmo(vm: *VM, inst: u32) Exception!void {
    const state = &vm.state;
    const next = state.pc +% 4;
    const f3 = bits(inst, 14, 12);
    const width: u6 = switch (f3) {
        0b010 => 4,
        0b011 => 8,
        else => return error.IllegalInstruction,
    };
    const addr = get(state, rs1(inst));
    if (addr % width != 0) return error.LoadFault;
    const src = get(state, rs2(inst));
    const funct5 = bits(inst, 31, 27);

    const old: u64 = switch (width) {
        4 => try load32(vm, addr, false),
        8 => try load64(vm, addr),
        else => unreachable,
    };

    var rdv: u64 = old; // AMO and LR write the old value to rd
    switch (funct5) {
        0b00010 => { // LR
            state.ext_A.reserve(addr);
        },
        0b00011 => { // SC
            if (state.ext_A.matches(addr)) {
                if (width == 4) try store32(vm, addr, src) else try store64(vm, addr, src);
                rdv = 0;
            } else {
                rdv = 1;
            }
            state.ext_A.clear();
        },
        else => {
            const s: u64 = if (width == 4) @as(u64, @truncate(src)) else src;
            const o: u64 = if (width == 4) @as(u64, @as(u32, @truncate(old))) else old;
            const new: u64 = switch (funct5) {
                0b00001 => s, // AMOSWAP
                0b00000 => o +% s, // AMOADD
                0b00100 => o ^ s, // AMOXOR
                0b01100 => o & s, // AMOAND
                0b01000 => o | s, // AMOOR
                0b10000 => if (width == 4) asU(@as(i64, @min(@as(i32, @bitCast(@as(u32, @intCast(o)))), @as(i32, @bitCast(@as(u32, @intCast(s))))))) else asU(@min(asI(o), asI(s))), // AMOMIN
                0b10100 => if (width == 4) asU(@as(i64, @max(@as(i32, @bitCast(@as(u32, @intCast(o)))), @as(i32, @bitCast(@as(u32, @intCast(s))))))) else asU(@max(asI(o), asI(s))), // AMOMAX
                0b11000 => if (width == 4) @min(@as(u32, @intCast(o)), @as(u32, @intCast(s))) else @min(o, s), // AMOMINU
                0b11100 => if (width == 4) @max(@as(u32, @intCast(o)), @as(u32, @intCast(s))) else @max(o, s), // AMOMAXU
                else => return error.IllegalInstruction,
            };
            if (width == 4) try store32(vm, addr, new) else try store64(vm, addr, new);
        },
    }

    // AMO*.W and LR.W sign-extend the 32-bit value written to rd; SC.W writes
    // 0 or 1, which do not need it.
    const out: u64 = if (width == 4 and funct5 != 0b00011)
        asU(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(rdv))))))
    else
        rdv;
    put(state, rd(inst), out);
    // A non-LR atomic also breaks any outstanding reservation set.
    if (funct5 != 0b00010) state.ext_A.clear();
    state.pc = next;
}

// --- Floating point --------------------------------------------------------

const f32_canonical_nan: f32 = @bitCast(@as(u32, 0x7fc0_0000));
const f64_canonical_nan: f64 = @bitCast(@as(u64, 0x7ff8_0000_0000_0000));

/// box32 NaN-boxes a single into the low 32 bits of a floating-point register.
fn box32(v: f32) u64 {
    return 0xffff_ffff_0000_0000 | @as(u64, @as(u32, @bitCast(v)));
}

fn rm(state: *const ThreadState) u3 {
    const m: u3 = @truncate((state.ext_F.fcsr >> 5) & 0x7);
    return if (m == 0b111) 0 else m; // dynamic with no frm set -> round to nearest even
}

fn setFflags(state: *ThreadState, mask: u32) void {
    state.ext_F.fcsr |= mask & 0x1f;
}

fn nanF32(v: f32) bool {
    return (v != v);
}
fn nanF64(v: f64) bool {
    return (v != v);
}

fn minF32(a: f32, b: f32) f32 {
    if (nanF32(a) and nanF32(b)) return f32_canonical_nan;
    if (nanF32(a)) return b;
    if (nanF32(b)) return a;
    if (a == 0 and b == 0) return if (std.math.signbit(a)) a else b;
    return @min(a, b);
}
fn maxF32(a: f32, b: f32) f32 {
    if (nanF32(a) and nanF32(b)) return f32_canonical_nan;
    if (nanF32(a)) return b;
    if (nanF32(b)) return a;
    if (a == 0 and b == 0) return if (std.math.signbit(a)) b else a;
    return @max(a, b);
}
fn minF64(a: f64, b: f64) f64 {
    if (nanF64(a) and nanF64(b)) return f64_canonical_nan;
    if (nanF64(a)) return b;
    if (nanF64(b)) return a;
    if (a == 0 and b == 0) return if (std.math.signbit(a)) a else b;
    return @min(a, b);
}
fn maxF64(a: f64, b: f64) f64 {
    if (nanF64(a) and nanF64(b)) return f64_canonical_nan;
    if (nanF64(a)) return b;
    if (nanF64(b)) return a;
    if (a == 0 and b == 0) return if (std.math.signbit(a)) b else a;
    return @max(a, b);
}

fn roundNearestEven(v: f64) f64 {
    const fl = @floor(v);
    const diff = v - fl;
    if (diff < 0.5) return fl;
    if (diff > 0.5) return fl + 1;
    return if (@mod(fl, 2.0) == 0) fl else fl + 1;
}
fn roundNearestMaxMag(v: f64) f64 {
    const fl = @floor(v);
    const diff = v - fl;
    if (diff < 0.5) return fl;
    if (diff > 0.5) return fl + 1;
    return if (v < 0) fl else fl + 1;
}
fn roundBy(v: f64, m: u3) f64 {
    return switch (m) {
        0b000 => roundNearestEven(v),
        0b001 => @trunc(v),
        0b010 => @floor(v),
        0b011 => @ceil(v),
        0b100 => roundNearestMaxMag(v),
        else => v,
    };
}

const SignedCvt = struct { value: i64, invalid: bool, inexact: bool };
const UnsignedCvt = struct { value: u64, invalid: bool, inexact: bool };

fn toSigned(comptime T: type, v: f64, m: u3) SignedCvt {
    const n = @typeInfo(T).int.bits;
    const upper: f64 = std.math.pow(f64, 2.0, @floatFromInt(n - 1));
    if (nanF64(v)) return .{ .value = std.math.maxInt(T), .invalid = true, .inexact = false };
    if (v == std.math.inf(f64)) return .{ .value = std.math.maxInt(T), .invalid = true, .inexact = false };
    if (v == -std.math.inf(f64)) return .{ .value = std.math.minInt(T), .invalid = true, .inexact = false };
    const r = roundBy(v, m);
    if (r >= upper) return .{ .value = std.math.maxInt(T), .invalid = true, .inexact = true };
    if (r < -upper) return .{ .value = std.math.minInt(T), .invalid = true, .inexact = true };
    const iv: T = @intFromFloat(r);
    return .{ .value = iv, .invalid = false, .inexact = (r != v) };
}

fn toUnsigned(comptime T: type, v: f64, m: u3) UnsignedCvt {
    const n = @typeInfo(T).int.bits;
    const upper: f64 = std.math.pow(f64, 2.0, @floatFromInt(n));
    if (nanF64(v)) return .{ .value = std.math.maxInt(T), .invalid = true, .inexact = false };
    if (v == std.math.inf(f64)) return .{ .value = std.math.maxInt(T), .invalid = true, .inexact = false };
    if (v == -std.math.inf(f64)) return .{ .value = 0, .invalid = true, .inexact = false };
    const r = roundBy(v, m);
    if (r >= upper or r < 0) return .{ .value = if (r < 0) 0 else std.math.maxInt(T), .invalid = true, .inexact = true };
    const iv: T = @intFromFloat(r);
    return .{ .value = iv, .invalid = false, .inexact = (r != v) };
}

fn fclass32(v: f32) u64 {
    const sign = std.math.signbit(v);
    if (nanF32(v)) return if (isSigNanF32(v)) 1 << 8 else 1 << 9;
    if (v == std.math.inf(f32)) return if (sign) 1 << 0 else 1 << 7;
    if (v == 0) return if (sign) 1 << 3 else 1 << 4;
    if (isSubnormal32(v)) return if (sign) 1 << 2 else 1 << 5;
    return if (sign) 1 << 1 else 1 << 6;
}
fn fclass64(v: f64) u64 {
    const sign = std.math.signbit(v);
    if (nanF64(v)) return if (isSigNanF64(v)) 1 << 8 else 1 << 9;
    if (v == std.math.inf(f64)) return if (sign) 1 << 0 else 1 << 7;
    if (v == 0) return if (sign) 1 << 3 else 1 << 4;
    if (isSubnormal64(v)) return if (sign) 1 << 2 else 1 << 5;
    return if (sign) 1 << 1 else 1 << 6;
}
fn isSigNanF32(v: f32) bool {
    const b: u32 = @bitCast(v);
    return (b & 0x7f80_0000) == 0x7f80_0000 and (b & 0x007f_ffff) != 0 and (b & 0x0040_0000) == 0;
}
fn isSigNanF64(v: f64) bool {
    const b: u64 = @bitCast(v);
    return (b & 0x7ff0_0000_0000_0000) == 0x7ff0_0000_0000_0000 and (b & 0x000f_ffff_ffff_ffff) != 0 and (b & 0x0008_0000_0000_0000) == 0;
}
fn isSubnormal32(v: f32) bool {
    const b: u32 = @bitCast(v);
    return (b & 0x7f80_0000) == 0 and (b & 0x007f_ffff) != 0;
}
fn isSubnormal64(v: f64) bool {
    const b: u64 = @bitCast(v);
    return (b & 0x7ff0_0000_0000_0000) == 0 and (b & 0x000f_ffff_ffff_ffff) != 0;
}

fn executeFma(vm: *VM, inst: u32, opcode: u32) Exception!void {
    const state = &vm.state;
    const next = state.pc +% 4;
    const fmt = bits(inst, 26, 25);
    const f3 = bits(inst, 14, 12);
    const a = getf(state, rs1(inst));
    const b = getf(state, rs2(inst));
    const c = getf(state, @intCast(bits(inst, 31, 27)));
    const m = rm(state);
    switch (fmt) {
        0b00 => {
            const av: f32 = @bitCast(@as(u32, @truncate(a)));
            const bv: f32 = @bitCast(@as(u32, @truncate(b)));
            const cv: f32 = @bitCast(@as(u32, @truncate(c)));
            // The negated forms negate the multiplicand, not the sum, so the
            // sign of a zero result stays right.
            const nega = (opcode == 0x4b or opcode == 0x4f); // FNMSUB, FNMADD
            const negc = (opcode == 0x47 or opcode == 0x4f); // FMSUB, FNMADD
            const prod = @mulAdd(f32, if (nega) -av else av, bv, if (negc) -cv else cv);
            _ = f3;
            _ = m;
            putf(state, rd(inst), box32(prod));
        },
        0b01 => {
            const av: f64 = @bitCast(a);
            const bv: f64 = @bitCast(b);
            const cv: f64 = @bitCast(c);
            const nega = (opcode == 0x4b or opcode == 0x4f);
            const negc = (opcode == 0x47 or opcode == 0x4f);
            const prod = @mulAdd(f64, if (nega) -av else av, bv, if (negc) -cv else cv);
            _ = f3;
            _ = m;
            putf(state, rd(inst), @as(u64, @bitCast(prod)));
        },
        else => return error.IllegalInstruction,
    }
    state.pc = next;
}

fn executeFp(vm: *VM, inst: u32) Exception!void {
    const state = &vm.state;
    const next = state.pc +% 4;
    const f7 = bits(inst, 31, 25);
    const f3 = bits(inst, 14, 12);
    const i1v = rs1(inst);
    const i2v = rs2(inst);
    const d = rd(inst);
    const m = rm(state);

    switch (f7) {
        0x00, 0x01, 0x04, 0x05, 0x08, 0x09, 0x0c, 0x0d => {
            const single = (f7 & 1) == 0;
            if (single) {
                const a: f32 = @bitCast(@as(u32, @truncate(getf(state, i1v))));
                const b: f32 = @bitCast(@as(u32, @truncate(getf(state, i2v))));
                const v: f32 = switch (f7) {
                    0x00 => a + b,
                    0x04 => a - b,
                    0x08 => a * b,
                    0x0c => blk: {
                        if (b == 0 and !nanF32(a)) setFflags(state, 0x8);
                        break :blk a / b;
                    },
                    else => unreachable,
                };
                putf(state, d, box32(v));
            } else {
                const a: f64 = @bitCast(getf(state, i1v));
                const b: f64 = @bitCast(getf(state, i2v));
                const v: f64 = switch (f7) {
                    0x01 => a + b,
                    0x05 => a - b,
                    0x09 => a * b,
                    0x0d => blk: {
                        if (b == 0 and !nanF64(a)) setFflags(state, 0x8);
                        break :blk a / b;
                    },
                    else => unreachable,
                };
                putf(state, d, @as(u64, @bitCast(v)));
            }
        },
        0x2c, 0x2d => {
            if (f7 == 0x2c) {
                const a: f32 = @bitCast(@as(u32, @truncate(getf(state, i1v))));
                const v = if (a < 0) f32_canonical_nan else @sqrt(a);
                if (a < 0) setFflags(state, 0x10);
                putf(state, d, box32(v));
            } else {
                const a: f64 = @bitCast(getf(state, i1v));
                const v = if (a < 0) f64_canonical_nan else @sqrt(a);
                if (a < 0) setFflags(state, 0x10);
                putf(state, d, @as(u64, @bitCast(v)));
            }
        },
        0x10, 0x11 => {
            if (f7 == 0x10) {
                const a: u32 = @truncate(getf(state, i1v));
                const b: u32 = @truncate(getf(state, i2v));
                const sign = switch (f3) {
                    0b000 => b,
                    0b001 => ~b,
                    0b010 => a ^ b,
                    else => return error.IllegalInstruction,
                };
                const v = (a & 0x7fff_ffff) | (sign & 0x8000_0000);
                putf(state, d, box32(@bitCast(v)));
            } else {
                const a = getf(state, i1v);
                const b = getf(state, i2v);
                const sign = switch (f3) {
                    0b000 => b,
                    0b001 => ~b,
                    0b010 => a ^ b,
                    else => return error.IllegalInstruction,
                };
                putf(state, d, (a & 0x7fff_ffff_ffff_ffff) | (sign & 0x8000_0000_0000_0000));
            }
        },
        0x14, 0x15 => {
            if (f7 == 0x14) {
                const a: f32 = @bitCast(@as(u32, @truncate(getf(state, i1v))));
                const b: f32 = @bitCast(@as(u32, @truncate(getf(state, i2v))));
                const v = if (f3 == 0b000) minF32(a, b) else maxF32(a, b);
                putf(state, d, box32(v));
            } else {
                const a: f64 = @bitCast(getf(state, i1v));
                const b: f64 = @bitCast(getf(state, i2v));
                const v = if (f3 == 0b000) minF64(a, b) else maxF64(a, b);
                putf(state, d, @as(u64, @bitCast(v)));
            }
        },
        0x20, 0x21 => {
            // FCVT.S.D (0x20, rs2=1) and FCVT.D.S (0x21, rs2=0).
            if (f7 == 0x20 and i2v == 1) {
                const v: f32 = @floatCast(@as(f64, @bitCast(getf(state, i1v))));
                putf(state, d, box32(v));
            } else if (f7 == 0x21 and i2v == 0) {
                const v: f64 = @floatCast(@as(f32, @bitCast(@as(u32, @truncate(getf(state, i1v))))));
                putf(state, d, @as(u64, @bitCast(v)));
            } else return error.IllegalInstruction;
        },
        0x50, 0x51 => {
            const single = f7 == 0x50;
            const a: f64 = if (single)
                @floatCast(@as(f32, @bitCast(@as(u32, @truncate(getf(state, i1v))))))
            else
                @as(f64, @bitCast(getf(state, i1v)));
            const b: f64 = if (single)
                @floatCast(@as(f32, @bitCast(@as(u32, @truncate(getf(state, i2v))))))
            else
                @as(f64, @bitCast(getf(state, i2v)));
            const v: u64 = switch (f3) {
                0b000 => @intFromBool(a <= b),
                0b001 => @intFromBool(a < b),
                0b010 => @intFromBool(a == b),
                else => return error.IllegalInstruction,
            };
            if ((nanF64(a) or nanF64(b)) and f3 != 0b010) setFflags(state, 0x10);
            put(state, d, v);
        },
        0x60, 0x61 => {
            // FCVT.W/WU/L/LU.S|D: rs2 selects the destination integer type.
            const single = f7 == 0x60;
            const v: f64 = if (single)
                @floatCast(@as(f32, @bitCast(@as(u32, @truncate(getf(state, i1v))))))
            else
                @as(f64, @bitCast(getf(state, i1v)));
            switch (i2v) {
                0b00000 => {
                    const r = toSigned(i32, v, m);
                    if (r.invalid) setFflags(state, 0x10);
                    if (r.inexact) setFflags(state, 0x1);
                    put(state, d, asU(@as(i64, r.value)));
                },
                0b00001 => {
                    const r = toUnsigned(u32, v, m);
                    if (r.invalid) setFflags(state, 0x10);
                    if (r.inexact) setFflags(state, 0x1);
                    put(state, d, asU(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(r.value)))))));
                },
                0b00010 => {
                    const r = toSigned(i64, v, m);
                    if (r.invalid) setFflags(state, 0x10);
                    if (r.inexact) setFflags(state, 0x1);
                    put(state, d, asU(r.value));
                },
                0b00011 => {
                    const r = toUnsigned(u64, v, m);
                    if (r.invalid) setFflags(state, 0x10);
                    if (r.inexact) setFflags(state, 0x1);
                    put(state, d, r.value);
                },
                else => return error.IllegalInstruction,
            }
        },
        0x68, 0x69 => {
            // FCVT.S|D.W/WU/L/LU.
            const single = f7 == 0x68;
            const src: u64 = switch (i2v) {
                0b00000 => asU(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(get(state, i1v))))))),
                0b00001 => @as(u32, @truncate(get(state, i1v))),
                0b00010 => get(state, i1v),
                0b00011 => get(state, i1v),
                else => return error.IllegalInstruction,
            };
            if (single) {
                const v: f32 = switch (i2v) {
                    0b00000 => @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(src))))),
                    0b00001 => @floatFromInt(@as(u32, @truncate(src))),
                    0b00010 => @floatFromInt(@as(i64, @bitCast(src))),
                    0b00011 => @floatFromInt(src),
                    else => unreachable,
                };
                putf(state, d, box32(v));
            } else {
                const v: f64 = switch (i2v) {
                    0b00000 => @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(src))))),
                    0b00001 => @floatFromInt(@as(u32, @truncate(src))),
                    0b00010 => @floatFromInt(@as(i64, @bitCast(src))),
                    0b00011 => @floatFromInt(src),
                    else => unreachable,
                };
                putf(state, d, @as(u64, @bitCast(v)));
            }
        },
        0x70, 0x71 => {
            if (f3 == 0b000 and i2v == 0) {
                // FMV.X.W / FMV.X.D
                if (f7 == 0x70) {
                    put(state, d, asU(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(getf(state, i1v))))))));
                } else {
                    put(state, d, getf(state, i1v));
                }
            } else if (f3 == 0b001 and i2v == 0) {
                // FCLASS.S / FCLASS.D
                if (f7 == 0x70) {
                    put(state, d, fclass32(@bitCast(@as(u32, @truncate(getf(state, i1v))))));
                } else {
                    put(state, d, fclass64(@bitCast(getf(state, i1v))));
                }
            } else return error.IllegalInstruction;
        },
        0x78, 0x79 => {
            if (f3 == 0b000 and i2v == 0) {
                if (f7 == 0x78) {
                    putf(state, d, 0xffff_ffff_0000_0000 | @as(u64, @as(u32, @truncate(get(state, i1v)))));
                } else {
                    putf(state, d, get(state, i1v));
                }
            } else return error.IllegalInstruction;
        },
        else => return error.IllegalInstruction,
    }
    state.pc = next;
}

// --- Compressed instructions ----------------------------------------------

/// expand rewrites a 16-bit compressed instruction into an equivalent 32-bit
/// instruction. It returns null for a reserved encoding.
fn expand(c: u16) ?u32 {
    const ci = @as(u32, c);
    const op = ci & 0x3;
    const funct3 = bits(ci, 15, 13);
    return switch (op) {
        0 => switch (funct3) {
            0b000 => blk: { // C.ADDI4SPN
                const imm = ((ci >> 11) & 0x3) << 4 | ((ci >> 7) & 0xf) << 6 | ((ci >> 6) & 0x1) << 2 | ((ci >> 5) & 0x1) << 3;
                if (imm == 0) break :blk null;
                const r = ((ci >> 2) & 0x7) + 8;
                break :blk encI(0x13, 0b000, 2, r, imm);
            },
            0b001 => blk: { // C.FLD
                const imm = ((ci >> 10) & 0x7) << 3 | ((ci >> 5) & 0x3) << 6;
                const rb = ((ci >> 7) & 0x7) + 8;
                const r = ((ci >> 2) & 0x7) + 8;
                break :blk encI(0x07, 0b011, rb, r, imm);
            },
            0b010 => blk: { // C.LW
                const imm = ((ci >> 10) & 0x7) << 3 | ((ci >> 6) & 0x1) << 2 | ((ci >> 5) & 0x1) << 6;
                const rb = ((ci >> 7) & 0x7) + 8;
                const r = ((ci >> 2) & 0x7) + 8;
                break :blk encI(0x03, 0b010, rb, r, imm);
            },
            0b011 => blk: { // C.LD
                const imm = ((ci >> 10) & 0x7) << 3 | ((ci >> 5) & 0x3) << 6;
                const rb = ((ci >> 7) & 0x7) + 8;
                const r = ((ci >> 2) & 0x7) + 8;
                break :blk encI(0x03, 0b011, rb, r, imm);
            },
            0b101 => blk: { // C.FSD
                const imm = ((ci >> 10) & 0x7) << 3 | ((ci >> 5) & 0x3) << 6;
                const rb = ((ci >> 7) & 0x7) + 8;
                const r = ((ci >> 2) & 0x7) + 8;
                break :blk encS(0x27, 0b011, rb, r, imm);
            },
            0b110 => blk: { // C.SW
                const imm = ((ci >> 10) & 0x7) << 3 | ((ci >> 6) & 0x1) << 2 | ((ci >> 5) & 0x1) << 6;
                const rb = ((ci >> 7) & 0x7) + 8;
                const r = ((ci >> 2) & 0x7) + 8;
                break :blk encS(0x23, 0b010, rb, r, imm);
            },
            0b111 => blk: { // C.SD
                const imm = ((ci >> 10) & 0x7) << 3 | ((ci >> 5) & 0x3) << 6;
                const rb = ((ci >> 7) & 0x7) + 8;
                const r = ((ci >> 2) & 0x7) + 8;
                break :blk encS(0x23, 0b011, rb, r, imm);
            },
            else => null,
        },
        1 => switch (funct3) {
            0b000 => blk: { // C.NOP / C.ADDI
                const imm = sext(((ci >> 12) & 1) << 5 | ((ci >> 2) & 0x1f), 6);
                const r = (ci >> 7) & 0x1f;
                if (r == 0) break :blk nop();
                break :blk encI(0x13, 0b000, r, r, imm);
            },
            0b001 => blk: { // C.ADDIW
                const imm = sext(((ci >> 12) & 1) << 5 | ((ci >> 2) & 0x1f), 6);
                const r = (ci >> 7) & 0x1f;
                if (r == 0) break :blk null;
                break :blk encI(0x1b, 0b000, r, r, imm);
            },
            0b010 => blk: { // C.LI
                const imm = sext(((ci >> 12) & 1) << 5 | ((ci >> 2) & 0x1f), 6);
                const r = (ci >> 7) & 0x1f;
                break :blk encI(0x13, 0b000, 0, r, imm);
            },
            0b011 => blk: {
                const r = (ci >> 7) & 0x1f;
                if (r == 2) { // C.ADDI16SP
                    const v = sext(((ci >> 12) & 1) << 9 | ((ci >> 6) & 1) << 4 | ((ci >> 5) & 1) << 6 | ((ci >> 3) & 0x3) << 7 | ((ci >> 2) & 1) << 5, 10);
                    break :blk encI(0x13, 0b000, 2, 2, v);
                }
                if (r == 0) break :blk null;
                // C.LUI
                const v = sext(((ci >> 12) & 1) << 17 | ((ci >> 6) & 1) << 16 | ((ci >> 2) & 0x1f) << 12, 18);
                break :blk encU(0x37, r, v);
            },
            0b100 => blk: {
                const r = ((ci >> 7) & 0x7) + 8;
                const shamt = ((ci >> 12) & 1) << 5 | ((ci >> 2) & 0x1f);
                switch ((ci >> 10) & 0x3) {
                    0b00 => break :blk encI(0x13, 0b101, r, r, shamt), // C.SRLI (f3=101, imm[11:6]=0)
                    0b01 => break :blk encI(0x13, 0b101, r, r, shamt | 0x400), // C.SRAI
                    0b10 => break :blk encI(0x13, 0b111, r, r, sext(((ci >> 12) & 1) << 5 | ((ci >> 2) & 0x1f), 6)), // C.ANDI
                    0b11 => {
                        const r2 = ((ci >> 2) & 0x7) + 8;
                        if ((ci & 0x1000) == 0) {
                            break :blk switch ((ci >> 5) & 0x3) {
                                0b00 => encR(0x33, 0b000, 0x20, r, r, r2), // C.SUB
                                0b01 => encR(0x33, 0b100, 0x00, r, r, r2), // C.XOR
                                0b10 => encR(0x33, 0b110, 0x00, r, r, r2), // C.OR
                                0b11 => encR(0x33, 0b111, 0x00, r, r, r2), // C.AND
                                else => unreachable,
                            };
                        }
                        break :blk switch ((ci >> 5) & 0x3) {
                            0b00 => encR(0x3b, 0b000, 0x20, r, r, r2), // C.SUBW
                            0b01 => encR(0x3b, 0b000, 0x00, r, r, r2), // C.ADDW
                            else => null,
                        };
                    },
                    else => return null,
                }
            },
            0b101 => blk: { // C.J
                break :blk encJ(0x6f, 0, cjOffset(ci));
            },
            0b110 => blk: { // C.BEQZ
                const r = ((ci >> 7) & 0x7) + 8;
                break :blk encB(0x63, 0b000, r, 0, cbOffset(ci));
            },
            0b111 => blk: { // C.BNEZ
                const r = ((ci >> 7) & 0x7) + 8;
                break :blk encB(0x63, 0b001, r, 0, cbOffset(ci));
            },
            else => null,
        },
        2 => switch (funct3) {
            0b000 => blk: { // C.SLLI
                const r = (ci >> 7) & 0x1f;
                const shamt = ((ci >> 12) & 1) << 5 | ((ci >> 2) & 0x1f);
                break :blk encI(0x13, 0b001, r, r, shamt);
            },
            0b001 => blk: { // C.FLDSP
                const imm = ((ci >> 12) & 1) << 5 | ((ci >> 5) & 0x3) << 3 | ((ci >> 2) & 0x7) << 6;
                const r = (ci >> 7) & 0x1f;
                break :blk encI(0x07, 0b011, 2, r, imm);
            },
            0b010 => blk: { // C.LWSP
                const imm = ((ci >> 12) & 1) << 5 | ((ci >> 4) & 0x7) << 2 | ((ci >> 2) & 0x3) << 6;
                const r = (ci >> 7) & 0x1f;
                if (r == 0) break :blk null;
                break :blk encI(0x03, 0b010, 2, r, imm);
            },
            0b011 => blk: { // C.LDSP
                const imm = ((ci >> 12) & 1) << 5 | ((ci >> 5) & 0x3) << 3 | ((ci >> 2) & 0x7) << 6;
                const r = (ci >> 7) & 0x1f;
                if (r == 0) break :blk null;
                break :blk encI(0x03, 0b011, 2, r, imm);
            },
            0b100 => blk: {
                const r = (ci >> 7) & 0x1f;
                const r2 = (ci >> 2) & 0x1f;
                if ((ci & 0x1000) == 0) {
                    if (r2 == 0) break :blk encI(0x67, 0b000, r, 0, 0); // C.JR
                    break :blk encR(0x33, 0b000, 0x00, r, 0, r2); // C.MV
                }
                if (r == 0 and r2 == 0) break :blk 0x0010_0073; // C.EBREAK
                if (r2 == 0) break :blk encI(0x67, 0b000, r, 1, 0); // C.JALR
                break :blk encR(0x33, 0b000, 0x00, r, r, r2); // C.ADD
            },
            0b101 => blk: { // C.FSDSP
                const imm = ((ci >> 10) & 0x7) << 3 | ((ci >> 7) & 0x7) << 6;
                const r2 = (ci >> 2) & 0x1f;
                break :blk encS(0x27, 0b011, 2, r2, imm);
            },
            0b110 => blk: { // C.SWSP
                const imm = ((ci >> 9) & 0xf) << 2 | ((ci >> 7) & 0x3) << 6;
                const r2 = (ci >> 2) & 0x1f;
                break :blk encS(0x23, 0b010, 2, r2, imm);
            },
            0b111 => blk: { // C.SDSP
                const imm = ((ci >> 10) & 0x7) << 3 | ((ci >> 7) & 0x7) << 6;
                const r2 = (ci >> 2) & 0x1f;
                break :blk encS(0x23, 0b011, 2, r2, imm);
            },
            else => null,
        },
        else => null,
    };
}

fn nop() u32 {
    return 0x0000_0013;
}

fn encI(opcode: u32, f3: u32, rs1reg: u32, rdreg: u32, imm: i64) u32 {
    const i: u32 = @truncate(@as(u64, @bitCast(imm)));
    return (i & 0xfff) << 20 | (rs1reg & 0x1f) << 15 | (f3 & 0x7) << 12 | (rdreg & 0x1f) << 7 | (opcode & 0x7f);
}
fn encS(opcode: u32, f3: u32, rs1reg: u32, rs2reg: u32, imm: i64) u32 {
    const i: u32 = @truncate(@as(u64, @bitCast(imm)));
    return ((i >> 5) & 0x7f) << 25 | (rs2reg & 0x1f) << 20 | (rs1reg & 0x1f) << 15 | (f3 & 0x7) << 12 | (i & 0x1f) << 7 | (opcode & 0x7f);
}
fn encB(opcode: u32, f3: u32, rs1reg: u32, rs2reg: u32, off: i64) u32 {
    const i: u32 = @truncate(@as(u64, @bitCast(off)));
    return ((i >> 12) & 1) << 31 | ((i >> 5) & 0x3f) << 25 | (rs2reg & 0x1f) << 20 | (rs1reg & 0x1f) << 15 |
        (f3 & 0x7) << 12 | ((i >> 1) & 0xf) << 8 | ((i >> 11) & 1) << 7 | (opcode & 0x7f);
}
fn encU(opcode: u32, rdreg: u32, imm: i64) u32 {
    const i: u32 = @truncate(@as(u64, @bitCast(imm)));
    return (i & 0xffff_f000) | (rdreg & 0x1f) << 7 | (opcode & 0x7f);
}
fn encJ(opcode: u32, rdreg: u32, off: i64) u32 {
    const i: u32 = @truncate(@as(u64, @bitCast(off)));
    return ((i >> 20) & 1) << 31 | ((i >> 1) & 0x3ff) << 21 | ((i >> 11) & 1) << 20 | ((i >> 12) & 0xff) << 12 |
        (rdreg & 0x1f) << 7 | (opcode & 0x7f);
}
fn encR(opcode: u32, f3: u32, f7: u32, rdreg: u32, rs1reg: u32, rs2reg: u32) u32 {
    return (f7 & 0x7f) << 25 | (rs2reg & 0x1f) << 20 | (rs1reg & 0x1f) << 15 | (f3 & 0x7) << 12 |
        (rdreg & 0x1f) << 7 | (opcode & 0x7f);
}

fn cjOffset(ci: u32) i64 {
    const v = (@as(u64, (ci >> 12) & 1) << 11) |
        (@as(u64, (ci >> 11) & 1) << 4) |
        (@as(u64, (ci >> 9) & 0x3) << 8) |
        (@as(u64, (ci >> 8) & 1) << 10) |
        (@as(u64, (ci >> 7) & 1) << 6) |
        (@as(u64, (ci >> 6) & 1) << 7) |
        (@as(u64, (ci >> 3) & 0x7) << 1) |
        (@as(u64, (ci >> 2) & 1) << 5);
    return sext(v, 12);
}
fn cbOffset(ci: u32) i64 {
    const v = (@as(u64, (ci >> 12) & 1) << 8) |
        (@as(u64, (ci >> 10) & 0x3) << 3) |
        (@as(u64, (ci >> 5) & 0x3) << 6) |
        (@as(u64, (ci >> 3) & 0x3) << 1) |
        (@as(u64, (ci >> 2) & 1) << 5);
    return sext(v, 9);
}
