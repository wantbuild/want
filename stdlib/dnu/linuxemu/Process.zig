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
const posix = @import("linuxemu.zig").posix;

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
const max_regions = 2048;
const max_threads = 8;
const max_waiters = 64;
/// max_procs bounds live processes; `zig build` forks a build runner, the
/// compiler it runs, and the test binaries, so a handful is plenty.
pub const max_procs = 6;
pub const max_threads_total = max_procs * max_threads;
/// max_fds bounds a process's descriptor table, and max_pipes the pipes in
/// flight across every process.
const max_fds = 48;
const max_pipes = 16;
const pipe_bytes = 64 * 1024;
/// max_exec_args bounds the argv/envp a new image may be exec'd with.
const max_exec_args = 64;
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
    tok: cap.Cap.Token = @splat(0),
    /// owned is false for a region a `fork` inherited from its parent: the
    /// child maps the parent's pages (copy-on-fork is a page-table copy, not a
    /// byte copy) and must not free the run out from under it.
    owned: bool = true,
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

/// Fd is one entry of a process's descriptor table: a file on the mounted
/// filesystem, one end of a pipe, the console, or /dev/null.
const Fd = union(enum) {
    /// file is a descriptor the filesystem client handed out.
    file: i64,
    /// pipe_read is the read end of `pipe_pool[pipe_read]`.
    pipe_read: u32,
    /// pipe_write is the write end of `pipe_pool[pipe_write]`.
    pipe_write: u32,
    /// console is stdout/stderr, written to the emulator's console writer.
    console: void,
    /// dev_null is /dev/null: reads are EOF, writes are discarded.
    dev_null: void,
};

/// Pipe is one in-memory pipe: a ring buffer and the live ends. A `fork`
/// duplicates a descriptor, so the two counts rise; `close` drops them, and
/// only when `writers` reaches zero does a reader see EOF.
const Pipe = struct {
    used: bool = false,
    head: u64 = 0,
    tail: u64 = 0,
    readers: u32 = 0,
    writers: u32 = 0,
    buf: [pipe_bytes]u8 = undefined,
};

/// PipeWaiter is a thread parked on a pipe read with no data yet.
const PipeWaiter = struct {
    pipe: u32 = 0,
    thread: ?*Thread = null,
    req_id: u64 = 0,
    buf: u64 = 0,
    len: u64 = 0,
};

/// Wait4Waiter is a thread parked in `wait4` for a child to exit.
const Wait4Waiter = struct {
    thread: ?*Thread = null,
    req_id: u64 = 0,
    pid: i64 = 0,
    status_va: u64 = 0,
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
linux: *Linux = undefined,
/// live marks a process_pool slot in use; a dead process is reaped by its
/// parent's `wait4`, which clears it.
live: bool = false,
/// slot is which process_pool slot this process occupies. It is stable, so a
/// pointer to the process is stable.
slot: usize = 0,
/// pid is the Linux process id the guest sees; parent_pid is its parent's
/// (0 for the process the emulator started).
pid: u64 = 0,
parent_pid: u64 = 0,
/// exited and exit_status record a finished process so `wait4` can collect it.
/// A process is reaped (its slot freed) only by its parent's `wait4`.
exited: bool = false,
reaped: bool = false,
exit_status: u64 = 0,
/// root is the main thread's environment; every region is mounted for it.
root: *Thread = undefined,
/// threads holds every live task, the root included.
threads: [max_threads]?*Thread = @splat(null),
/// regions is the guest's address space. It points into `region_pool[slot]` so
/// a `Linux` on a small scenario stack does not carry a multi-hundred-KiB
/// table, and each process has its own.
regions: *[max_regions]Region = undefined,
region_count: usize = 0,
/// fds is the descriptor table. Entries 0, 1, and 2 are wired to /dev/null
/// and the console until something redirects them.
fds: [max_fds]?Fd = @splat(null),
/// waiters are the threads parked in futex(WAIT).
waiters: [max_waiters]Waiter = @splat(.{}),
/// wait4_waiters are the threads parked in `wait4`.
wait4_waiters: [max_threads]Wait4Waiter = @splat(.{}),
/// next_mmap is the bump cursor for `mmap(NULL)`.
next_mmap: u64 = mmap_base,
/// brk_cur is the current program break.
brk_cur: u64 = 0,
/// next_tid numbers Linux tids within this process.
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
/// pt_table is the process's shared page-table builder. Every thread uses
/// the same root, so a mapping made for one thread is visible to all, which
/// is what `clone(CLONE_VM)` and pthreads need.
pt_table: cap.PageTable = undefined,
/// pt_ready is set once `ensureDomain` has minted the shared root and pools.
pt_ready: bool = false,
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
pub fn init(linux: *Linux, slot: usize) Process {
    return .{ .linux = linux, .slot = slot, .regions = &region_pool[slot] };
}

/// allocProcess finds a free process slot and returns it, initialized. The
/// caller fills in the address space and spawns the root thread.
pub fn allocProcess(linux: *Linux) ?*Process {
    for (&process_pool, 0..) |*p, i| {
        if (p.live) continue;
        p.* = Process.init(linux, i);
        p.live = true;
        p.pid = linux.nextPid();
        return p;
    }
    return null;
}

/// freeProcess releases a reaped process slot and its pipe references.
fn freeProcess(p: *Process) void {
    for (p.fds) |f| {
        if (f) |fd| switch (fd) {
            .pipe_read => |i| {
                if (pipe_pool[i].readers > 0) pipe_pool[i].readers -= 1;
            },
            .pipe_write => |i| {
                if (pipe_pool[i].writers > 0) pipe_pool[i].writers -= 1;
            },
            else => {},
        };
    }
    p.live = false;
}

/// result maps an internal failure to a Linux return value, so a syscall
/// handler returns `abi.Result` without an error set.
pub fn result(r: SyscallError!Result) Result {
    return r catch |e| .{ .value = errno(errnoOf(e)) };
}

// -- memory ------------------------------------------------------------

/// ensureDomain mints this process's page-table root and per-level pools from
/// its own memory the first time it is needed. Every thread shares the one
/// root, so the kernel keeps no allocator and a mapping is process-wide.
fn ensureDomain(self: *Process) SyscallError!void {
    if (self.pt_ready) return;
    const pool_pages: u16 = 8;
    const pool_bytes: u64 = @as(u64, pool_pages) * page_bytes;
    // One page-aligned run: the root page, then three pool runs at 32 KiB
    // offsets. `mint_space` only needs each sub-range page-aligned with a
    // power-of-two byte length, not aligned to that length.
    const domain_bytes: u64 = 4 * pool_bytes;
    const mem = self.linux.alloc.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(page_bytes), @intCast(domain_bytes)) catch return error.NoMemory;
    @memset(mem, 0);
    const base = @intFromPtr(mem.ptr);
    const root_tok = self.linux.caps.mint_space(self.linux.io, base, page_bytes) catch return error.NoMemory;
    const l0_tok = self.linux.caps.mint_space(self.linux.io, base + pool_bytes, pool_bytes) catch return error.NoMemory;
    const l1_tok = self.linux.caps.mint_space(self.linux.io, base + 2 * pool_bytes, pool_bytes) catch return error.NoMemory;
    const l2_tok = self.linux.caps.mint_space(self.linux.io, base + 3 * pool_bytes, pool_bytes) catch return error.NoMemory;
    // The frames must have no userspace reference before the kernel can take
    // them as page-table nodes, so drop our own mapping of the run.
    if (self.linux.ownTable()) |tbl| {
        tbl.unmapRange(base, domain_bytes) catch {};
    }
    const root = self.linux.caps.ptnodeCreate(self.linux.io, root_tok, 1, 3) catch return error.NoMemory;
    const p0 = self.linux.caps.ptnodeCreate(self.linux.io, l0_tok, pool_pages, 0) catch return error.NoMemory;
    const p1 = self.linux.caps.ptnodeCreate(self.linux.io, l1_tok, pool_pages, 1) catch return error.NoMemory;
    const p2 = self.linux.caps.ptnodeCreate(self.linux.io, l2_tok, pool_pages, 2) catch return error.NoMemory;
    self.pt_table = cap.PageTable.init(self.linux.caps, self.linux.io, root, 4);
    self.pt_table.setPool(0, p0, pool_pages);
    self.pt_table.setPool(1, p1, pool_pages);
    self.pt_table.setPool(2, p2, pool_pages);
    self.pt_ready = true;
}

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
    try self.record(.{ .start = va, .len = bytes, .run = r.run, .host = r.host, .prot = prot, .tok = r.tok });
}

/// reserve records a `PROT_NONE` span with no host pages behind it.
fn reserve(self: *Process, va: u64, len: u64) SyscallError!void {
    if (len == 0) return;
    const bytes = (len + page_bytes - 1) / page_bytes * page_bytes;
    try self.record(.{ .start = va, .len = bytes, .prot = PROT.NONE });
}

/// mountAll maps `len` bytes of a run into the process's shared table. One
/// mapping serves every thread, since they all point at the same root.
fn mountAll(self: *Process, dst: cap.MemPrefix, tok: cap.Cap.Token, len: u64) !void {
    try self.ensureDomain();
    const pages = len / page_bytes;
    try self.pt_table.mapRange(dst.start, tok, 0, pages, .{ .read = true, .write = true, .execute = true });
}

/// mapAllRegions maps every backed region into the process's shared table. It
/// is how a fork child inherits the parent's pages after minting its own root.
fn mapAllRegions(self: *Process) void {
    for (self.regions[0..self.region_count]) |region| {
        if (region.host == null) continue;
        const tok = self.mintRegion(region) catch continue;
        self.mountAll(.{ .start = @intCast(region.start), .log_size = 0 }, tok, region.len) catch continue;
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

/// loadPath is `load` for a guest ELF on the mounted filesystem: it reads the
/// header and program headers through the filesystem client and copies each
/// segment's bytes straight into the pages it just mapped. Nothing the size of
/// the compiler is ever held twice, which a separate source buffer would force.
pub fn loadPath(self: *Process, path: []const u8) SyscallError!u64 {
    const f = self.linux.fs orelse return error.NoRegion;
    const fd = f.open(self.linux.io, posix.at_fdcwd, path, posix.O.RDONLY);
    if (fd < 0) return error.NoRegion;
    defer _ = f.close(self.linux.io, fd);

    var eh_buf: [@sizeOf(abi.ElfHeader)]u8 = undefined;
    if (try preadFile(self, f, fd, 0, &eh_buf) != eh_buf.len) return error.Bad;
    const eh: *const abi.ElfHeader = @ptrCast(@alignCast(&eh_buf));
    if (!std.mem.eql(u8, eh.ident[0..4], "\x7fELF")) return error.Bad;
    if (eh.e_machine != em_expected) return error.Bad;
    self.entry = eh.e_entry;
    self.phdr = 0;
    self.phent = eh.e_phentsize;
    self.phnum = eh.e_phnum;

    var last_end: u64 = 0;
    var i: usize = 0;
    while (i < eh.e_phnum) : (i += 1) {
        var ph_buf: [@sizeOf(abi.ProgramHeader)]u8 = undefined;
        const ph_off = eh.e_phoff + i * eh.e_phentsize;
        if (try preadFile(self, f, fd, ph_off, &ph_buf) != ph_buf.len) return error.Bad;
        const ph: *const abi.ProgramHeader = @ptrCast(@alignCast(&ph_buf));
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
            var done: u64 = 0;
            while (done < ph.p_filesz) {
                const want: u32 = @intCast(@min(ph.p_filesz - done, f.bulkBuffer().len));
                const n = f.pread(self.linux.io, fd, ph.p_offset + done, want);
                if (n <= 0) return error.Bad;
                @memcpy(r.host.?[dst_off + @as(usize, @intCast(done)) ..][0..@intCast(n)], f.bulkReply());
                done += @intCast(n);
            }
        }
        last_end = @max(last_end, map_end);
    }
    self.brk_cur = std.mem.alignForward(u64, last_end, page_bytes);
    try self.commit(stack_top - stack_bytes, stack_bytes, PROT.READ | PROT.WRITE);
    return eh.e_entry;
}

/// preadFile reads `buf.len` bytes at `offset` through the filesystem client.
fn preadFile(self: *Process, f: *posix.Client, fd: i64, offset: u64, buf: []u8) !usize {
    var got: usize = 0;
    while (got < buf.len) {
        const want: u32 = @intCast(@min(buf.len - got, f.bulkBuffer().len));
        const n = f.pread(self.linux.io, fd, offset + got, want);
        if (n < 0) return error.Fault;
        if (n == 0) break;
        @memcpy(buf[got..][0..@intCast(n)], f.bulkReply());
        got += @intCast(n);
    }
    return got;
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
    const t = &thread_pool[self.slot][slot];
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
    // takes the page over, so it is never mapped into the child. A page with a
    // userspace reference cannot be claimed, so drop our own mapping first.
    const block = try self.allocRun(page_bytes);
    if (self.linux.ownTable()) |tbl| {
        tbl.unmapRange(@intFromPtr(block.host), page_bytes) catch {};
    }
    try self.ensureDomain();
    // Every thread shares the process's one root, so the new environment sees
    // every mapping already made and needs none of its own.
    const child = self.linux.caps.create(self.linux.io, block.tok, self.pt_table.root, config) catch return error.NoMemory;
    t.id = child.id;
    t.cap = child.cap;
    t.tid = self.next_tid;
    self.next_tid += 1;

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

/// sysExit ends one task (`exit`) or the whole process (`exit_group`). When
/// the last task leaves, the process is marked exited and its parent is woken.
pub fn sysExit(self: *Process, t: *Thread, group: bool, status: u64) SyscallError!Result {
    if (group) {
        for (self.threads) |maybe| {
            const other = maybe orelse continue;
            if (!other.exited) self.finish(other, status);
        }
    } else {
        self.finish(t, status);
    }
    self.markExitedIfDone(status);
    return .parked;
}

/// markExitedIfDone records the process as finished once every task has left
/// and wakes its parent's `wait4`.
fn markExitedIfDone(self: *Process, status: u64) void {
    if (self.exited) return;
    for (self.threads) |maybe| {
        const t = maybe orelse continue;
        if (!t.exited) return;
    }
    self.exited = true;
    self.exit_status = status;
    self.linux.wakeWait4(self.parent_pid);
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
    if (fd >= max_fds) return .{ .value = errno(E.BADF) };
    const slot = self.fds[fd] orelse return .{ .value = errno(E.BADF) };
    switch (slot) {
        .dev_null => return .{ .value = len },
        .console => {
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
        },
        .file => |h| {
            const f = self.linux.fs orelse return .{ .value = errno(E.BADF) };
            const bulk = f.bulkBuffer();
            var done: u64 = 0;
            while (done < len) {
                const n: usize = @intCast(@min(len - done, bulk.len));
                try self.read(buf + done, bulk[0..n]);
                const w = f.writeBulk(self.linux.io, h, @intCast(n));
                if (w < 0) return .{ .value = @bitCast(w) };
                done += @intCast(w);
                if (w == 0) break;
            }
            return .{ .value = done };
        },
        .pipe_write => |i| return self.pipeWrite(i, buf, len),
        .pipe_read => return .{ .value = errno(E.BADF) },
    }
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
        const n = f.getcwd(self.linux.io, @intCast(@min(size, f.bulkBuffer().len)));
        if (n < 0) return .{ .value = @bitCast(n) };
        const cwd = f.bulkReply();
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

fn fsClient(self: *Process) ?*posix.Client {
    return self.linux.fs;
}

/// dirFd maps a Linux directory descriptor to the filesystem client's handle,
/// passing `AT_FDCWD` through and falling back to it for a non-directory.
fn dirFd(self: *Process, dirfd: u64) i64 {
    const d: i64 = @bitCast(dirfd);
    if (d == posix.at_fdcwd) return d;
    return self.fsFd(dirfd) orelse posix.at_fdcwd;
}

/// fsFd maps a Linux descriptor to the filesystem client's handle, or null
/// when the descriptor names a pipe, the console, or /dev/null.
fn fsFd(self: *Process, fd: u64) ?i64 {
    if (fd >= max_fds) return null;
    const slot = self.fds[fd] orelse return null;
    return switch (slot) {
        .file => |h| h,
        else => null,
    };
}

pub fn sysOpenat(self: *Process, dirfd: u64, path_va: u64, flags: u64, mode: u64) SyscallError!Result {
    _ = mode;
    const f = self.fsClient() orelse return .{ .value = errno(E.NOENT) };
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    // The sandbox has no procfs; answer the executable path the emulator was
    // told to run, so a self re-exec (a linker, `zig build-exe`) works.
    const h = if (std.mem.eql(u8, path, "/proc/self/exe"))
        f.open(self.linux.io, self.dirFd(dirfd), self.linux.guest_path, @intCast(flags))
    else
        f.open(self.linux.io, self.dirFd(dirfd), path, @intCast(flags));
    if (h < 0) return .{ .value = @bitCast(h) };
    const fd = self.allocFd(.{ .file = h }) orelse {
        _ = f.close(self.linux.io, h);
        return .{ .value = errno(E.NOSPC) };
    };
    return .{ .value = @intCast(fd) };
}

pub fn sysRead(self: *Process, t: *Thread, fd: u64, buf_va: u64, len: u64) SyscallError!Result {
    if (fd >= max_fds) return .{ .value = errno(E.BADF) };
    const slot = self.fds[fd] orelse return .{ .value = errno(E.BADF) };
    switch (slot) {
        .dev_null => return .{ .value = 0 },
        .console => return .{ .value = errno(E.BADF) },
        .file => |h| {
            const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
            const want: u32 = @intCast(@min(len, f.bulkBuffer().len));
            const n = f.read(self.linux.io, h, want);
            if (n < 0) return .{ .value = @bitCast(n) };
            if (n > 0) try self.write(buf_va, f.bulkReply());
            return .{ .value = @intCast(n) };
        },
        .pipe_read => |i| return self.pipeRead(t, i, buf_va, len),
        .pipe_write => return .{ .value = errno(E.BADF) },
    }
}

/// sysPwritev implements `pwritev(fd, iov, iovcnt, offset)`: it writes each
/// iovec in turn to the filesystem service.
pub fn sysPwritev(self: *Process, fd: u64, iov_va: u64, count: u64, offset: u64) SyscallError!Result {
    if (fd <= 2) return .{ .value = errno(E.BADF) };
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    var total: u64 = 0;
    var off: u64 = offset;
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        const base = try self.readInt(u64, iov_va + i * 16);
        const len = try self.readInt(u64, iov_va + i * 16 + 8);
        var done: u64 = 0;
        while (done < len) {
            const n: usize = @intCast(@min(len - done, f.bulkBuffer().len));
            try self.read(base + done, f.bulkBuffer()[0..n]);
            const w = f.pwriteBulk(self.linux.io, @intCast(fd), off + done, @intCast(n));
            if (w < 0) {
                if (total > 0) return .{ .value = total };
                return .{ .value = @bitCast(w) };
            }
            done += @intCast(w);
            if (w == 0) break;
        }
        total += done;
        off += done;
    }
    return .{ .value = total };
}

pub fn sysReadv(self: *Process, fd: u64, iov: u64, count: u64) SyscallError!Result {
    return self.readvAt(fd, iov, count, null);
}

pub fn sysPreadv(self: *Process, fd: u64, iov: u64, count: u64, offset: u64) SyscallError!Result {
    return self.readvAt(fd, iov, count, offset);
}

/// readvAt implements `readv`/`preadv`: it fills each iovec in turn from the
/// filesystem service, stopping at EOF or at the first error after any bytes
/// have been read.
fn readvAt(self: *Process, fd: u64, iov_va: u64, count: u64, pread_off: ?u64) SyscallError!Result {
    if (fd == 0 and pread_off == null) return .{ .value = 0 };
    if (fd <= 2) return .{ .value = errno(E.BADF) };
    const h = self.fsFd(fd) orelse return .{ .value = errno(E.BADF) };
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    var total: u64 = 0;
    var off: u64 = pread_off orelse 0;
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        const base = try self.readInt(u64, iov_va + i * 16);
        const len = try self.readInt(u64, iov_va + i * 16 + 8);
        if (len == 0) continue;
        const want: u32 = @intCast(@min(len, f.bulkBuffer().len));
        const n = if (pread_off != null)
            f.pread(self.linux.io, h, off, want)
        else
            f.read(self.linux.io, h, want);
        if (n < 0) {
            if (total > 0) break;
            return .{ .value = @bitCast(n) };
        }
        if (n == 0) break;
        try self.write(base, f.bulkReply());
        total += @intCast(n);
        off += @intCast(n);
    }
    return .{ .value = total };
}

pub fn sysPread(self: *Process, fd: u64, buf_va: u64, len: u64, offset: u64) SyscallError!Result {
    const h = self.fsFd(fd) orelse return .{ .value = errno(E.BADF) };
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    const want: u32 = @intCast(@min(len, f.bulkBuffer().len));
    const n = f.pread(self.linux.io, h, offset, want);
    if (n < 0) return .{ .value = @bitCast(n) };
    if (n > 0) try self.write(buf_va, f.bulkReply());
    return .{ .value = @intCast(n) };
}

pub fn sysPwrite(self: *Process, fd: u64, buf_va: u64, len: u64, offset: u64) SyscallError!Result {
    const h = self.fsFd(fd) orelse return .{ .value = errno(E.BADF) };
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    const bulk = f.bulkBuffer();
    var done: u64 = 0;
    while (done < len) {
        const n: usize = @intCast(@min(len - done, bulk.len));
        try self.read(buf_va + done, bulk[0..n]);
        const w = f.pwriteBulk(self.linux.io, h, offset + done, @intCast(n));
        if (w < 0) return .{ .value = @bitCast(w) };
        done += @intCast(w);
        if (w == 0) break;
    }
    return .{ .value = done };
}

pub fn sysFtruncate(self: *Process, fd: u64, len: u64) SyscallError!Result {
    const h = self.fsFd(fd) orelse return .{ .value = errno(E.BADF) };
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    return .{ .value = @bitCast(f.ftruncate(self.linux.io, h, len)) };
}

pub fn sysClose(self: *Process, fd: u64) SyscallError!Result {
    if (fd >= max_fds) return .{ .value = errno(E.BADF) };
    if (self.fds[fd] == null) return .{ .value = errno(E.BADF) };
    self.closeFd(fd);
    return .{ .value = 0 };
}

pub fn sysLseek(self: *Process, fd: u64, off: u64, whence: u64) SyscallError!Result {
    const h = self.fsFd(fd) orelse return .{ .value = errno(E.BADF) };
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    const r = f.lseek(self.linux.io, h, @bitCast(off), @intCast(whence));
    return .{ .value = @bitCast(r) };
}

pub fn sysFstat(self: *Process, fd: u64, stat_va: u64) SyscallError!Result {
    const h = self.fsFd(fd) orelse return .{ .value = errno(E.BADF) };
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    const r = f.fstat(self.linux.io, h);
    if (r < 0) return .{ .value = @bitCast(r) };
    try self.writeStat(stat_va, f.reply());
    return .{ .value = 0 };
}

pub fn sysNewfstatat(self: *Process, dirfd: u64, path_va: u64, stat_va: u64, flags: u64) SyscallError!Result {
    const f = self.fsClient() orelse return .{ .value = errno(E.NOENT) };
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    // AT_EMPTY_PATH (0x1000) means "stat the file dirfd names": the path is
    // empty and the descriptor is the target. glibc and Zig's startup use it
    // to stat an already-open executable.
    const r = if (path.len == 0 and flags & 0x1000 != 0)
        f.fstat(self.linux.io, self.dirFd(dirfd))
    else
        f.stat(self.linux.io, self.dirFd(dirfd), path);
    if (r < 0) return .{ .value = @bitCast(r) };
    try self.writeStat(stat_va, f.reply());
    return .{ .value = 0 };
}

/// sysStatx implements `statx(dirfd, path, flags, mask, buf)`. linuxemu has no
/// native statx, so the generic `Stat` the filesystem service returns is
/// expanded into `struct statx` here. `AT_EMPTY_PATH` stats the descriptor.
pub fn sysStatx(self: *Process, dirfd: u64, path_va: u64, flags: u64, mask: u64, buf_va: u64) SyscallError!Result {
    _ = mask;
    const f = self.fsClient() orelse return .{ .value = errno(E.NOENT) };
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    const r = if (path.len == 0 and flags & 0x1000 != 0)
        f.fstat(self.linux.io, self.dirFd(dirfd))
    else
        f.stat(self.linux.io, self.dirFd(dirfd), path);
    if (r < 0) return .{ .value = @bitCast(r) };
    try self.writeStatx(buf_va, f.reply());
    return .{ .value = 0 };
}

/// writeStatx writes `struct statx` from the service's generic `Stat` bytes.
/// The layout matches `include/uapi/linux/stat.h`; the timestamps are
/// `statx_timestamp` (seconds, nanoseconds, reserved).
fn writeStatx(self: *Process, va: u64, bytes: []const u8) SyscallError!void {
    if (bytes.len < @sizeOf(posix.Stat)) return error.Bad;
    var st: posix.Stat = undefined;
    @memcpy(std.mem.asBytes(&st), bytes[0..@sizeOf(posix.Stat)]);
    var zeros: [256]u8 = @splat(0);
    try self.write(va, &zeros);
    const blocks: u64 = (st.size + 511) / 512;
    const mode: u16 = @truncate(st.mode);
    try self.writeInt(u32, va + 0, 0x7ff); // stx_mask: STATX_BASIC_STATS
    try self.writeInt(u32, va + 4, 4096); // stx_blksize
    try self.writeInt(u32, va + 16, st.nlink); // stx_nlink
    try self.writeInt(u32, va + 20, st.uid); // stx_uid
    try self.writeInt(u32, va + 24, st.gid); // stx_gid
    try self.writeInt(u16, va + 28, mode); // stx_mode
    try self.writeInt(u64, va + 32, st.ino); // stx_ino
    try self.writeInt(u64, va + 40, st.size); // stx_size
    try self.writeInt(u64, va + 48, blocks); // stx_blocks
    try self.writeInt(i64, va + 64, st.atime); // stx_atime.tv_sec
    try self.writeInt(i64, va + 96, st.ctime); // stx_ctime.tv_sec
    try self.writeInt(i64, va + 112, st.mtime); // stx_mtime.tv_sec
}

pub fn sysGetdents64(self: *Process, fd: u64, buf_va: u64, len: u64) SyscallError!Result {
    const h = self.fsFd(fd) orelse return .{ .value = errno(E.BADF) };
    const f = self.fsClient() orelse return .{ .value = errno(E.BADF) };
    const want: u32 = @intCast(@min(len, f.bulkBuffer().len));
    const n = f.getdents(self.linux.io, h, want);
    if (n < 0) return .{ .value = @bitCast(n) };
    if (n > 0) try self.write(buf_va, f.bulkReply());
    return .{ .value = @intCast(n) };
}

pub fn sysChdir(self: *Process, path_va: u64) SyscallError!Result {
    const f = self.fsClient() orelse return .{ .value = errno(E.NOENT) };
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    return .{ .value = @bitCast(f.chdir(self.linux.io, posix.at_fdcwd, path)) };
}

pub fn sysFaccessat(self: *Process, dirfd: u64, path_va: u64, mode: u64, flags: u64) SyscallError!Result {
    _ = flags;
    const f = self.fsClient() orelse return .{ .value = errno(E.NOENT) };
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    return .{ .value = @bitCast(f.access(self.linux.io, self.dirFd(dirfd), path, @intCast(mode))) };
}

pub fn sysReadlinkat(self: *Process, dirfd: u64, path_va: u64, buf_va: u64, len: u64) SyscallError!Result {
    const f = self.fsClient() orelse return .{ .value = errno(E.INVAL) };
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    if (std.mem.eql(u8, path, "/proc/self/exe")) {
        const exe = self.linux.guest_path;
        const n: usize = @intCast(@min(len, exe.len));
        try self.write(buf_va, exe[0..n]);
        return .{ .value = @intCast(n) };
    }
    const n = f.readlink(self.linux.io, self.dirFd(dirfd), path, @intCast(@min(len, f.bulkBuffer().len)));
    if (n < 0) return .{ .value = @bitCast(n) };
    if (n > 0) try self.write(buf_va, f.bulkReply());
    return .{ .value = @intCast(n) };
}

pub fn sysMkdirat(self: *Process, dirfd: u64, path_va: u64, mode: u64) SyscallError!Result {
    const f = self.fsClient() orelse return .{ .value = errno(E.ROFS) };
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    return .{ .value = @bitCast(f.mkdir(self.linux.io, self.dirFd(dirfd), path, @intCast(mode))) };
}

pub fn sysUnlinkat(self: *Process, dirfd: u64, path_va: u64, flags: u64) SyscallError!Result {
    const f = self.fsClient() orelse return .{ .value = errno(E.ROFS) };
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    const removedir: u64 = 0x200;
    const r = if (flags & removedir != 0) f.rmdir(self.linux.io, self.dirFd(dirfd), path) else f.unlink(self.linux.io, self.dirFd(dirfd), path);
    return .{ .value = @bitCast(r) };
}

/// writeStat writes the guest architecture's `struct stat` from the service's
/// generic `Stat` bytes. The two layouts differ (amd64 is 144 bytes with a
/// 64-bit nlink; riscv64 is 128 bytes with a 32-bit nlink), so the fields are
/// written by offset.
fn writeStat(self: *Process, stat_va: u64, bytes: []const u8) SyscallError!void {
    if (bytes.len < @sizeOf(posix.Stat)) return error.Bad;
    var st: posix.Stat = undefined;
    @memcpy(std.mem.asBytes(&st), bytes[0..@sizeOf(posix.Stat)]);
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

/// sysMremap grows or shrinks a committed mapping. Growing extends it in
/// place by committing the new tail, so the caller's address is preserved and
/// the existing pages are untouched; shrinking trims the tail. Zig's allocator
/// grows large spans this way, and an `ENOSYS` here is reported as OOM.
pub fn sysMremap(self: *Process, old_addr: u64, old_size: u64, new_size: u64, flags: u64, new_addr: u64) SyscallError!Result {
    _ = old_size;
    _ = flags;
    _ = new_addr;
    if (new_size == 0) return .{ .value = errno(E.INVAL) };
    const r = self.findCommitted(old_addr) orelse return .{ .value = errno(E.FAULT) };
    const new_bytes = std.mem.alignForward(u64, new_size, page_bytes);
    if (new_bytes == r.len) return .{ .value = old_addr };
    if (new_bytes < r.len) {
        self.unmountRange(r.start + new_bytes, r.len - new_bytes);
        r.len = new_bytes;
        return .{ .value = old_addr };
    }
    try self.commit(old_addr + r.len, new_bytes - r.len, r.prot);
    return .{ .value = old_addr };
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

/// unmountRange unmounts `[at, at + len)` from every live thread. The cap
/// protocol names a mapping by a power-of-two prefix, so a non-power-of-two
/// range is unmounted as the sum of its aligned power-of-two pieces.
fn unmountRange(self: *Process, at0: u64, len: u64) void {
    if (!self.pt_ready) return;
    self.pt_table.unmapRange(at0, len) catch {};
}

/// sysMunmap releases the committed regions fully inside `[va, va + len)`:
/// it unmounts each from every live thread, hands the host run back to the
/// allocator, and forgets the region. A partial overlap is left mapped, which
/// leaks at worst a page; the guest's allocator frees whole runs.
pub fn sysMunmap(self: *Process, va: u64, len: u64) SyscallError!Result {
    if (len == 0) return .{ .value = errno(E.INVAL) };
    const bytes = std.mem.alignForward(u64, len, page_bytes);
    const end = va + bytes;
    var i: usize = 0;
    while (i < self.region_count) {
        const r = self.regions[i];
        if (r.host != null and r.start >= va and r.start + r.len <= end) {
            self.unmountRange(r.start, r.len);
            self.linux.alloc.free(r.host.?[0..r.run]);
            self.region_count -= 1;
            self.regions[i] = self.regions[self.region_count];
            continue;
        }
        i += 1;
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

// -- descriptors, pipes, and process creation ---------------------------

/// initFds wires the initial descriptor table: /dev/null on stdin, the console
/// on stdout and stderr.
pub fn initFds(self: *Process) void {
    self.fds = @splat(null);
    self.fds[0] = .{ .dev_null = {} };
    self.fds[1] = .{ .console = {} };
    self.fds[2] = .{ .console = {} };
}

fn allocFd(self: *Process, fd: Fd) ?u64 {
    for (&self.fds, 0..) |*slot, i| {
        if (slot.* == null) {
            slot.* = fd;
            return @intCast(i);
        }
    }
    return null;
}

/// closeFd drops one descriptor, closing whatever it names. Dropping a pipe
/// end wakes readers so a peer blocked on the pipe sees data or EOF.
fn closeFd(self: *Process, fd: u64) void {
    const slot = self.fds[fd] orelse return;
    self.fds[fd] = null;
    switch (slot) {
        .file => |h| {
            if (self.linux.fs) |f| _ = f.close(self.linux.io, h);
        },
        .pipe_read => |i| {
            if (pipe_pool[i].readers > 0) pipe_pool[i].readers -= 1;
            self.linux.servicePipes();
        },
        .pipe_write => |i| {
            if (pipe_pool[i].writers > 0) pipe_pool[i].writers -= 1;
            self.linux.servicePipes();
        },
        else => {},
    }
}

fn copyPipeOut(self: *Process, i: u32, buf_va: u64, len: u64) SyscallError!u64 {
    const p = &pipe_pool[i];
    const used = p.tail - p.head;
    if (used == 0) return 0;
    const n: usize = @intCast(@min(len, used));
    var chunk: [4096]u8 = undefined;
    var done: usize = 0;
    while (done < n) {
        const take = @min(n - done, chunk.len);
        for (chunk[0..take]) |*b| {
            b.* = p.buf[@intCast(p.head % pipe_bytes)];
            p.head += 1;
        }
        try self.write(buf_va + done, chunk[0..take]);
        done += take;
    }
    return @intCast(n);
}

fn pipeRead(self: *Process, t: *Thread, i: u32, buf_va: u64, len: u64) SyscallError!Result {
    const p = &pipe_pool[i];
    if (p.head == p.tail) {
        if (p.writers == 0) return .{ .value = 0 };
        for (&pipe_waiters) |*w| {
            if (w.thread != null) continue;
            w.* = .{ .pipe = i, .thread = t, .req_id = t.req, .buf = buf_va, .len = len };
            return .parked;
        }
        return .{ .value = errno(E.AGAIN) };
    }
    const n = self.copyPipeOut(i, buf_va, len) catch return .{ .value = errno(E.FAULT) };
    return .{ .value = @intCast(n) };
}

fn pipeWrite(self: *Process, i: u32, buf_va: u64, len: u64) SyscallError!Result {
    const p = &pipe_pool[i];
    if (p.readers == 0) return .{ .value = errno(E.PIPE) };
    const used = p.tail - p.head;
    const free = pipe_bytes - used;
    if (free == 0) return .{ .value = errno(E.AGAIN) };
    const n: usize = @intCast(@min(len, free));
    var chunk: [4096]u8 = undefined;
    var done: usize = 0;
    while (done < n) {
        const take = @min(n - done, chunk.len);
        try self.read(buf_va + done, chunk[0..take]);
        for (chunk[0..take]) |b| {
            p.buf[@intCast(p.tail % pipe_bytes)] = b;
            p.tail += 1;
        }
        done += take;
    }
    self.linux.servicePipes();
    return .{ .value = @intCast(n) };
}

/// servicePipeWaiters completes every parked pipe read this process owns that
/// can now finish.
pub fn servicePipeWaiters(self: *Process) bool {
    var progressed = false;
    for (&pipe_waiters) |*w| {
        const t = w.thread orelse continue;
        if (t.process != self) continue;
        const p = &pipe_pool[w.pipe];
        if (p.head == p.tail and p.writers != 0) continue;
        const n = self.copyPipeOut(w.pipe, w.buf, w.len) catch 0;
        w.thread = null;
        t.reply(self.linux.io, w.req_id, n);
        progressed = true;
    }
    return progressed;
}

fn dupPipeRef(self: *Process, slot: Fd) void {
    _ = self;
    switch (slot) {
        .pipe_read => |i| pipe_pool[i].readers += 1,
        .pipe_write => |i| pipe_pool[i].writers += 1,
        else => {},
    }
}

pub fn sysPipe2(self: *Process, fds_va: u64, flags: u64) SyscallError!Result {
    _ = flags;
    var i: u32 = 0;
    const found = for (&pipe_pool, 0..) |*p, k| {
        if (!p.used) {
            p.* = .{ .used = true, .readers = 1, .writers = 1 };
            break @as(u32, @intCast(k));
        }
    } else return .{ .value = errno(E.NOSPC) };
    i = found;
    const rfd = self.allocFd(.{ .pipe_read = i }) orelse return .{ .value = errno(E.NOSPC) };
    const wfd = self.allocFd(.{ .pipe_write = i }) orelse {
        self.closeFd(rfd);
        return .{ .value = errno(E.NOSPC) };
    };
    try self.writeInt(u32, fds_va, @intCast(rfd));
    try self.writeInt(u32, fds_va + 4, @intCast(wfd));
    return .{ .value = 0 };
}

pub fn sysDup2(self: *Process, oldfd: u64, newfd: u64) SyscallError!Result {
    if (oldfd >= max_fds or newfd >= max_fds) return .{ .value = errno(E.BADF) };
    const slot = self.fds[oldfd] orelse return .{ .value = errno(E.BADF) };
    if (oldfd == newfd) return .{ .value = @intCast(newfd) };
    if (self.fds[newfd] != null) self.closeFd(newfd);
    self.fds[newfd] = slot;
    self.dupPipeRef(slot);
    return .{ .value = @intCast(newfd) };
}

/// sysFork copies the calling process's address space and starts the child at
/// the same point with `a0 = 0`. Only the calling thread survives the fork.
pub fn sysFork(self: *Process, t: *Thread) SyscallError!Result {
    const child = try self.forkChild(t);
    return .{ .value = @intCast(child.pid) };
}

fn forkChild(self: *Process, t: *Thread) SyscallError!*Process {
    const child = allocProcess(self.linux) orelse return error.TooMany;
    child.parent_pid = self.pid;
    child.next_mmap = self.next_mmap;
    child.brk_cur = self.brk_cur;
    child.entry = self.entry;
    child.phdr = self.phdr;
    child.phent = self.phent;
    child.phnum = self.phnum;
    child.rand = self.rand;
    child.now_nanos = self.now_nanos;
    child.fds = self.fds;
    for (child.fds) |f| {
        if (f) |slot| child.dupPipeRef(slot);
    }
    // A `fork` copies the parent's page-table entries, not its pages: the child
    // maps the same runs (mint + mount, the same pages), so the copy is O(vmas)
    // instead of O(hundreds of MiB). `createThread` mounts them.
    for (self.regions[0..self.region_count]) |r| {
        child.record(.{
            .start = r.start,
            .len = r.len,
            .run = r.run,
            .host = r.host,
            .prot = r.prot,
            .tok = r.tok,
            .owned = false,
        }) catch return error.NoMemory;
    }
    child.initFds();
    child.initCompute();
    // The child gets its own root and maps the copied regions into it; it does
    // not share the parent's page table, so a store in one does not reach the
    // other.
    child.ensureDomain() catch return error.NoMemory;
    child.mapAllRegions();
    const ct = try child.createThread();
    child.root = ct;
    var state = self.linux.caps.getState(self.linux.io, t.cap) catch return error.NoMemory;
    state.setRet(0);
    self.linux.caps.setState(self.linux.io, ct.cap, state) catch return error.NoMemory;
    child.schedule(ct);
    return child;
}

/// sysWait4 blocks until a child exits, then reaps it and returns its pid.
pub fn sysWait4(self: *Process, t: *Thread, pid: i64, status_va: u64, options: u64, rusage_va: u64) SyscallError!Result {
    _ = options;
    _ = rusage_va;
    if (self.reapChild(pid, status_va)) |child_pid| return .{ .value = @intCast(child_pid) };
    if (!self.hasChild(pid)) return .{ .value = errno(E.CHILD) };
    for (&self.wait4_waiters) |*w| {
        if (w.thread != null) continue;
        w.* = .{ .thread = t, .req_id = t.req, .pid = pid, .status_va = status_va };
        return .parked;
    }
    return .{ .value = errno(E.AGAIN) };
}

fn hasChild(self: *Process, pid: i64) bool {
    for (&process_pool) |*c| {
        if (!c.live or c.parent_pid != self.pid) continue;
        if (pid > 0 and c.pid != @as(u64, @intCast(pid))) continue;
        return true;
    }
    return false;
}

fn reapChild(self: *Process, pid: i64, status_va: u64) ?u64 {
    for (&process_pool) |*c| {
        if (!c.live or c.parent_pid != self.pid or !c.exited) continue;
        if (pid > 0 and c.pid != @as(u64, @intCast(pid))) continue;
        const child_pid = c.pid;
        if (status_va != 0) {
            const status: u32 = @intCast((c.exit_status & 0xff) << 8);
            self.writeInt(u32, status_va, status) catch {};
        }
        c.reap();
        return child_pid;
    }
    return null;
}

/// reap releases a finished process's threads and address space and frees its
/// slot. Its parent has already collected its status.
fn reap(self: *Process) void {
    for (&self.threads) |*slot| {
        const t = slot.* orelse continue;
        if (!t.exited) self.finish(t, t.exit_status);
        slot.* = null;
    }
    for (self.regions[0..self.region_count]) |r| {
        if (r.owned) {
            if (r.host) |h| self.linux.alloc.free(h[0..r.run]);
        }
    }
    self.region_count = 0;
    freeProcess(self);
}

/// wakeWait4 replies to the parent's parked `wait4` threads.
pub fn wakeWait4(self: *Process) void {
    for (&self.wait4_waiters) |*w| {
        const t = w.thread orelse continue;
        const child_pid = self.reapChild(w.pid, w.status_va) orelse continue;
        t.reply(self.linux.io, w.req_id, child_pid);
        w.* = .{};
    }
}

/// sysExecve replaces the calling process's address space with the ELF at
/// `path`, kills its other threads, and resumes the caller at the new entry.
pub fn sysExecve(self: *Process, t: *Thread, path_va: u64, argv_va: u64, envp_va: u64) SyscallError!Result {
    var pbuf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &pbuf);
    var argv_buf: [max_exec_args][]const u8 = undefined;
    var env_buf: [max_exec_args][]const u8 = undefined;
    const argv = try self.readArgv(argv_va, &argv_buf);
    const env = try self.readArgv(envp_va, &env_buf);
    return self.execReplace(t, path, argv, env);
}

fn readArgv(self: *Process, va: u64, out: *[max_exec_args][]const u8) SyscallError![][]const u8 {
    var n: usize = 0;
    var strs: [max_exec_args][]u8 = undefined;
    if (va == 0) return out[0..0];
    while (n < out.len) : (n += 1) {
        const ptr = try self.readInt(u64, va + n * 8);
        if (ptr == 0) break;
        var buf: [posix.path_max]u8 = undefined;
        const str = try self.readCString(ptr, &buf);
        const dup = self.linux.alloc.dupe(u8, str) catch return error.NoMemory;
        strs[n] = dup;
    }
    for (strs[0..n], 0..) |s, i| out[i] = s;
    return out[0..n];
}

fn execReplace(self: *Process, t: *Thread, path: []const u8, argv: [][]const u8, env: [][]const u8) SyscallError!Result {
    // Drop every other thread and the whole address space.
    for (&self.threads) |*slot| {
        const other = slot.* orelse continue;
        if (other == t) continue;
        if (!other.exited) self.finish(other, 0);
        slot.* = null;
    }
    for (self.regions[0..self.region_count]) |r| {
        if (r.host != null) self.unmountRange(r.start, r.len);
        if (r.owned) {
            if (r.host) |h| self.linux.alloc.free(h[0..r.run]);
        }
    }
    self.region_count = 0;
    self.next_mmap = mmap_base;
    self.argv = argv;
    self.env = env;
    self.entry = try self.loadPath(path);
    const sp = try self.buildStack();
    var state = self.linux.caps.getState(self.linux.io, t.cap) catch return error.NoMemory;
    state.setPC(self.entry);
    state.setSP(sp);
    self.linux.caps.setState(self.linux.io, t.cap, state) catch return error.NoMemory;
    return .{ .value = 0 };
}

pub fn run(self: *Process, image: []const u8, argv: []const []const u8, env: []const []const u8) !u64 {
    self.argv = argv;
    self.env = env;
    _ = try self.load(image);
    try self.start();
    return self.linux.runLoop();
}

/// runPath is `run` for a guest ELF on the filesystem.
pub fn runPath(self: *Process, path: []const u8, argv: []const []const u8, env: []const []const u8) !u64 {
    self.argv = argv;
    self.env = env;
    _ = try self.loadPath(path);
    try self.start();
    return self.linux.runLoop();
}

/// start spawns the process's root thread and gives it the entry point and
/// stack `load`/`buildStack` prepared.
fn start(self: *Process) !void {
    self.initFds();
    self.initCompute();
    self.root = try self.createThread();
    const sp = try self.buildStack();
    var state: svc.Thread = .{};
    state.setPC(self.entry);
    state.setSP(sp);
    try self.linux.caps.setState(self.linux.io, self.root.cap, state);
    self.schedule(self.root);
}

/// thread_pool is the storage for every Thread; the Process points into it. It
/// is global so a thread's address is stable across the whole run.
/// process_pool holds every live process at a stable address, so a `*Process`
/// (or a thread's `process` back-pointer) never moves and keeps `Process` off
/// a scenario stack.
pub var process_pool: [max_procs]Process = @splat(.{});
/// region_pool backs every process's region table; a process points at its own
/// slot with `Process.regions`.
var region_pool: [max_procs][max_regions]Region = @splat(@splat(.{}));
/// thread_pool holds every thread of every process at a stable address.
var thread_pool: [max_procs][max_threads]Thread = undefined;
/// pipe_pool and pipe_waiters back the pipe descriptors and the threads parked
/// reading them.
var pipe_pool: [max_pipes]Pipe = @splat(.{});
var pipe_waiters: [max_procs * max_threads]PipeWaiter = @splat(.{});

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
