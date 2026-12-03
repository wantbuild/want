//! Process is one emulated Linux process: the guest metadata, the address
//! space it has been given, and the threads running in it.
//!
//! It is the file struct: a `linuxemu` program owns exactly one, `current()`,
//! because a dnu guest program is a single task. The type is private to the
//! module; `linuxemu` re-exports it. The address space is shared with the
//! guest, so a syscall that reads or writes guest memory reads or writes the
//! process's own mapping, and a thread is a second dnu environment over the
//! same pages. `Thread` and the small wire types it needs live here too.

const std = @import("std");
const builtin = @import("builtin");
const user = @import("dnu/user");
const svc = @import("dnu/svc");
const dev = @import("dnu/dev");
const cap = svc.cap;
const ecall = svc.ecall;
const abi = @import("linux");
const Thread = @import("Thread.zig");
const Linux = @import("linuxemu.zig").Linux;

/// page_bytes is the granularity every mapping and capability works at.
pub const page_bytes: u64 = 4096;

/// The guest's fixed address-space layout: the stack tops out just below 8 GiB
/// and `mmap(NULL)` hands out the region above it. The image's own segments sit
/// wherever the ELF puts them.
const stack_top: u64 = 0x2_0000_0000;
const stack_bytes: u64 = 1 << 20;
const mmap_base: u64 = 0x7f00_0000_0000;

/// Fixed table sizes, so the emulator needs no allocator of its own beyond the
/// host's page service.
const max_regions = 192;
const max_threads = 16;
const max_waiters = 64;
/// max_args bounds the guest's argv and envp lists.
const max_args = 32;

/// The Linux ABI lives in `linux`: the syscall numbers, the constants an ecall
/// carries, and the `Service` this process implements. Aliasing them keeps the
/// emulator body reading by name.
const E = abi.Errno;
const PROT = abi.PROT;
const MAP = abi.MAP;
const FUTEX = abi.FUTEX;
const AT = abi.AT;
const CLONE = abi.CLONE;
const errno = abi.errno;

/// The ELF `p_type` and `e_machine` the loader accepts. The header types
/// themselves live in `linux`.
const pt_load: u32 = 1;
const em_riscv: u16 = 243;
/// em_expected is the ELF machine the hosted Linux binary must carry.
const em_expected: u16 = switch (builtin.cpu.arch) {
    .riscv64 => em_riscv,
    .x86_64 => 0x3e,
    else => @compileError("linuxemu: no ELF machine for " ++ @tagName(builtin.cpu.arch)),
};
/// machine_name is the `uname -m` string the guest sees.
const machine_name: []const u8 = switch (builtin.cpu.arch) {
    .riscv64 => "riscv64",
    .x86_64 => "x86_64",
    else => @compileError("linuxemu: no machine name for " ++ @tagName(builtin.cpu.arch)),
};

/// Region is one span of the guest's address space. A committed region owns a
/// run of the host's pages (the same physical pages the guest sees); a reserved
/// region (`host == null`) names only the address, waiting for a commit.
const Region = struct {
    start: u64 = 0,
    len: u64 = 0,
    run: u64 = 0,
    host: ?[*]u8 = null,
    prot: u64 = 0,
};

/// Waiter is a thread parked in `futex(WAIT)`.
const Waiter = struct {
    thread: ?*Thread = null,
    req_id: u64 = 0,
    addr: u64 = 0,
};

/// Run is one host-backed page run: where it is in the host's space, how big it
/// is, and the token that names it for the guest.
const Run = struct {
    host: [*]u8,
    run: u64,
    tok: cap.Cap.Token,
};

/// Result is what a syscall handler returns; see `abi.Result`.
const Result = abi.Result;

/// SyscallError is the internal failure set; every one maps to an errno.
const SyscallError = error{
    Fault,
    NoRegion,
    WouldBlock,
    NoMemory,
    TooMany,
    Bad,
};

/// Process is one Linux process: the guest metadata, its regions, and its
/// threads.
const Process = @This();
/// linux is the emulator state this process belongs to: the capability client,
/// the I/O interface, the allocator, and the console.
linux: *Linux,
/// root is the main thread's environment; every region is mounted for it.
root: *Thread = undefined,
/// threads holds every live task, the root included.
threads: [max_threads]?*Thread = @splat(null),
/// regions is the guest's address space, in no particular order.
regions: [max_regions]Region = @splat(.{}),
region_count: usize = 0,
/// waiters are the threads parked in futex(WAIT).
waiters: [max_waiters]Waiter = @splat(.{}),
/// next_mmap is the bump cursor for `mmap(NULL)`.
next_mmap: u64 = mmap_base,
/// brk_cur is the current program break.
brk_cur: u64 = 0,
/// next_tid numbers Linux tids.
next_tid: u64 = 1,
/// Image metadata for the auxv.
entry: u64 = 0,
phdr: u64 = 0,
phent: u64 = 0,
phnum: u64 = 0,
/// slice and slice_len track the compute this process can still hand out.
slice: ?cap.Cap.Token = null,
slice_len: u32 = 0,
slice_part: u32 = 0,
/// now_nanos is the guest's clock. dnu has a clock service, but a hosted
/// program only needs a monotonic count, and owning the counter keeps the
/// emulator independent of a pipe the host may not have mapped.
now_nanos: u64 = 0,
/// rand is the `getrandom` stream's state; a fixed seed is enough because
/// the guest only needs values it did not choose.
rand: u64 = 0x9e37_79b9_7f4a_7c15,
/// argv and env are the guest's argument and environment strings. `run`
/// sets them and `buildStack` lays them out on the initial stack.
argv: []const []const u8 = &.{},
env: []const []const u8 = &.{},

/// init returns a process that runs on `linux`. It does not spawn the root
/// thread or touch the address space; `run` does.
pub fn init(linux: *Linux) Process {
    return .{ .linux = linux };
}

/// result maps an internal failure to a Linux return value, so a syscall
/// handler returns `abi.Result` without an error set.
pub fn result(r: SyscallError!Result) Result {
    return r catch |e| .{ .value = errno(errnoOf(e)) };
}

// -- memory ------------------------------------------------------------

/// allocRun asks the host for `bytes` (rounded up to a power-of-two page
/// run) and returns the mapping plus a capability naming it.
fn allocRun(self: *Process, bytes: u64) SyscallError!Run {
    var pages = (bytes + page_bytes - 1) / page_bytes;
    var p2: u64 = 1;
    while (p2 < pages) p2 <<= 1;
    pages = p2;
    const len = pages * page_bytes;
    const host = self.linux.alloc.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(4096), @intCast(len)) catch
        return error.NoMemory;
    @memset(host, 0);
    const base = @intFromPtr(host.ptr);
    const tok = self.linux.caps.mint_space(self.linux.io, base, len) catch return error.NoMemory;
    return .{ .host = host.ptr, .run = len, .tok = tok };
}

/// commit backs `[va, va + len)` with real pages at `prot` and mounts them
/// into every thread. A range already committed is left alone.
fn commit(self: *Process, va: u64, len: u64, prot: u64) SyscallError!void {
    if (len == 0) return;
    const bytes = (len + page_bytes - 1) / page_bytes * page_bytes;
    var covered: u64 = 0;
    while (covered < bytes) : (covered += page_bytes) {
        if (self.findCommitted(va + covered) == null) break;
    }
    if (covered >= bytes) return;
    const r = try self.allocRun(bytes);
    const dst = cap.MemPrefix{
        .start = @intCast(va),
        .log_size = @intCast(std.math.log2_int(u64, r.run)),
    };
    // Map the segment's own bytes, not the run's rounded width: a mount
    // refuses to clobber, and the rounding would cover the next segment.
    self.mountAll(dst, r.tok, bytes) catch return error.NoMemory;
    try self.record(.{ .start = va, .len = bytes, .run = r.run, .host = r.host, .prot = prot });
}

/// reserve records a `PROT_NONE` span with no host pages behind it.
fn reserve(self: *Process, va: u64, len: u64) SyscallError!void {
    if (len == 0) return;
    const bytes = (len + page_bytes - 1) / page_bytes * page_bytes;
    try self.record(.{ .start = va, .len = bytes, .prot = PROT.NONE });
}

/// mountAll maps `len` bytes of a run into every live thread.
fn mountAll(self: *Process, dst: cap.MemPrefix, tok: cap.Cap.Token, len: u64) !void {
    for (self.threads) |maybe| {
        const t = maybe orelse continue;
        if (t.exited) continue;
        _ = try self.linux.caps.mount(self.linux.io, t.cap, dst, tok, len);
    }
}

fn record(self: *Process, region: Region) SyscallError!void {
    if (self.region_count == max_regions) return error.TooMany;
    self.regions[self.region_count] = region;
    self.region_count += 1;
}

fn findCommitted(self: *Process, va: u64) ?*Region {
    for (self.regions[0..self.region_count]) |*r| {
        if (r.host != null and va >= r.start and va < r.start + r.len) return r;
    }
    return null;
}

/// read copies `buf.len` bytes out of guest memory.
fn read(self: *Process, va: u64, buf: []u8) SyscallError!void {
    var off: usize = 0;
    while (off < buf.len) {
        const at = va + off;
        const r = self.findCommitted(at) orelse return error.Fault;
        const within: usize = @intCast(@min(buf.len - off, r.start + r.len - at));
        const src = r.host.? + (at - r.start);
        @memcpy(buf[off .. off + within], src[0..within]);
        off += within;
    }
}

/// readInt reads a little-endian `T` from guest memory.
fn readInt(self: *Process, comptime T: type, va: u64) SyscallError!T {
    var bytes: [@sizeOf(T)]u8 = undefined;
    try self.read(va, &bytes);
    return std.mem.readInt(T, &bytes, .little);
}

/// write copies `bytes` into guest memory.
fn write(self: *Process, va: u64, bytes: []const u8) SyscallError!void {
    var off: usize = 0;
    while (off < bytes.len) {
        const at = va + off;
        const r = self.findCommitted(at) orelse return error.Fault;
        const within: usize = @intCast(@min(bytes.len - off, r.start + r.len - at));
        const dst = r.host.? + (at - r.start);
        @memcpy(dst[0..within], bytes[off .. off + within]);
        off += within;
    }
}

/// writeInt writes a little-endian `T` to guest memory.
pub fn writeInt(self: *Process, comptime T: type, va: u64, v: T) SyscallError!void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, v, .little);
    try self.write(va, &bytes);
}

// -- the image ---------------------------------------------------------

/// load maps the guest's ELF and returns its entry point.
pub fn load(self: *Process, image: []const u8) SyscallError!u64 {
    if (image.len < @sizeOf(abi.ElfHeader)) return error.Bad;
    const eh: *const abi.ElfHeader = @ptrCast(@alignCast(image.ptr));
    if (!std.mem.eql(u8, eh.ident[0..4], "\x7fELF")) return error.Bad;
    if (eh.e_machine != em_expected) return error.Bad;
    self.entry = eh.e_entry;
    // AT_PHDR is the *virtual* address of the program header table, not its
    // file offset: the runtime dereferences it. The table lives in the
    // first PT_LOAD, so its address is that segment's `p_vaddr` plus the
    // header's offset within it.
    self.phdr = 0;
    self.phent = eh.e_phentsize;
    self.phnum = eh.e_phnum;

    var last_end: u64 = 0;
    var i: usize = 0;
    while (i < eh.e_phnum) : (i += 1) {
        const ph: *const abi.ProgramHeader = @ptrCast(@alignCast(image.ptr + eh.e_phoff + i * eh.e_phentsize));
        if (ph.p_type != pt_load) continue;
        if (self.phdr == 0 and eh.e_phoff >= ph.p_offset and eh.e_phoff < ph.p_offset + ph.p_filesz) {
            self.phdr = ph.p_vaddr + (eh.e_phoff - ph.p_offset);
        }
        const map_start = std.mem.alignBackward(u64, ph.p_vaddr, page_bytes);
        const map_end = std.mem.alignForward(u64, ph.p_vaddr + ph.p_memsz, page_bytes);
        try self.commit(map_start, map_end - map_start, ph.p_flags);

        const r = self.findCommitted(map_start) orelse return error.NoMemory;
        if (ph.p_filesz > 0) {
            const dst_off: usize = @intCast(ph.p_vaddr - map_start);
            const n: usize = @intCast(ph.p_filesz);
            @memcpy(r.host.?[dst_off .. dst_off + n], image[@intCast(ph.p_offset)..][0..n]);
        }
        last_end = @max(last_end, map_end);
    }
    self.brk_cur = std.mem.alignForward(u64, last_end, page_bytes);
    try self.commit(stack_top - stack_bytes, stack_bytes, PROT.READ | PROT.WRITE);
    return eh.e_entry;
}

/// pushBytes writes `s` below `sp` and returns its guest address.
fn pushBytes(self: *Process, sp: *u64, s: []const u8) SyscallError!u64 {
    sp.* -= s.len + 1;
    try self.write(sp.*, s);
    try self.writeInt(u8, sp.* + s.len, 0);
    return sp.*;
}

/// buildStack writes the Linux process stack and returns the initial sp.
pub fn buildStack(self: *Process) SyscallError!u64 {
    var sp = stack_top;

    // AT_RANDOM: 16 bytes the C runtime uses for its stack canary. Any
    // value works here; it only has to be consistent.
    sp -= 16;
    sp &= ~@as(u64, 15);
    const rand_va = sp;
    const seed = [16]u8{ 0x5a, 0xa5, 0x37, 0x9e, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc };
    try self.write(rand_va, &seed);

    if (self.argv.len > max_args or self.env.len > max_args) return error.Bad;
    var env_vas: [max_args]u64 = undefined;
    var argv_vas: [max_args]u64 = undefined;
    var execfn: u64 = undefined;
    {
        var i: usize = 0;
        while (i < self.env.len) : (i += 1) env_vas[i] = try self.pushBytes(&sp, self.env[i]);
        i = 0;
        while (i < self.argv.len) : (i += 1) argv_vas[i] = try self.pushBytes(&sp, self.argv[i]);
        execfn = if (self.argv.len > 0) argv_vas[0] else try self.pushBytes(&sp, "linuxprog");
    }

    const aux = [_][2]u64{
        .{ AT.PHDR, self.phdr },
        .{ AT.PHENT, self.phent },
        .{ AT.PHNUM, self.phnum },
        .{ AT.PAGESZ, page_bytes },
        .{ AT.ENTRY, self.entry },
        .{ AT.BASE, 0 },
        .{ AT.FLAGS, 0 },
        .{ AT.UID, 0 },
        .{ AT.EUID, 0 },
        .{ AT.GID, 0 },
        .{ AT.EGID, 0 },
        .{ AT.SECURE, 0 },
        .{ AT.HWCAP, 0 },
        .{ AT.EXECFN, execfn },
        .{ AT.RANDOM, rand_va },
        .{ AT.NULL, 0 },
    };

    // argc, argv[], NULL, envp[], NULL, auxv[]. The auxv follows the envp
    // NULL immediately: Linux leaves no gap, and a runtime that walks the
    // stack by counting words (Go does) would misread a pad word.
    const argc: u64 = @intCast(if (self.argv.len > 0) self.argv.len else 1);
    const envc: u64 = @intCast(self.env.len);
    const ptr_bytes = (1 + argc + 1 + envc + 1) * 8;
    const total = ptr_bytes + @sizeOf(@TypeOf(aux));
    sp -= total;
    sp &= ~@as(u64, 15);
    const base = sp;

    var at = base;
    try self.writeInt(u64, at, argc);
    at += 8;
    if (self.argv.len > 0) {
        for (argv_vas[0..self.argv.len]) |p| {
            try self.writeInt(u64, at, p);
            at += 8;
        }
    } else {
        try self.writeInt(u64, at, execfn);
        at += 8;
    }
    try self.writeInt(u64, at, 0);
    at += 8;
    for (env_vas[0..self.env.len]) |p| {
        try self.writeInt(u64, at, p);
        at += 8;
    }
    try self.writeInt(u64, at, 0);
    at += 8;
    for (aux) |pair| {
        try self.writeInt(u64, at, pair[0]);
        try self.writeInt(u64, at + 8, pair[1]);
        at += 16;
    }
    return base;
}

// -- threads -----------------------------------------------------------

/// createThread makes a dnu environment over the same address space and
/// returns it. The ecall queue is fresh, so the kernel forwards this
/// thread's calls here too.
fn createThread(self: *Process) SyscallError!*Thread {
    const slot = self.freeThreadSlot() orelse return error.TooMany;
    const t = &thread_pool[slot];
    const cfg = self.linux.config;
    const queue_size = ecall.pipeSize(cfg.req_queue_len, cfg.resp_queue_len);
    const r = try self.allocRun(queue_size);
    t.init(self, r.host[0..queue_size]);

    const config = cap.ECallConfig{
        .addr = @intFromPtr(t.queue.ptr),
        .req_queue_len = cfg.req_queue_len,
        .resp_queue_len = cfg.resp_queue_len,
    };
    // The new environment's state lives in a page of our memory; the kernel
    // takes the page over, so it is never mapped into the child.
    const block = try self.allocRun(page_bytes);
    const child = self.linux.caps.create(self.linux.io, block.tok, config) catch return error.NoMemory;
    t.id = child.id;
    t.cap = child.cap;
    t.tid = self.next_tid;
    self.next_tid += 1;

    // Mount every live region into the new environment so it shares memory.
    for (self.regions[0..self.region_count]) |region| {
        if (region.host == null) continue;
        const mem = cap.MemPrefix{
            .start = @intCast(region.start),
            .log_size = @intCast(std.math.log2_int(u64, region.run)),
        };
        const tok = self.mintRegion(region) catch continue;
        _ = self.linux.caps.mount(self.linux.io, child.cap, mem, tok, region.len) catch {};
    }

    self.threads[slot] = t;
    return t;
}

/// mintRegion names a region's pages in the host's own space, so they can be
/// mounted into another environment.
fn mintRegion(self: *Process, region: Region) !cap.Cap.Token {
    return self.linux.caps.mint_space(self.linux.io, @intFromPtr(region.host.?), region.run);
}

fn freeThreadSlot(self: *Process) ?usize {
    for (&self.threads, 0..) |*slot, i| {
        if (slot.* == null) return i;
    }
    return null;
}

/// sysClone backs `clone(CLONE_VM|...)`: a new thread over the same pages,
/// starting after the ecall with `a0 = 0` and the given stack.
pub fn sysClone(self: *Process, t: *Thread, flags: u64, stack: u64, ptid: u64, ctid: u64, tls: u64) SyscallError!Result {
    if (flags & CLONE.VM == 0) return .{ .value = errno(E.NOSYS) };
    const child = try self.createThread();
    var state = self.linux.caps.getState(self.linux.io, t.cap) catch return error.NoMemory;
    state.setRet(0);
    state.setSP(stack);
    state.incrPC();
    if (flags & CLONE.SETTLS != 0) state.setTLS(tls);
    self.linux.caps.setState(self.linux.io, child.cap, state) catch return error.NoMemory;
    if (ptid != 0 and flags & CLONE.PARENT_SETTID != 0) self.writeInt(u32, ptid, @intCast(child.tid)) catch {};
    if (ctid != 0 and flags & CLONE.CHILD_CLEARTID != 0) self.writeInt(u32, ctid, @intCast(child.tid)) catch {};
    self.schedule(child);
    return .{ .value = child.tid };
}

/// initCompute reads this process's current timeslice and mints a
/// capability for it, so `schedule` can peel shares off for its threads.
/// The length comes from the service rather than a probe of the sealed
/// capability.
fn initCompute(self: *Process) void {
    self.slice = self.linux.caps.mint_compute(self.linux.io) catch return;
    self.slice_len = @intCast(self.linux.caps.currentCompute(self.linux.io) catch return);
    self.slice_part = self.slice_len / 8;
}

/// schedule gives a new thread a fixed share of this process's timeslice,
/// so the kernel can run it alongside the emulator. A geometric split would
/// run the last thread down past the scheduler's minimum; a fixed share
/// keeps every thread a usable slot and still leaves the emulator the
/// remainder.
fn schedule(self: *Process, t: *Thread) void {
    const tok = self.slice orelse return;
    const part = self.slice_part;
    if (part == 0 or self.slice_len <= part) return;
    const parts = self.linux.caps.split_compute(self.linux.io, tok, self.slice_len - part) catch return;
    self.linux.caps.schedSet(self.linux.io, parts[1], t.cap) catch return;
    self.slice = parts[0];
    self.slice_len -= part;
}

/// sysExit ends one task (`exit`) or the whole process (`exit_group`).
pub fn sysExit(self: *Process, t: *Thread, group: bool, status: u64) SyscallError!Result {
    if (group) {
        for (self.threads) |maybe| {
            const other = maybe orelse continue;
            if (!other.exited) self.finish(other, status);
        }
    } else {
        self.finish(t, status);
    }
    return .parked;
}

/// finish marks a thread halted and destroys its environment.
fn finish(self: *Process, t: *Thread, status: u64) void {
    if (t.exited) return;
    t.exited = true;
    t.exit_status = status;
    for (&self.waiters) |*w| {
        if (w.thread == t) w.* = .{};
    }
    _ = self.linux.caps.destroy(self.linux.io, t.cap) catch {};
}

// -- syscalls ----------------------------------------------------------

pub fn sysWrite(self: *Process, fd: u64, buf: u64, len: u64) SyscallError!Result {
    if (len == 0) return .{ .value = 0 };
    if (fd <= 2) {
        if (fd == 0) return .{ .value = errno(E.BADF) };
        var chunk: [512]u8 = undefined;
        var done: u64 = 0;
        while (done < len) {
            const n: usize = @intCast(@min(len - done, chunk.len));
            try self.read(buf + done, chunk[0..n]);
            if (self.linux.console) |w| {
                w.writeAll(chunk[0..n]) catch {};
                w.flush() catch {};
            }
            done += n;
        }
        return .{ .value = len };
    }
    const f = self.linux.fs orelse return .{ .value = errno(E.BADF) };
    var chunk: [svc.fs.data_max]u8 = undefined;
    var done: u64 = 0;
    while (done < len) {
        const n: usize = @intCast(@min(len - done, chunk.len));
        try self.read(buf + done, chunk[0..n]);
        const w = f.write(self.linux.io, @intCast(fd), chunk[0..n]);
        if (w < 0) return .{ .value = @bitCast(w) };
        done += @intCast(w);
        if (w == 0) break;
    }
    return .{ .value = done };
}

pub fn sysWritev(self: *Process, fd: u64, iov: u64, count: u64) SyscallError!Result {
    var total: u64 = 0;
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        const base = try self.readInt(u64, iov + i * 16);
        const len = try self.readInt(u64, iov + i * 16 + 8);
        const r = try self.sysWrite(fd, base, len);
        total += r.value;
    }
    return .{ .value = total };
}

pub fn sysGetcwd(self: *Process, buf: u64, size: u64) SyscallError!Result {
    if (self.linux.fs) |f| {
        const n = f.getcwd(self.linux.io, @intCast(@min(size, svc.fs.path_max)));
        if (n < 0) return .{ .value = @bitCast(n) };
        const cwd = f.reply();
        if (size < cwd.len + 1) return .{ .value = errno(E.RANGE) };
        try self.write(buf, cwd);
        try self.writeInt(u8, buf + cwd.len, 0);
        return .{ .value = buf };
    }
    const cwd = "/";
    if (size < cwd.len + 1) return .{ .value = errno(E.RANGE) };
    try self.write(buf, cwd);
    try self.writeInt(u8, buf + cwd.len, 0);
    return .{ .value = buf };
}

// -- filesystem syscalls --------------------------------------------------

/// readCString reads a NUL-terminated guest string into `buf` and returns the
/// bytes before the NUL.
fn readCString(self: *Process, va: u64, buf: []u8) SyscallError![]const u8 {
    var i: usize = 0;
    while (i < buf.len) : (i += 1) {
        buf[i] = try self.readInt(u8, va + i);
        if (buf[i] == 0) return buf[0..i];
    }
    return error.Bad;
}

fn fsClient(self: *Process) ?*svc.fs.Client {
    return self.linux.fs;
}

pub fn sysOpenat(self: *Process, dirfd: u64, path_va: u64, flags: u64, mode: u64) SyscallError!Result {
    _ = dirfd;
    _ = mode;
    const f = self.fsClient() orelse return .{ .value = errno(E.NOENT) };
    var buf: [svc.fs.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    return .{ .value = @bitCast(f.open(self.linux.io, path, @intCast(flags))) };
}

pub fn sysRead(self: *Process, fd: u64, buf_va: u64, len: u64) SyscallError!Result {
    if (fd == 0) return .{ .value = 0 };
    if (fd <= 2) return .{ .value = errno(E.BADF) };
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    const want: u32 = @intCast(@min(len, svc.fs.data_max));
    const n = f.read(self.linux.io, @intCast(fd), want);
    if (n < 0) return .{ .value = @bitCast(n) };
    if (n > 0) try self.write(buf_va, f.reply());
    return .{ .value = @intCast(n) };
}

pub fn sysPread(self: *Process, fd: u64, buf_va: u64, len: u64, offset: u64) SyscallError!Result {
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    const want: u32 = @intCast(@min(len, svc.fs.data_max));
    const n = f.pread(self.linux.io, @intCast(fd), offset, want);
    if (n < 0) return .{ .value = @bitCast(n) };
    if (n > 0) try self.write(buf_va, f.reply());
    return .{ .value = @intCast(n) };
}

pub fn sysPwrite(self: *Process, fd: u64, buf_va: u64, len: u64, offset: u64) SyscallError!Result {
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    var chunk: [svc.fs.data_max]u8 = undefined;
    var done: u64 = 0;
    while (done < len) {
        const n: usize = @intCast(@min(len - done, chunk.len));
        try self.read(buf_va + done, chunk[0..n]);
        const w = f.pwrite(self.linux.io, @intCast(fd), offset + done, chunk[0..n]);
        if (w < 0) return .{ .value = @bitCast(w) };
        done += @intCast(w);
        if (w == 0) break;
    }
    return .{ .value = done };
}

pub fn sysClose(self: *Process, fd: u64) SyscallError!Result {
    if (fd <= 2) return .{ .value = 0 };
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    return .{ .value = @bitCast(f.close(self.linux.io, @intCast(fd))) };
}

pub fn sysLseek(self: *Process, fd: u64, off: u64, whence: u64) SyscallError!Result {
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    const r = f.lseek(self.linux.io, @intCast(fd), @bitCast(off), @intCast(whence));
    return .{ .value = @bitCast(r) };
}

pub fn sysFstat(self: *Process, fd: u64, stat_va: u64) SyscallError!Result {
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    const r = f.fstat(self.linux.io, @intCast(fd));
    if (r < 0) return .{ .value = @bitCast(r) };
    try self.writeStat(stat_va, f.reply());
    return .{ .value = 0 };
}

pub fn sysNewfstatat(self: *Process, dirfd: u64, path_va: u64, stat_va: u64, flags: u64) SyscallError!Result {
    _ = dirfd;
    _ = flags;
    const f = self.fsClient() orelse return .{ .value = errno(E.NOENT) };
    var buf: [svc.fs.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    const r = f.stat(self.linux.io, path);
    if (r < 0) return .{ .value = @bitCast(r) };
    try self.writeStat(stat_va, f.reply());
    return .{ .value = 0 };
}

pub fn sysGetdents64(self: *Process, fd: u64, buf_va: u64, len: u64) SyscallError!Result {
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    const want: u32 = @intCast(@min(len, svc.fs.data_max));
    const n = f.getdents(self.linux.io, @intCast(fd), want);
    if (n < 0) return .{ .value = @bitCast(n) };
    if (n > 0) try self.write(buf_va, f.reply());
    return .{ .value = @intCast(n) };
}

pub fn sysChdir(self: *Process, path_va: u64) SyscallError!Result {
    const f = self.fsClient() orelse return .{ .value = errno(E.NOENT) };
    var buf: [svc.fs.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    return .{ .value = @bitCast(f.chdir(self.linux.io, path)) };
}

pub fn sysFaccessat(self: *Process, dirfd: u64, path_va: u64, mode: u64, flags: u64) SyscallError!Result {
    _ = dirfd;
    _ = flags;
    const f = self.fsClient() orelse return .{ .value = errno(E.NOENT) };
    var buf: [svc.fs.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    return .{ .value = @bitCast(f.access(self.linux.io, path, @intCast(mode))) };
}

pub fn sysReadlinkat(self: *Process, dirfd: u64, path_va: u64, buf_va: u64, len: u64) SyscallError!Result {
    _ = dirfd;
    const f = self.fsClient() orelse return .{ .value = errno(E.INVAL) };
    var buf: [svc.fs.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    const n = f.readlink(self.linux.io, path, @intCast(@min(len, svc.fs.path_max)));
    if (n < 0) return .{ .value = @bitCast(n) };
    if (n > 0) try self.write(buf_va, f.reply());
    return .{ .value = @intCast(n) };
}

pub fn sysMkdirat(self: *Process, dirfd: u64, path_va: u64, mode: u64) SyscallError!Result {
    _ = dirfd;
    const f = self.fsClient() orelse return .{ .value = errno(E.ROFS) };
    var buf: [svc.fs.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    return .{ .value = @bitCast(f.mkdir(self.linux.io, path, @intCast(mode))) };
}

pub fn sysUnlinkat(self: *Process, dirfd: u64, path_va: u64, flags: u64) SyscallError!Result {
    _ = dirfd;
    const f = self.fsClient() orelse return .{ .value = errno(E.ROFS) };
    var buf: [svc.fs.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    const removedir: u64 = 0x200;
    const r = if (flags & removedir != 0) f.rmdir(self.linux.io, path) else f.unlink(self.linux.io, path);
    return .{ .value = @bitCast(r) };
}

/// writeStat writes the guest architecture's `struct stat` from the service's
/// generic `Stat` bytes. The two layouts differ (amd64 is 144 bytes with a
/// 64-bit nlink; riscv64 is 128 bytes with a 32-bit nlink), so the fields are
/// written by offset.
fn writeStat(self: *Process, stat_va: u64, bytes: []const u8) SyscallError!void {
    if (bytes.len < @sizeOf(svc.fs.Stat)) return error.Bad;
    var st: svc.fs.Stat = undefined;
    @memcpy(std.mem.asBytes(&st), bytes[0..@sizeOf(svc.fs.Stat)]);
    var zeros: [160]u8 = @splat(0);
    try self.write(stat_va, &zeros);
    const blocks: i64 = @intCast((st.size + 511) / 512);
    switch (builtin.cpu.arch) {
        .x86_64 => {
            try self.writeInt(u64, stat_va + 0, st.ino);
            try self.writeInt(u64, stat_va + 8, st.ino);
            try self.writeInt(u64, stat_va + 16, st.nlink);
            try self.writeInt(u32, stat_va + 24, st.mode);
            try self.writeInt(u32, stat_va + 28, st.uid);
            try self.writeInt(u32, stat_va + 32, st.gid);
            try self.writeInt(u64, stat_va + 48, st.size);
            try self.writeInt(i64, stat_va + 56, 4096);
            try self.writeInt(i64, stat_va + 64, blocks);
            try self.writeInt(i64, stat_va + 72, st.atime);
            try self.writeInt(i64, stat_va + 88, st.mtime);
            try self.writeInt(i64, stat_va + 104, st.ctime);
        },
        .riscv64 => {
            try self.writeInt(u64, stat_va + 0, st.ino);
            try self.writeInt(u64, stat_va + 8, st.ino);
            try self.writeInt(u32, stat_va + 16, st.mode);
            try self.writeInt(u32, stat_va + 20, st.nlink);
            try self.writeInt(u32, stat_va + 24, st.uid);
            try self.writeInt(u32, stat_va + 28, st.gid);
            try self.writeInt(i64, stat_va + 48, @intCast(st.size));
            try self.writeInt(u32, stat_va + 56, 4096);
            try self.writeInt(i64, stat_va + 64, blocks);
            try self.writeInt(i64, stat_va + 72, st.atime);
            try self.writeInt(i64, stat_va + 88, st.mtime);
            try self.writeInt(i64, stat_va + 104, st.ctime);
        },
        else => @compileError("linuxemu: no struct stat for " ++ @tagName(builtin.cpu.arch)),
    }
}

pub fn sysMmap(self: *Process, addr: u64, len: u64, prot: u64, flags: u64) SyscallError!Result {
    if (len == 0) return .{ .value = errno(E.INVAL) };
    const bytes = (len + page_bytes - 1) / page_bytes * page_bytes;
    var at = addr;
    if (flags & (MAP.FIXED | MAP.FIXED_NOREPLACE) != 0) {
        if (at & (page_bytes - 1) != 0) return .{ .value = errno(E.INVAL) };
        if (flags & MAP.FIXED_NOREPLACE != 0) {
            var p: u64 = 0;
            while (p < bytes) : (p += page_bytes) {
                if (self.findCommitted(at + p) != null) return .{ .value = errno(E.EXIST) };
            }
        }
    } else {
        at = std.mem.alignForward(u64, self.next_mmap, page_bytes);
        self.next_mmap = at + bytes;
    }
    if (prot == PROT.NONE) {
        try self.reserve(at, bytes);
    } else {
        try self.commit(at, bytes, prot);
    }
    return .{ .value = at };
}

pub fn sysMprotect(self: *Process, addr: u64, len: u64, prot: u64) SyscallError!Result {
    if (prot != PROT.NONE) {
        const bytes = (len + page_bytes - 1) / page_bytes * page_bytes;
        var at = addr;
        while (at < addr + bytes) {
            if (self.findCommitted(at) == null) {
                try self.commit(at, addr + bytes - at, prot);
                break;
            }
            at += page_bytes;
        }
    }
    return .{ .value = 0 };
}

pub fn sysBrk(self: *Process, addr: u64) SyscallError!Result {
    if (addr == 0) return .{ .value = self.brk_cur };
    if (addr <= self.brk_cur) {
        self.brk_cur = addr;
        return .{ .value = addr };
    }
    const bytes = (addr - self.brk_cur + page_bytes - 1) / page_bytes * page_bytes;
    try self.commit(self.brk_cur, bytes, PROT.READ | PROT.WRITE);
    self.brk_cur += bytes;
    return .{ .value = self.brk_cur };
}

pub fn sysFutex(self: *Process, t: *Thread, addr: u64, op: u64, val: u64) SyscallError!Result {
    switch (op & FUTEX.CMD_MASK) {
        FUTEX.WAIT, FUTEX.WAIT_BITSET => {
            const cur = self.readInt(u32, addr) catch return .{ .value = errno(E.FAULT) };
            if (cur != @as(u32, @truncate(val))) return .{ .value = errno(E.AGAIN) };
            const slot = self.freeWaiterSlot() orelse return .{ .value = 0 };
            self.waiters[slot] = .{ .thread = t, .req_id = t.req, .addr = addr };
            t.blocked_req = t.req;
            return .parked;
        },
        FUTEX.WAKE, FUTEX.WAKE_BITSET => {
            var woken: u64 = 0;
            for (&self.waiters) |*w| {
                const wt = w.thread orelse continue;
                if (w.addr != addr) continue;
                wt.reply(self.linux.io, w.req_id, 0);
                w.* = .{};
                woken += 1;
                if (woken >= val) break;
            }
            return .{ .value = woken };
        },
        FUTEX.REQUEUE => return .{ .value = 0 },
        else => return .{ .value = errno(E.NOSYS) },
    }
}

fn freeWaiterSlot(self: *Process) ?usize {
    for (&self.waiters, 0..) |*w, i| {
        if (w.thread == null) return i;
    }
    return null;
}

/// now advances the guest clock by a fixed step and returns it. Each read
/// moves time forward, so a program polling a deadline always makes
/// progress even though the emulator never really sleeps.
fn now(self: *Process) u64 {
    self.now_nanos +%= 1_000_000;
    return self.now_nanos;
}

/// random fills `bytes` from the `getrandom` stream.
fn random(self: *Process, bytes: []u8) void {
    for (bytes) |*b| {
        self.rand = self.rand *% 6_364_136_223_846_793_005 +% 1_442_695_040_888_963_407;
        b.* = @truncate(self.rand >> 33);
    }
}

pub fn sysNanosleep(self: *Process, req: u64) SyscallError!Result {
    if (req != 0) {
        const sec = try self.readInt(i64, req);
        const nsec = try self.readInt(i64, req + 8);
        self.now_nanos +%= @as(u64, @intCast(@max(sec, 0))) * std.time.ns_per_s +%
            @as(u64, @intCast(@max(nsec, 0)));
    }
    return .{ .value = 0 };
}

pub fn sysClockGettime(self: *Process, clock: u64, tp: u64) SyscallError!Result {
    _ = clock;
    const ns = self.now();
    try self.writeInt(i64, tp, @intCast(ns / std.time.ns_per_s));
    try self.writeInt(i64, tp + 8, @intCast(ns % std.time.ns_per_s));
    return .{ .value = 0 };
}

pub fn sysClockGetres(self: *Process, clock: u64, tp: u64) SyscallError!Result {
    _ = clock;
    try self.writeInt(i64, tp, 0);
    try self.writeInt(i64, tp + 8, 1);
    return .{ .value = 0 };
}

pub fn sysSchedGetaffinity(self: *Process, size: u64, mask: u64) SyscallError!Result {
    const n: usize = @intCast(@min(size, 1024));
    var buf: [1024]u8 = @splat(0);
    try self.write(mask, buf[0..n]);
    // One CPU keeps the Go scheduler on a single OS thread.
    try self.writeInt(u64, mask, 1);
    return .{ .value = 8 };
}

pub fn sysPrlimit64(self: *Process, old: u64) SyscallError!Result {
    if (old != 0) {
        try self.writeInt(u64, old, 8 << 20);
        try self.writeInt(u64, old + 8, std.math.maxInt(u64));
    }
    return .{ .value = 0 };
}

pub fn sysGetrandom(self: *Process, buf: u64, len: u64) SyscallError!Result {
    var chunk: [64]u8 = undefined;
    var done: u64 = 0;
    while (done < len) {
        const n: usize = @intCast(@min(len - done, chunk.len));
        self.random(chunk[0..n]);
        try self.write(buf + done, chunk[0..n]);
        done += n;
    }
    return .{ .value = len };
}

pub fn sysUname(self: *Process, buf: u64) SyscallError!Result {
    const vals = [_][]const u8{ "Linux", "dnu", "6.0.0", "#1 linuxemu", machine_name, "" };
    var field: [65]u8 = @splat(0);
    for (vals, 0..) |v, i| {
        @memset(field[0..], 0);
        @memcpy(field[0..v.len], v);
        try self.write(buf + i * 65, &field);
    }
    return .{ .value = 0 };
}

pub fn sysSysinfo(self: *Process, buf: u64) SyscallError!Result {
    var zeros: [128]u8 = @splat(0);
    try self.write(buf, &zeros);
    return .{ .value = 0 };
}

// -- the loop ----------------------------------------------------------

/// run loads `image`, starts the root thread, and services ecalls until
/// every thread has left. It returns the root's exit status.
pub fn run(self: *Process, image: []const u8, argv: []const []const u8, env: []const []const u8) !u64 {
    self.argv = argv;
    self.env = env;
    _ = try self.load(image);
    self.initCompute();
    self.root = try self.createThread();
    const sp = try self.buildStack();
    var state: svc.Thread = .{};
    state.setPC(self.entry);
    state.setSP(sp);
    try self.linux.caps.setState(self.linux.io, self.root.cap, state);
    self.schedule(self.root);

    while (true) {
        var live: usize = 0;
        for (self.threads) |maybe| {
            const t = maybe orelse continue;
            if (!t.exited) live += 1;
        }
        if (live == 0) break;

        var progressed = false;
        for (self.threads) |maybe| {
            const t = maybe orelse continue;
            if (t.exited) continue;
            while (t.server.serveReady(self.linux.io) catch false) progressed = true;
        }
        if (progressed) continue;

        // Nothing ready: park on every request lane's head, and let the
        // kernel wake us when a forwarded ecall arrives.
        var watches: [max_threads]user.WatchAny = undefined;
        var count: usize = 0;
        for (self.threads) |maybe| {
            const t = maybe orelse continue;
            if (t.exited) continue;
            const head = t.server.pipe.lane(0).head;
            watches[count] = user.Watch64.init(@ptrFromInt(@intFromPtr(head)), head.*).any();
            count += 1;
        }
        if (count == 0) break;
        _ = user.await(watches[0..count]);
    }
    return self.root.exit_status;
}

/// thread_pool is the storage for every Thread; the Process points into it. It
/// is global so a thread's address is stable across the whole run.
var thread_pool: [max_threads]Thread = undefined;

/// errnoOf maps an internal failure to a Linux errno.
fn errnoOf(e: SyscallError) i64 {
    return switch (e) {
        error.Fault, error.NoRegion => E.FAULT,
        error.WouldBlock => E.AGAIN,
        error.NoMemory => E.NOMEM,
        error.TooMany => E.AGAIN,
        error.Bad => E.INVAL,
    };
}
