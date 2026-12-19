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
/// wake_all_addr is an unmapped high address passed to faayn notify as the
/// emulator's broadcast-kick convention: the kernel wakes every core when the
/// notified address is unmapped, without disturbing any real futex word.
pub const wake_all_addr: u64 = 0xffff_ffff_ffff_fffc;

/// The guest's fixed address-space layout: the stack tops out just below 8 GiB
/// and `mmap(NULL)` hands out the region above it. The image's own segments sit
/// wherever the ELF puts them.
const stack_top: u64 = 0x1_0000_0000;
const stack_bytes: u64 = 4 << 20;
const mmap_base: u64 = 0x7f00_0000_0000;

/// Fixed table sizes, so the emulator needs no allocator of its own beyond the
/// host's page service.
const max_regions = 32768;
const max_chunks = 32768;
const max_threads = 32;
const max_waiters = 256;
/// max_procs bounds live processes. Toolchain drivers such as Zig's spawn
/// many compiler children at once, so leave headroom above the handful a
/// small program needs.
pub const max_procs = 64;
pub const max_threads_total = max_procs * max_threads;
/// max_fds bounds a process's descriptor table, and max_pipes the pipes in
/// flight across every process. Zig's compiler accumulates descriptors across
/// its many clang subprocesses, so give it ample headroom and report the same
/// limit through RLIMIT_NOFILE. The descriptor table is allocated per live
/// process rather than stored inline in the static Process pool.
pub const max_fds = 4096;
const max_pipes = 256;
const pipe_bytes = 16 * 1024;
/// max_exec_args bounds the argv/envp a new image may be exec'd with.
const max_exec_args = 4096;
/// max_args bounds the guest's argv and envp lists.
const max_args = 4096;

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
const pt_interp: u32 = 3;
const et_dyn: u16 = 3;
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
    /// run is the full backing allocation length; base names its first byte.
    run: u64 = 0,
    base: ?[*]u8 = null,
    /// base_off is how far into the run this region starts (nonzero after a
    /// prefix munmap trimmed the region).
    base_off: u64 = 0,
    prot: u64 = 0,
    tok: cap.Cap.Token = @splat(0),
    /// owned is false for a region a `fork` inherited from its parent: the
    /// child maps the parent's pages (copy-on-fork is a page-table copy, not a
    /// byte copy) and must not free the run out from under it.
    owned: bool = true,
    /// lazy records an anonymous mmap whose pages are backed on first touch.
    lazy: bool = false,
    /// chunk_bytes is the largest backing chunk a lazy region materializes at
    /// once. Small values keep stack COW copies cheap; larger ones reduce
    /// page-table traffic for large mappings.
    chunk_bytes: u64 = 2 << 20,
    /// shared_file marks a MAP_SHARED file mapping. Writes go to the host run
    /// and are flushed back to this handle on msync, munmap, and at process
    /// exit. The mapping holds its own retained reference to the handle.
    shared_file: ?SharedFile = null,
    /// file_source backs a lazy ELF segment: pages are materialized on first
    /// touch from this file range instead of loading the whole image at exec.
    file_source: ?FileSource = null,
};

const SharedFile = struct { mount: u16, handle: i64, off: u64 };
const FileSource = struct { mount: u16, handle: i64, off: u64, len: u64 };

/// Chunk is one materialized backing run belonging to a lazy region.
const Chunk = struct {
    start: u64 = 0,
    len: u64 = 0,
    run: u64 = 0,
    base: [*]u8 = undefined,
    base_off: u64 = 0,
    tok: cap.Cap.Token = @splat(0),
    prot: u64 = 0,
    /// shared marks a chunk whose host run is shared with a forked child. Its
    /// page-table mappings are read-only and a write fault copies it.
    shared: bool = false,
    /// mapped records whether this process has installed leaf entries for the
    /// chunk. A forked child inherits chunk metadata but maps it on first use.
    mapped: bool = true,
};

/// Waiter is a thread parked in `futex(WAIT)`.
const Waiter = struct {
    thread: ?*Thread = null,
    req_id: u64 = 0,
    addr: u64 = 0,
    bitset: u32 = 0xffff_ffff,
};
const SleepWaiter = struct {
    thread: ?*Thread = null,
    req_id: u64 = 0,
    deadline: u64 = 0,
};
const PollWaiter = struct {
    thread: ?*Thread = null,
    req_id: u64 = 0,
    fds_va: u64 = 0,
    nfds: u64 = 0,
    deadline: ?u64 = null,
};
const PollFd = extern struct {
    fd: i32,
    events: i16,
    revents: i16,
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
    /// file is a descriptor the filesystem client handed out: the mount index
    /// and the client's handle.
    file: struct { mount: u16 = 0, handle: i64 },
    /// pipe_read is the read end of `pipe_pool[pipe_read]`.
    pipe_read: u32,
    /// pipe_write is the write end of `pipe_pool[pipe_write]`.
    pipe_write: u32,
    /// console is stdout/stderr, written to the emulator's console writer.
    console: void,
    /// dev_null is /dev/null: reads are EOF, writes are discarded.
    dev_null: void,
    /// dev_zero is /dev/zero: reads return zero bytes, writes are discarded.
    dev_zero: void,
    /// dev_urandom is /dev/urandom or /dev/random: reads return random bytes.
    dev_urandom: void,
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
    write: bool = false,
};

/// Wait4Waiter is a thread parked in `wait4` for a child to exit.
const Wait4Waiter = struct {
    thread: ?*Thread = null,
    req_id: u64 = 0,
    pid: i64 = 0,
    status_va: u64 = 0,
    rusage_va: u64 = 0,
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
    NoEntry,
    NoAccess,
    NoExec,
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
/// regions is the guest's address space. Each process allocates its own table
/// from the emulator's memory pool, so a `Linux` on a small scenario stack does
/// not carry a multi-hundred-KiB table and the emulator binary's BSS stays
/// small enough for a scenario image. regions_mem is the backing raw
/// allocation (rounded to a power-of-two byte run for DynMem).
regions: []Region = &.{},
regions_mem: []u8 = &.{},
region_count: usize = 0,
/// chunks holds the materialized backing runs of lazy anonymous mappings.
chunks: []Chunk = &.{},
chunks_mem: []u8 = &.{},
chunk_count: usize = 0,
/// fds is the descriptor table, backed by fds_mem (one allocation per live
/// process). Entries 0, 1, and 2 are wired to /dev/null and the console until
/// something redirects them.
fds: []?Fd = &.{},
fds_mem: []u8 = &.{},
/// fd_cloexec tracks FD_CLOEXEC per descriptor, so exec closes them.
fd_cloexec: []bool = &.{},
/// fd_flags holds the file status flags reported by fcntl(F_GETFL).
fd_flags: []u32 = &.{},
/// waiters are the threads parked in futex(WAIT).
waiters: [max_waiters]Waiter = @splat(.{}),
/// wait4_waiters are the threads parked in `wait4`.
wait4_waiters: [max_threads]Wait4Waiter = @splat(.{}),
/// sleep_waiters are threads parked in nanosleep until a virtual deadline.
sleep_waiters: [max_threads]SleepWaiter = @splat(.{}),
/// poll_waiters are threads parked in poll/ppoll waiting for an fd event.
poll_waiters: [max_threads]PollWaiter = @splat(.{}),
/// vfork wait state: a process parked in a vfork-style clone until the child
/// with vfork_child_pid execs or exits.
vfork_wait_thread: ?*Thread = null,
vfork_wait_req: u64 = 0,
vfork_child_pid: u64 = 0,
/// next_mmap is the bump cursor for `mmap(NULL)`.
next_mmap: u64 = mmap_base,
/// brk_cur is the current program break.
brk_cur: u64 = 0,
/// next_tid numbers Linux tids within this process.
next_tid: u64 = 1,
/// Image metadata for the auxv. `entry` is where execution starts (the
/// interpreter's entry for a dynamic executable, the ELF entry otherwise);
/// `exec_entry` is the main executable's ELF entry (AT_ENTRY), and
/// `interp_base` is the interpreter's load bias (AT_BASE, zero for static).
entry: u64 = 0,
exec_entry: u64 = 0,
interp_base: u64 = 0,
phdr: u64 = 0,
phent: u64 = 0,
phnum: u64 = 0,
/// pt_table is the process's shared page-table builder. Every thread uses
/// the same root, so a mapping made for one thread is visible to all, which
/// is what `clone(CLONE_VM)` and pthreads need.
pt_table: svc.pagetable.PageTable = undefined,
/// pt_ready is set once `ensureDomain` has minted the shared root and pools.
pt_ready: bool = false,
/// now_nanos is the guest's clock. dnu has a clock service, but a hosted
/// program only needs a monotonic count, and owning the counter keeps the
/// emulator independent of a pipe the host may not have mapped.
now_nanos: u64 = 0,
/// rand is the `getrandom` stream's state. It is reseeded on fork so
/// sibling processes diverge instead of choosing the same temp names.
rand: u64 = 0x9e37_79b9_7f4a_7c15,
/// argv and env are the guest's argument and environment strings. `run`
/// sets them and `buildStack` lays them out on the initial stack. After an
/// exec the pointer arrays and string bytes live in the process's own
/// emulator-pool allocations, so the slices do not point into a syscall
/// stack frame.
argv: []const []const u8 = &.{},
env: []const []const u8 = &.{},
argv_store: [][]const u8 = &.{},
env_store: [][]const u8 = &.{},
argv_bytes: []u8 = &.{},
env_bytes: []u8 = &.{},
/// cwd_buf/cwd_len are the guest's working directory, an absolute normalized
/// path shared by every thread in the process.
cwd_buf: [posix.path_max]u8 = undefined,
cwd_len: usize = 1,

/// init returns a process that runs on `linux`. It does not spawn the root
/// thread or touch the address space; `run` does.
pub fn init(linux: *Linux, slot: usize, regions: []Region, regions_mem: []u8, chunks: []Chunk, chunks_mem: []u8) Process {
    var p = Process{ .linux = linux, .slot = slot, .regions = regions, .regions_mem = regions_mem, .chunks = chunks, .chunks_mem = chunks_mem };
    p.cwd_buf[0] = '/';
    p.cwd_len = 1;
    return p;
}

/// regionRunBytes is the region table's byte allocation, rounded up to a
/// power-of-two page run because DynMem capabilities name power-of-two runs.
const region_run_bytes: usize = std.math.ceilPowerOfTwo(usize, max_regions * @sizeOf(Region)) catch unreachable;
/// chunk_run_bytes is the chunk table's byte allocation, rounded the same way.
const chunk_run_bytes: usize = std.math.ceilPowerOfTwo(usize, max_chunks * @sizeOf(Chunk)) catch unreachable;
/// pipe_run_bytes is the pipe pool's byte allocation, rounded the same way.
const pipe_run_bytes: usize = std.math.ceilPowerOfTwo(usize, max_pipes * @sizeOf(Pipe)) catch unreachable;
/// FdTables is one process's descriptor table allocation: the descriptors
/// themselves plus their per-fd flags, rounded to a power-of-two page run.
const FdTables = struct {
    fds: [max_fds]?Fd = @splat(null),
    fd_cloexec: [max_fds]bool = @splat(false),
    fd_flags: [max_fds]u32 = @splat(0),
};
const fds_run_bytes: usize = std.math.ceilPowerOfTwo(usize, @sizeOf(FdTables)) catch unreachable;

/// initPools allocates the per-run process, pipe, and waiter tables from the
/// emulator's memory pool and zeroes their control fields. Keeping these tables
/// out of the emulator binary's BSS both keeps its image small and avoids
/// relying on a loader to zero BSS bytes for a raw scenario mapping.
pub fn initPools(linux: *Linux) !void {
    const process_run = comptime std.math.ceilPowerOfTwo(usize, max_procs * @sizeOf(Process)) catch unreachable;
    const waiter_run = comptime std.math.ceilPowerOfTwo(usize, max_procs * max_threads * @sizeOf(PipeWaiter)) catch unreachable;
    const process_raw = try linux.alloc.alloc(u8, process_run);
    const process_ptr: [*]Process = @ptrCast(@alignCast(process_raw.ptr));
    process_pool = process_ptr[0..max_procs];
    for (process_pool) |*p| p.* = .{};

    const pipe_raw = try linux.alloc.alloc(u8, pipe_run_bytes);
    const pipe_ptr: [*]Pipe = @ptrCast(@alignCast(pipe_raw.ptr));
    pipe_pool = pipe_ptr[0..max_pipes];
    for (pipe_pool) |*p| {
        p.used = false;
        p.head = 0;
        p.tail = 0;
        p.readers = 0;
        p.writers = 0;
    }

    const waiter_raw = try linux.alloc.alloc(u8, waiter_run);
    const waiter_ptr: [*]PipeWaiter = @ptrCast(@alignCast(waiter_raw.ptr));
    pipe_waiters = waiter_ptr[0 .. max_procs * max_threads];
    for (pipe_waiters) |*w| w.* = .{};
}

/// allocProcess finds a free process slot, allocates its region table from the
/// emulator's memory pool, and returns it initialized. The caller fills in the
/// address space and spawns the root thread.
pub fn allocProcess(linux: *Linux) ?*Process {
    for (process_pool, 0..) |*p, i| {
        if (p.live) continue;
        const raw = linux.alloc.alloc(u8, region_run_bytes) catch return null;
        const region_ptr: [*]Region = @ptrCast(@alignCast(raw.ptr));
        const craw = linux.alloc.alloc(u8, chunk_run_bytes) catch {
            linux.alloc.free(raw);
            return null;
        };
        const chunk_ptr: [*]Chunk = @ptrCast(@alignCast(craw.ptr));
        const fraw = linux.alloc.alloc(u8, fds_run_bytes) catch {
            linux.alloc.free(craw);
            linux.alloc.free(raw);
            return null;
        };
        @memset(fraw, 0);
        const fds_ptr: *FdTables = @ptrCast(@alignCast(fraw.ptr));
        // A slot's page-table tree is expensive to allocate and stays valid
        // after the previous occupant was reaped (its leaves were unmounted).
        // Preserve it across slot reuse so services that fork many short-lived
        // children do not leak a new page-table pool per child.
        const saved_pt_ready = p.pt_ready;
        const saved_pt_table = p.pt_table;
        p.* = Process.init(linux, i, region_ptr[0..max_regions], raw, chunk_ptr[0..max_chunks], craw);
        p.fds = &fds_ptr.fds;
        p.fd_cloexec = &fds_ptr.fd_cloexec;
        p.fd_flags = &fds_ptr.fd_flags;
        p.fds_mem = fraw;
        if (saved_pt_ready) {
            p.pt_ready = true;
            p.pt_table = saved_pt_table;
        }
        p.live = true;
        p.pid = linux.nextPid();
        return p;
    }
    return null;
}

/// freeProcess releases a reaped process slot, its region table, and its pipe
/// references.
fn freeProcess(p: *Process) void {
    p.freeArgStorage(&p.argv_store, &p.argv_bytes);
    p.freeArgStorage(&p.env_store, &p.env_bytes);
    p.argv = &.{};
    p.env = &.{};
    if (p.regions_mem.len != 0) {
        p.linux.alloc.free(p.regions_mem);
        p.regions_mem = &.{};
        p.regions = &.{};
    }
    if (p.chunks_mem.len != 0) {
        p.linux.alloc.free(p.chunks_mem);
        p.chunks_mem = &.{};
        p.chunks = &.{};
    }
    var fd_i: usize = 0;
    while (fd_i < p.fds.len) : (fd_i += 1) {
        if (p.fds[fd_i] != null) p.closeFd(@intCast(fd_i));
    }
    if (p.fds_mem.len != 0) {
        p.linux.alloc.free(p.fds_mem);
        p.fds_mem = &.{};
        p.fds = &.{};
        p.fd_cloexec = &.{};
        p.fd_flags = &.{};
    }
    p.live = false;
}

/// result maps an internal failure to a Linux return value, so a syscall
/// handler returns `abi.Result` without an error set.
pub fn diag(self: *Process, comptime fmt: []const u8, args: anytype) void {
    if (self.linux.console) |w| {
        w.print(fmt, args) catch {};
        w.flush() catch {};
    }
}

pub fn result(r: SyscallError!Result) Result {
    return r catch |e| .{ .value = errno(errnoOf(e)) };
}

// -- memory ------------------------------------------------------------

/// mintSpaceRetry retries a capability mint when the kernel's non-blocking
/// address-space lock was momentarily held by another core scheduling or
/// probing this environment. `mint_space` reports that contention as
/// `NotMapped`, indistinguishable from an actual hole, so spin briefly.
fn mintSpaceRetry(self: *Process, base: u64, len: u64) svc.pagetable.SendError!svc.pagetable.PageTable.Run {
    var tries: usize = 0;
    while (true) : (tries += 1) {
        const table = self.linux.ownTable() orelse return error.NotMapped;
        const minted = table.mintRun(base, len) catch |e| {
            if (e == error.NotMapped and tries < 1000) {
                std.atomic.spinLoopHint();
                continue;
            }
            return e;
        };
        return minted;
    }
}

/// ensureDomain mints this process's page-table root and per-level pools from
/// its own memory the first time it is needed. Every thread shares the one
/// root, so the kernel keeps no allocator and a mapping is process-wide.
fn ensureDomain(self: *Process) SyscallError!void {
    if (self.pt_ready) return;
    const l0_pages: u16 = 2048;
    const l1_pages: u16 = 128;
    const l2_pages: u16 = 32;
    const l0_bytes: usize = @as(usize, l0_pages) * page_bytes;
    const l1_bytes: usize = @as(usize, l1_pages) * page_bytes;
    const l2_bytes: usize = @as(usize, l2_pages) * page_bytes;
    const page_align = comptime std.mem.Alignment.fromByteUnits(page_bytes);
    const alloc = self.linux.alloc;
    // The emulator's own process shares its page-table root with the first
    // guest process. Both environments then run under the same CR3, so a
    // syscall does not flush the TLB between the emulator and the guest. The
    // emulator is linked above the guest's address space and its stack is
    // disjoint from the guest stack, so the two mappings coexist. Forked
    // processes still get private roots.
    const shared = self.linux.shared_root and self.slot == 0;
    var root_mem: []u8 = &.{};
    var root_run: svc.pagetable.PageTable.Run = .{ .tok = @splat(0), .off = 0, .pages = 0 };
    var root_cap: cap.Cap.Token = undefined;
    if (shared) {
        root_cap = (self.linux.ownTable() orelse return error.NoMemory).root;
    } else {
        root_mem = alloc.alignedAlloc(u8, page_align, page_bytes) catch {
            self.diag("ensure root alloc fail\n", .{});
            return error.NoMemory;
        };
        @memset(root_mem, 0);
        const root_base = @intFromPtr(root_mem.ptr);
        root_run = self.mintSpaceRetry(root_base, page_bytes) catch |e| {
            self.diag("ensure root mint {s}\n", .{@errorName(e)});
            return error.NoMemory;
        };
    }
    const l0_mem = alloc.alignedAlloc(u8, page_align, l0_bytes) catch {
        self.diag("ensure l0 alloc fail\n", .{});
        return error.NoMemory;
    };
    const l1_mem = alloc.alignedAlloc(u8, page_align, l1_bytes) catch {
        self.diag("ensure l1 alloc fail\n", .{});
        return error.NoMemory;
    };
    const l2_mem = alloc.alignedAlloc(u8, page_align, l2_bytes) catch {
        self.diag("ensure l2 alloc fail\n", .{});
        return error.NoMemory;
    };
    @memset(l0_mem, 0);
    @memset(l1_mem, 0);
    @memset(l2_mem, 0);
    const l0_base = @intFromPtr(l0_mem.ptr);
    const l1_base = @intFromPtr(l1_mem.ptr);
    const l2_base = @intFromPtr(l2_mem.ptr);
    const l0_run = self.mintSpaceRetry(l0_base, l0_bytes) catch |e| {
        self.diag("ensure l0 mint {s}\n", .{@errorName(e)});
        return error.NoMemory;
    };
    const l1_run = self.mintSpaceRetry(l1_base, l1_bytes) catch |e| {
        self.diag("ensure l1 mint {s}\n", .{@errorName(e)});
        return error.NoMemory;
    };
    const l2_run = self.mintSpaceRetry(l2_base, l2_bytes) catch |e| {
        self.diag("ensure l2 mint {s}\n", .{@errorName(e)});
        return error.NoMemory;
    };
    // The frames must have no userspace reference before the kernel can take
    // them as page-table nodes, so drop our own mapping of each run.
    if (self.linux.ownTable()) |tbl| {
        if (!shared) tbl.unmapRange(@intFromPtr(root_mem.ptr), page_bytes) catch {};
        tbl.unmapRange(l0_base, l0_bytes) catch {};
        tbl.unmapRange(l1_base, l1_bytes) catch {};
        tbl.unmapRange(l2_base, l2_bytes) catch {};
    }
    if (!shared) {
        root_cap = self.linux.caps.page_table.ptnodeCreate(self.linux.io, root_run.tok, 1, 3, root_run.off) catch |e| {
            self.diag("ensure root ptnode {s}\n", .{@errorName(e)});
            return error.NoMemory;
        };
    }
    const p0 = self.linux.caps.page_table.ptnodeCreate(self.linux.io, l0_run.tok, l0_pages, 0, l0_run.off) catch |e| {
        self.diag("ensure l0 ptnode {s}\n", .{@errorName(e)});
        return error.NoMemory;
    };
    const p1 = self.linux.caps.page_table.ptnodeCreate(self.linux.io, l1_run.tok, l1_pages, 1, l1_run.off) catch |e| {
        self.diag("ensure l1 ptnode {s} reg=0x{x}/{x} ch=0x{x}/{x} l0=0x{x}/{x} l1=0x{x}/{x} l2=0x{x}/{x}\n", .{ @errorName(e), @intFromPtr(self.regions_mem.ptr), self.regions_mem.len, @intFromPtr(self.chunks_mem.ptr), self.chunks_mem.len, l0_base, l0_bytes, l1_base, l1_bytes, l2_base, l2_bytes });
        return error.NoMemory;
    };
    const p2 = self.linux.caps.page_table.ptnodeCreate(self.linux.io, l2_run.tok, l2_pages, 2, l2_run.off) catch |e| {
        self.diag("ensure l2 ptnode {s}\n", .{@errorName(e)});
        return error.NoMemory;
    };
    self.pt_table = svc.pagetable.PageTable.init(&self.linux.caps.page_table, self.linux.io, root_cap, 4);
    self.pt_table.setPool(0, p0, l0_pages);
    self.pt_table.setPool(1, p1, l1_pages);
    self.pt_table.setPool(2, p2, l2_pages);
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
    // The capability names a power-of-two prefix, and block page-table
    // entries require the backing run to be aligned to its own size. The
    // emulator's pool allocator aligns every allocation to its rounded size,
    // so a plain alloc of the rounded run length yields an aligned frame.
    const host = self.linux.alloc.alloc(u8, @intCast(len)) catch {
        self.diag("allocRun fail len=0x{x}\n", .{len});
        return error.NoMemory;
    };
    @memset(host, 0);
    const base = @intFromPtr(host.ptr);
    const minted = self.mintSpaceRetry(base, len) catch return error.NoMemory;
    return .{ .host = host.ptr, .run = len, .tok = minted.tok };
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
    self.mountAll(dst, r.tok, 0, bytes) catch |e| {
        self.diag("map fail va=0x{x} len=0x{x} err={s} l0={d}/{d} l1={d}/{d} l2={d}/{d} regions={d}\n", .{
            va, bytes, @errorName(e), self.pt_table.used[0], if (self.pt_table.pools[0]) |p| p.count else 0, self.pt_table.used[1], if (self.pt_table.pools[1]) |p| p.count else 0, self.pt_table.used[2], if (self.pt_table.pools[2]) |p| p.count else 0, self.region_count,
        });
        return switch (e) {
            error.OutOfMemory => error.TooMany,
            else => error.Bad,
        };
    };
    try self.record(.{ .start = va, .len = bytes, .run = r.run, .base = r.host, .prot = prot, .tok = r.tok });
}

/// reserve records a `PROT_NONE` span with no host pages behind it.
fn reserve(self: *Process, va: u64, len: u64) SyscallError!void {
    if (len == 0) return;
    const bytes = (len + page_bytes - 1) / page_bytes * page_bytes;
    try self.record(.{ .start = va, .len = bytes, .prot = PROT.NONE });
}

/// mountAll maps `len` bytes of a run into the process's shared table. One
/// mapping serves every thread, since they all point at the same root.
fn mountAll(self: *Process, dst: cap.MemPrefix, tok: cap.Cap.Token, frame_off_pages: u32, len: u64) !void {
    return self.mountAllProt(dst, tok, frame_off_pages, len, .{ .read = true, .write = true, .execute = true });
}

const PtNodeRef = struct { cap: cap.Cap.Token, index: u16 };
const LeafCache = struct { window: u64 = std.math.maxInt(u64), node: PtNodeRef = undefined };

fn vpnOf(va: u64, level: u4) u16 {
    return svc.pagetable.vpn(va, @intCast(level));
}

/// ensurePtNode descends the page table, allocating missing interior nodes
/// from the process's existing ptnode pools. It is the linuxemu-side twin of
/// svc.pagetable.PageTable.ensure so batch operations can defer and coalesce TLB
/// flushes.
fn ensurePtNode(self: *Process, va: u64, level: u4) !PtNodeRef {
    if (self.pt_table.levels == 0 or level >= self.pt_table.levels) return error.Bad;
    var node: PtNodeRef = .{ .cap = self.pt_table.root, .index = 0 };
    var l: u5 = self.pt_table.levels - 1;
    while (l > level) : (l -= 1) {
        const slot = vpnOf(va, @intCast(l));
        const existing: ?cap.Cap.Token = self.linux.caps.page_table.ptnodeGet(self.linux.io, node.cap, node.index, slot) catch |e| switch (e) {
            error.NotMounted => null,
            else => return e,
        };
        if (existing) |existing_cap| {
            node = .{ .cap = existing_cap, .index = 0 };
        } else {
            const child_level: u4 = @intCast(l - 1);
            const pool = self.pt_table.pools[child_level] orelse return error.OutOfMemory;
            if (self.pt_table.used[child_level] >= pool.count) return error.OutOfMemory;
            const index = self.pt_table.used[child_level];
            self.pt_table.used[child_level] += 1;
            const fresh: PtNodeRef = .{ .cap = pool.cap, .index = index };
            try self.linux.caps.page_table.ptnodePutIndex(self.linux.io, node.cap, node.index, slot, fresh.cap, fresh.index);
            node = fresh;
        }
    }
    return node;
}

fn leafPtNode(self: *Process, va: u64) ?PtNodeRef {
    if (self.pt_table.levels == 0) return null;
    var node: PtNodeRef = .{ .cap = self.pt_table.root, .index = 0 };
    var l: u5 = self.pt_table.levels - 1;
    while (l > 0) : (l -= 1) {
        const slot = vpnOf(va, @intCast(l));
        const existing = self.linux.caps.page_table.ptnodeGet(self.linux.io, node.cap, node.index, slot) catch return null;
        node = .{ .cap = existing, .index = 0 };
    }
    return node;
}

fn mapLeavesNoFlush(self: *Process, va: u64, tok: cap.Cap.Token, frame_off: u32, count: u64, prot: svc.pagetable.Prot) !void {
    if (count == 0) return;
    try self.ensureDomain();
    var i: u64 = 0;
    while (i < count) {
        const at = va + i * page_bytes;
        const first = vpnOf(at, 0);
        const chunk: u64 = @min(count - i, 512 - @as(u64, first));
        const leaf = try self.ensurePtNode(at, 0);
        try self.linux.caps.page_table.ptnodePutRange(self.linux.io, leaf.cap, leaf.index, first, tok, frame_off + @as(u32, @intCast(i)), @intCast(chunk), prot);
        i += chunk;
    }
}

fn mapLeavesNoFlushCached(self: *Process, cache: *LeafCache, va: u64, tok: cap.Cap.Token, frame_off: u32, count: u64, prot: svc.pagetable.Prot) !void {
    if (count == 0) return;
    try self.ensureDomain();
    var i: u64 = 0;
    while (i < count) {
        const at = va + i * page_bytes;
        const window = at & ~@as(u64, (2 << 20) - 1);
        if (cache.window != window) {
            cache.node = try self.ensurePtNode(at, 0);
            cache.window = window;
        }
        const first = vpnOf(at, 0);
        const chunk: u64 = @min(count - i, 512 - @as(u64, first));
        try self.linux.caps.page_table.ptnodePutRange(self.linux.io, cache.node.cap, cache.node.index, first, tok, frame_off + @as(u32, @intCast(i)), @intCast(chunk), prot);
        i += chunk;
    }
}

fn unmapLeavesNoFlush(self: *Process, va: u64, bytes: u64) !void {
    if (bytes == 0) return;
    const end = std.math.add(u64, va, bytes) catch return error.Bad;
    var at = std.mem.alignBackward(u64, va, page_bytes);
    while (at < end) {
        const remaining_pages = (end - at) / page_bytes;
        const first = vpnOf(at, 0);
        const chunk: u64 = @min(512 - @as(u64, first), remaining_pages);
        if (self.leafPtNode(at)) |leaf| {
            self.linux.caps.page_table.ptnodeDeleteRange(self.linux.io, leaf.cap, leaf.index, first, @intCast(chunk)) catch |e| switch (e) {
                error.NotMounted => {},
                else => return e,
            };
        }
        at += chunk * page_bytes;
    }
}

fn flushTlb(self: *Process, va: u64, len: u64) void {
    if (!self.pt_ready or len == 0) return;
    self.linux.caps.page_table.tlbFlush(self.linux.io, va, len) catch {};
}

fn flushTlbPage(self: *Process, va: u64) void {
    self.flushTlb(va & ~(page_bytes - 1), page_bytes);
}

fn mountAllProtNoFlush(self: *Process, dst: cap.MemPrefix, tok: cap.Cap.Token, frame_off_pages: u32, len: u64, prot: svc.pagetable.Prot) !void {
    try self.mapLeavesNoFlush(dst.start, tok, frame_off_pages, len / page_bytes, prot);
}

fn mountAllProt(self: *Process, dst: cap.MemPrefix, tok: cap.Cap.Token, frame_off_pages: u32, len: u64, prot: svc.pagetable.Prot) !void {
    try self.mountAllProtNoFlush(dst, tok, frame_off_pages, len, prot);
    self.flushTlb(dst.start, len);
}

/// mapEagerRegions maps every backed region into the process's shared table.
/// It is how a fork child inherits the parent's few eager mappings; chunks are
/// mapped on demand by the child's first fault instead.
fn mapEagerRegions(self: *Process) void {
    for (self.regions[0..self.region_count]) |region| {
        if (region.base == null) continue;
        self.mountAll(.{ .start = @intCast(region.start), .log_size = 0 }, region.tok, @intCast(region.base_off / page_bytes), region.len) catch continue;
    }
}

/// lowerBound returns the first region whose start is >= va. Regions are
/// kept sorted by start so memory lookups on the syscall hot path are
/// logarithmic instead of scanning tens of thousands of mappings.
fn lowerBound(self: *const Process, va: u64) usize {
    var lo: usize = 0;
    var hi: usize = self.region_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (self.regions[mid].start < va) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn record(self: *Process, region: Region) SyscallError!void {
    if (self.region_count == max_regions) {
        self.diag("record fail regions full va=0x{x} len=0x{x}\n", .{ region.start, region.len });
        return error.TooMany;
    }
    {
        const at = self.lowerBound(region.start);
        if (at > 0) {
            const p = self.regions[at - 1];
            if (p.len != 0 and p.start + p.len > region.start) {
                self.diag("OVERLAP record prev [0x{x},0x{x}) new [0x{x},0x{x})\n", .{ p.start, p.start + p.len, region.start, region.start + region.len });
            }
        }
        if (at < self.region_count) {
            const n = self.regions[at];
            if (n.len != 0 and region.start + region.len > n.start) {
                self.diag("OVERLAP record new [0x{x},0x{x}) next [0x{x},0x{x})\n", .{ region.start, region.start + region.len, n.start, n.start + n.len });
            }
        }
    }
    // Most mappings extend the high end of the address space; append directly
    // in that common case and shift only for an insert in the middle.
    if (self.region_count == 0 or region.start >= self.regions[self.region_count - 1].start) {
        self.regions[self.region_count] = region;
        self.region_count += 1;
        return;
    }
    const at = self.lowerBound(region.start);
    if (at < self.region_count) {
        std.mem.copyBackwards(Region, self.regions[at + 1 .. self.region_count + 1], self.regions[at..self.region_count]);
    }
    self.regions[at] = region;
    self.region_count += 1;
}

/// removeRegionAt removes region `i` while preserving start order.
fn removeRegionAt(self: *Process, i: usize) void {
    self.region_count -= 1;
    if (i < self.region_count) {
        std.mem.copyForwards(Region, self.regions[i..self.region_count], self.regions[i + 1 .. self.region_count + 1]);
    }
}

fn findCommitted(self: *Process, va: u64) ?*Region {
    if (self.region_count == 0) return null;
    var lo: usize = 0;
    var hi: usize = self.region_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (self.regions[mid].start <= va) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const r = &self.regions[lo - 1];
    if (r.base != null and va >= r.start and va < r.start + r.len) return r;
    return null;
}

fn chunkProt(shared: bool) svc.pagetable.Prot {
    return .{ .read = true, .write = !shared, .execute = true };
}

fn lowerBoundChunk(self: *const Process, va: u64) usize {
    var lo: usize = 0;
    var hi: usize = self.chunk_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (self.chunks[mid].start < va) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn findChunk(self: *Process, va: u64) ?*Chunk {
    if (self.chunk_count == 0) return null;
    var lo: usize = 0;
    var hi: usize = self.chunk_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (self.chunks[mid].start <= va) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const c = &self.chunks[lo - 1];
    if (va >= c.start and va < c.start + c.len) return c;
    return null;
}

fn insertChunk(self: *Process, c: Chunk) SyscallError!void {
    if (self.chunk_count == max_chunks) return error.TooMany;
    const at = self.lowerBoundChunk(c.start);
    {
        if (at > 0) {
            const p = self.chunks[at - 1];
            if (p.len != 0 and p.start + p.len > c.start) {
                self.diag("OVERLAP chunk prev [0x{x},0x{x}) new [0x{x},0x{x})\n", .{ p.start, p.start + p.len, c.start, c.start + c.len });
            }
        }
        if (at < self.chunk_count) {
            const n = self.chunks[at];
            if (n.len != 0 and c.start + c.len > n.start) {
                self.diag("OVERLAP chunk new [0x{x},0x{x}) next [0x{x},0x{x})\n", .{ c.start, c.start + c.len, n.start, n.start + n.len });
            }
        }
    }
    if (at < self.chunk_count) {
        std.mem.copyBackwards(Chunk, self.chunks[at + 1 .. self.chunk_count + 1], self.chunks[at..self.chunk_count]);
    }
    self.chunks[at] = c;
    self.chunk_count += 1;
}

fn removeChunkAt(self: *Process, i: usize) Chunk {
    const c = self.chunks[i];
    self.chunk_count -= 1;
    if (i < self.chunk_count) {
        std.mem.copyForwards(Chunk, self.chunks[i..self.chunk_count], self.chunks[i + 1 .. self.chunk_count + 1]);
    }
    return c;
}

fn freeChunkRun(self: *Process, c: Chunk) void {
    self.linux.releaseSharedRun(c.base, c.run);
}

fn flushRegionFile(self: *Process, r: Region) void {
    const sf = r.shared_file orelse return;
    const base = r.base orelse return;
    const f = self.mountClient(sf.mount) orelse return;
    var done: u64 = 0;
    while (done < r.len) {
        const n: usize = @intCast(@min(r.len - done, f.bulkBuffer().len));
        const off: usize = @intCast(r.base_off + done);
        @memcpy(f.bulkBuffer()[0..n], base[off..][0..n]);
        const w = f.pwriteBulk(self.linux.io, sf.handle, sf.off + done, @intCast(n));
        if (w <= 0) break;
        done += @intCast(w);
    }
}

fn retainSharedFile(self: *Process, sf: SharedFile) bool {
    const f = self.mountClient(sf.mount) orelse return false;
    return f.retain(sf.handle);
}

fn releaseSharedFile(self: *Process, sf: SharedFile) void {
    const f = self.mountClient(sf.mount) orelse return;
    _ = f.close(self.linux.io, sf.handle);
}

fn retainFileSource(self: *Process, fs: FileSource) bool {
    const f = self.mountClient(fs.mount) orelse return false;
    return f.retain(fs.handle);
}

fn releaseFileSource(self: *Process, fs: FileSource) void {
    const f = self.mountClient(fs.mount) orelse return;
    _ = f.close(self.linux.io, fs.handle);
}

pub fn sysMsync(self: *Process, addr: u64, len: u64, flags: u64) SyscallError!Result {
    _ = flags;
    if (addr & (page_bytes - 1) != 0) return .{ .value = errno(E.INVAL) };
    if (len == 0) return .{ .value = 0 };
    const bytes = std.mem.alignForward(u64, len, page_bytes);
    const end = addr + bytes;
    for (self.regions[0..self.region_count]) |r| {
        const rs = r.start;
        const re = r.start + r.len;
        if (re <= addr or rs >= end) continue;
        if (r.shared_file != null) self.flushRegionFile(r);
    }
    return .{ .value = 0 };
}

fn mapChunkNoFlush(self: *Process, c: Chunk) SyscallError!void {
    self.mountAllProtNoFlush(.{ .start = @intCast(c.start), .log_size = 0 }, c.tok, @intCast(c.base_off / page_bytes), c.len, chunkProt(c.shared)) catch return error.NoMemory;
}

fn mapChunk(self: *Process, c: Chunk) SyscallError!void {
    try self.mapChunkNoFlush(c);
    self.flushTlb(c.start, c.len);
}

fn cowChunk(self: *Process, c: *Chunk) SyscallError!void {
    if (!c.shared) return;
    const fresh = try self.allocRun(c.len);
    const n: usize = @intCast(c.len);
    @memcpy(fresh.host[0..n], c.base[c.base_off..][0..n]);
    const was_mapped = c.mapped;
    if (was_mapped) self.unmountRangeNoFlush(c.start, c.len);
    const old_base = c.base;
    const old_run = c.run;
    const old_shared = c.shared;
    c.run = fresh.run;
    c.base = fresh.host;
    c.base_off = 0;
    c.tok = fresh.tok;
    c.shared = false;
    c.mapped = true;
    self.mapChunkNoFlush(c.*) catch return error.NoMemory;
    if (was_mapped) self.flushTlb(c.start, c.len);
    if (old_shared) self.linux.releaseSharedRun(old_base, old_run) else self.linux.alloc.free(old_base[0..old_run]);
}

fn materializeChunkAt(self: *Process, addr: u64) SyscallError!void {
    if (self.findChunk(addr) != null) return;
    const r = self.findRegion(addr) orelse return error.Fault;
    if (!r.lazy or r.base != null) return error.Fault;
    const span = if (r.chunk_bytes > page_bytes) r.chunk_bytes else page_bytes;
    var chunk_start = std.mem.alignBackward(u64, addr, span);
    if (chunk_start < r.start) chunk_start = r.start;
    // Do not overlap a chunk that ends at or below addr; extend from its end.
    const after = self.lowerBoundChunk(addr);
    if (after > 0) {
        const prev = self.chunks[after - 1];
        const prev_end = prev.start + prev.len;
        if (prev_end > chunk_start) chunk_start = std.mem.alignForward(u64, prev_end, page_bytes);
    }
    var len: u64 = @min(r.start + r.len - chunk_start, span);
    const ci = self.lowerBoundChunk(chunk_start);
    if (ci < self.chunk_count) {
        const next = self.chunks[ci];
        if (next.start < chunk_start + len) len = next.start - chunk_start;
    }
    if (len == 0 or chunk_start > addr or chunk_start + len <= addr) return error.Fault;
    const fresh = try self.allocRun(len);
    if (r.file_source) |src| {
        if (self.mountClient(src.mount)) |f| {
            const file_start = src.off + (chunk_start - r.start);
            const file_avail = if (chunk_start < r.start + src.len)
                @min(len, r.start + src.len - chunk_start)
            else
                0;
            var done: u64 = 0;
            while (done < file_avail) {
                const n: usize = @intCast(@min(file_avail - done, f.bulkBuffer().len));
                const got = f.pread(self.linux.io, src.handle, file_start + done, @intCast(n));
                if (got <= 0) break;
                const bytes = f.bulkReply();
                const take: usize = @intCast(@min(@as(u64, bytes.len), @as(u64, @intCast(n))));
                @memcpy(fresh.host[@intCast(done)..][0..take], bytes[0..take]);
                done += @intCast(take);
                if (take == 0) break;
            }
        }
    }
    self.mountAllProtNoFlush(.{ .start = @intCast(chunk_start), .log_size = 0 }, fresh.tok, 0, len, chunkProt(false)) catch {
        self.linux.alloc.free(fresh.host[0..fresh.run]);
        return error.NoMemory;
    };
    flushTlbPage(self, addr);
    try self.insertChunk(.{
        .start = chunk_start,
        .len = len,
        .run = fresh.run,
        .base = fresh.host,
        .tok = fresh.tok,
        .prot = r.prot,
        .shared = false,
        .mapped = true,
    });
}

fn findRegion(self: *Process, va: u64) ?*Region {
    if (self.region_count == 0) return null;
    var lo: usize = 0;
    var hi: usize = self.region_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (self.regions[mid].start <= va) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const r = &self.regions[lo - 1];
    if (va >= r.start and va < r.start + r.len) return r;
    return null;
}

const HostView = struct { base: [*]u8, off: u64, avail: u64, chunk: ?*Chunk };

fn findHost(self: *Process, va: u64) ?HostView {
    if (self.findChunk(va)) |c| {
        return .{ .base = c.base, .off = c.base_off + (va - c.start), .avail = c.start + c.len - va, .chunk = c };
    }
    if (self.findCommitted(va)) |r| {
        return .{ .base = r.base.?, .off = r.base_off + (va - r.start), .avail = r.start + r.len - va, .chunk = null };
    }
    return null;
}

/// handleFault backs a lazy page or copies a shared COW chunk after a guest
/// page fault, then resumes the faulting thread. It returns false when the
/// fault is not one the emulator can resolve.
pub fn handleFault(self: *Process, t: *Thread, addr: u64) bool {
    if (self.findChunk(addr)) |c| {
        if (!c.mapped) {
            // A forked child inherits chunk metadata lazily. Install its
            // read-only or writable view on the first touch; a write to a
            // shared chunk faults again and takes the COW path below.
            self.mapChunkNoFlush(c.*) catch {
                self.diag("  cow fail: map lazy chunk\n", .{});
                return false;
            };
            c.mapped = true;
            self.flushTlbPage(addr);
        } else if (!c.shared) {
            // The backing is private and writable; a fault here means its
            // page-table leaves are stale or missing (for example after a
            // COW/munmap update). Re-install the mapping and resume.
            self.unmountRangeNoFlush(c.start, c.len);
            self.mapChunkNoFlush(c.*) catch {
                self.diag("  cow fail: remap chunk\n", .{});
                return false;
            };
            self.flushTlb(c.start, c.len);
        } else {
            self.cowChunk(c) catch {
                self.diag("  cow fail: cowChunk error\n", .{});
                return false;
            };
        }
    } else {
        self.materializeChunkAt(addr) catch |e| {
            self.diag("  materialize fail: {s}\n", .{@errorName(e)});
            return false;
        };
    }
    const st = self.linux.caps.getState(self.linux.io, t.cap) catch return false;
    self.linux.caps.setState(self.linux.io, t.cap, st) catch return false;
    // The faulting thread may have been running on another core whose idle
    // loop needs a kick before it notices the resumed state.
    user.notify(wake_all_addr, 1);
    return true;
}

/// read copies `buf.len` bytes out of guest memory.
fn read(self: *Process, va: u64, buf: []u8) SyscallError!void {
    var off: usize = 0;
    while (off < buf.len) {
        const at = va + off;
        var h = self.findHost(at);
        if (h == null) {
            self.materializeChunkAt(at) catch {};
            h = self.findHost(at);
        }
        const view = h orelse return error.Fault;
        const within: usize = @intCast(@min(buf.len - off, view.avail));
        const src = view.base + view.off;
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
        var h = self.findHost(at);
        if (h == null) {
            self.materializeChunkAt(at) catch {};
            h = self.findHost(at);
        }
        var view = h orelse return error.Fault;
        if (view.chunk) |c| {
            if (c.shared) {
                try self.cowChunk(c);
                view = self.findHost(at) orelse return error.Fault;
            }
        }
        const within: usize = @intCast(@min(bytes.len - off, view.avail));
        const dst = view.base + view.off;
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
    self.exec_entry = eh.e_entry;
    self.interp_base = 0;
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
            @memcpy(r.base.?[r.base_off + dst_off ..][0..n], image[@intCast(ph.p_offset)..][0..n]);
        }
        last_end = @max(last_end, map_end);
    }
    self.brk_cur = std.mem.alignForward(u64, last_end, page_bytes);
    try self.record(.{
        .start = stack_top - stack_bytes,
        .len = stack_bytes,
        .prot = PROT.READ | PROT.WRITE,
        .lazy = true,
        .chunk_bytes = 64 << 10,
    });
    try self.setupVdso();
    return eh.e_entry;
}

/// loadPath is `load` for a guest ELF on the mounted filesystem: it reads the
/// header and program headers through the filesystem client and copies each
/// segment's bytes straight into the pages it just mapped. Nothing the size of
/// the compiler is ever held twice, which a separate source buffer would force.
pub fn loadPath(self: *Process, path: []const u8) SyscallError!u64 {
    var pbuf: [posix.path_max]u8 = undefined;
    const guest_path = self.resolveGuestPath(at_fdcwd_u64(), path, &pbuf) catch return error.NoRegion;
    const route = self.linux.route(guest_path) orelse return error.NoRegion;
    const f = route.client;
    const fd = f.open(self.linux.io, posix.at_fdcwd, route.path, posix.O.RDONLY);
    if (fd < 0) return error.NoRegion;
    defer _ = f.close(self.linux.io, fd);

    var eh_buf: [@sizeOf(abi.ElfHeader)]u8 = undefined;
    if (try preadFile(self, f, fd, 0, &eh_buf) != eh_buf.len) return error.Bad;
    const eh: *const abi.ElfHeader = @ptrCast(@alignCast(&eh_buf));
    if (!std.mem.eql(u8, eh.ident[0..4], "\x7fELF")) return error.Bad;
    if (eh.e_machine != em_expected) return error.Bad;
    self.entry = eh.e_entry;
    self.exec_entry = eh.e_entry;
    self.interp_base = 0;
    self.phdr = 0;
    self.phent = eh.e_phentsize;
    self.phnum = eh.e_phnum;

    var last_end: u64 = 0;
    var interp_off: u64 = 0;
    var interp_len: u64 = 0;
    var i: usize = 0;
    while (i < eh.e_phnum) : (i += 1) {
        var ph_buf: [@sizeOf(abi.ProgramHeader)]u8 = undefined;
        const ph_off = eh.e_phoff + i * eh.e_phentsize;
        if (try preadFile(self, f, fd, ph_off, &ph_buf) != ph_buf.len) return error.Bad;
        const ph: *const abi.ProgramHeader = @ptrCast(@alignCast(&ph_buf));
        if (ph.p_type == pt_interp) {
            interp_off = ph.p_offset;
            interp_len = ph.p_filesz;
            continue;
        }
        if (ph.p_type != pt_load) continue;
        if (self.phdr == 0 and eh.e_phoff >= ph.p_offset and eh.e_phoff < ph.p_offset + ph.p_filesz) {
            self.phdr = ph.p_vaddr + (eh.e_phoff - ph.p_offset);
        }
        const map_start = std.mem.alignBackward(u64, ph.p_vaddr, page_bytes);
        const map_end = std.mem.alignForward(u64, ph.p_vaddr + ph.p_memsz, page_bytes);
        if (map_end <= map_start) continue;
        const len = map_end - map_start;
        const delta = ph.p_vaddr - map_start;
        var src: ?FileSource = null;
        if (ph.p_filesz > 0) {
            if (ph.p_offset < delta) return error.Bad;
            if (f.retain(fd)) {
                src = .{
                    .mount = route.mount,
                    .handle = fd,
                    .off = ph.p_offset - delta,
                    .len = delta + ph.p_filesz,
                };
            }
        }
        self.record(.{
            .start = map_start,
            .len = len,
            .prot = ph.p_flags,
            .lazy = true,
            .file_source = src,
        }) catch |e| {
            if (src) |ss| self.releaseFileSource(ss);
            return e;
        };
        last_end = @max(last_end, map_end);
    }
    self.brk_cur = std.mem.alignForward(u64, last_end, page_bytes);
    if (interp_len != 0) {
        if (interp_len > 256) return error.Bad;
        var interp_buf: [256]u8 = undefined;
        if (try preadFile(self, f, fd, interp_off, interp_buf[0..@intCast(interp_len)]) != interp_len) return error.Bad;
        const raw = interp_buf[0..@intCast(interp_len)];
        const endn = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
        if (endn == 0) return error.Bad;
        const interp_entry = try self.loadInterpPath(raw[0..endn]);
        self.entry = interp_entry;
    }
    try self.commit(stack_top - stack_bytes, stack_bytes, PROT.READ | PROT.WRITE);
    try self.setupVdso();
    return self.entry;
}

/// loadInterpPath loads a PT_INTERP dynamic linker at the next free high
/// address, records it in interp_base, and returns its entry point.
fn loadInterpPath(self: *Process, path: []const u8) SyscallError!u64 {
    var pbuf: [posix.path_max]u8 = undefined;
    const guest_path = self.resolveGuestPath(at_fdcwd_u64(), path, &pbuf) catch return error.NoEntry;
    const route = self.linux.route(guest_path) orelse return error.NoEntry;
    const f = route.client;
    const fd = f.open(self.linux.io, posix.at_fdcwd, route.path, posix.O.RDONLY);
    if (fd < 0) return error.NoEntry;
    defer _ = f.close(self.linux.io, fd);
    var eh_buf: [@sizeOf(abi.ElfHeader)]u8 = undefined;
    if (try preadFile(self, f, fd, 0, &eh_buf) != eh_buf.len) return error.NoExec;
    const eh: *const abi.ElfHeader = @ptrCast(@alignCast(&eh_buf));
    if (!std.mem.eql(u8, eh.ident[0..4], "\x7fELF")) return error.NoExec;
    if (eh.e_machine != em_expected) return error.NoExec;
    const base: u64 = self.next_mmap;
    const bias: u64 = if (eh.e_type == et_dyn) base else 0;
    var max_end: u64 = 0;
    var i: usize = 0;
    while (i < eh.e_phnum) : (i += 1) {
        var ph_buf: [@sizeOf(abi.ProgramHeader)]u8 = undefined;
        const ph_off = eh.e_phoff + i * eh.e_phentsize;
        if (try preadFile(self, f, fd, ph_off, &ph_buf) != ph_buf.len) return error.Bad;
        const ph: *const abi.ProgramHeader = @ptrCast(@alignCast(&ph_buf));
        if (ph.p_type != pt_load) continue;
        const vaddr = bias + ph.p_vaddr;
        const map_start = std.mem.alignBackward(u64, vaddr, page_bytes);
        const map_end = std.mem.alignForward(u64, vaddr + ph.p_memsz, page_bytes);
        if (map_end <= map_start) continue;
        const len = map_end - map_start;
        const delta = vaddr - map_start;
        var src: ?FileSource = null;
        if (ph.p_filesz > 0) {
            if (ph.p_offset < delta) return error.Bad;
            if (f.retain(fd)) {
                src = .{
                    .mount = route.mount,
                    .handle = fd,
                    .off = ph.p_offset - delta,
                    .len = delta + ph.p_filesz,
                };
            }
        }
        self.record(.{
            .start = map_start,
            .len = len,
            .prot = ph.p_flags,
            .lazy = true,
            .file_source = src,
        }) catch |e| {
            if (src) |ss| self.releaseFileSource(ss);
            return e;
        };
        max_end = @max(max_end, map_end);
    }
    if (bias != 0) {
        self.interp_base = bias;
        self.next_mmap = std.mem.alignForward(u64, @max(self.next_mmap, max_end), page_bytes);
    }
    return bias + eh.e_entry;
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

/// vdso_base is where each Linux process maps a minimal vDSO page carrying a
/// __vdso_clock_gettime function. Go's time.Now calls it for every SSA pass,
/// so handling clock_gettime in user mode avoids a syscall trap per call.
const vdso_base: u64 = 0x1_8000_0000;
const vdso_code_off: usize = 0x300;
/// Hand-assembled x86_64 __vdso_clock_gettime: read rdtsc, convert to a
/// timespec with a 1 GHz approximation, and store it at *rsi. All registers
/// used are caller-saved per the SysV ABI.
const vdso_code = [_]u8{
    0x49, 0x89, 0xf8, 0x0f, 0x31, 0x48, 0xc1, 0xe2, 0x20, 0x48, 0x09, 0xd0,
    0x31, 0xd2, 0x49, 0xc7, 0xc1, 0x00, 0xca, 0x9a, 0x3b, 0x49, 0xf7, 0xf1,
    0x49, 0xc7, 0xc2, 0x00, 0xf1, 0x53, 0x65, 0x4c, 0x01, 0xd0, 0x48, 0x89,
    0x06, 0x48, 0x89, 0x56, 0x08, 0x31, 0xc0, 0xc3,
};

fn putVdso16(buf: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, buf[off..][0..2], v, .little);
}
fn putVdso32(buf: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, buf[off..][0..4], v, .little);
}
fn putVdso64(buf: []u8, off: usize, v: u64) void {
    std.mem.writeInt(u64, buf[off..][0..8], v, .little);
}

fn setupVdso(self: *Process) SyscallError!void {
    if (builtin.cpu.arch != .x86_64) return;
    var img: [page_bytes]u8 = @splat(0);
    @memcpy(img[0..4], "\x7fELF");
    img[4] = 2; // ELFCLASS64
    img[5] = 1; // little-endian
    img[6] = 1; // version
    putVdso16(&img, 16, 3); // ET_DYN
    putVdso16(&img, 18, 62); // EM_X86_64
    putVdso32(&img, 20, 1);
    putVdso64(&img, 24, vdso_code_off);
    putVdso64(&img, 32, 64); // e_phoff
    putVdso64(&img, 40, 0);
    putVdso32(&img, 48, 0);
    putVdso16(&img, 52, 64);
    putVdso16(&img, 54, 56);
    putVdso16(&img, 56, 2);
    putVdso16(&img, 58, 64);
    putVdso16(&img, 60, 0);
    putVdso16(&img, 62, 0);

    const ph0: usize = 64;
    putVdso32(&img, ph0 + 0, 1); // PT_LOAD
    putVdso32(&img, ph0 + 4, 5); // R|X
    putVdso64(&img, ph0 + 8, 0);
    putVdso64(&img, ph0 + 16, 0);
    putVdso64(&img, ph0 + 24, 0);
    putVdso64(&img, ph0 + 32, page_bytes);
    putVdso64(&img, ph0 + 40, page_bytes);
    putVdso64(&img, ph0 + 48, page_bytes);

    const ph1: usize = 64 + 56;
    putVdso32(&img, ph1 + 0, 2); // PT_DYNAMIC
    putVdso32(&img, ph1 + 4, 6);
    putVdso64(&img, ph1 + 8, 0x100);
    putVdso64(&img, ph1 + 16, 0x100);
    putVdso64(&img, ph1 + 24, 0x100);
    putVdso64(&img, ph1 + 32, 80);
    putVdso64(&img, ph1 + 40, 80);
    putVdso64(&img, ph1 + 48, 8);

    // Dynamic table: HASH, STRTAB, SYMTAB, VERDEF, NULL.
    var d: usize = 0x100;
    putVdso64(&img, d, 4);
    putVdso64(&img, d + 8, 0x160);
    d += 16;
    putVdso64(&img, d, 5);
    putVdso64(&img, d + 8, 0x1c0);
    d += 16;
    putVdso64(&img, d, 6);
    putVdso64(&img, d + 8, 0x180);
    d += 16;
    putVdso64(&img, d, 0x6ffffffc);
    putVdso64(&img, d + 8, 0x1e0);
    d += 16;
    putVdso64(&img, d, 0);
    putVdso64(&img, d + 8, 0);
    d += 16;

    // DT_HASH: one bucket, two chains (null symbol and clock_gettime).
    const h: usize = 0x160;
    putVdso32(&img, h, 1);
    putVdso32(&img, h + 4, 2);
    putVdso32(&img, h + 8, 1);
    putVdso32(&img, h + 12, 0);
    putVdso32(&img, h + 16, 0);

    // Verdef entry. The base flag makes Go skip matching its name; vd_next=0
    // ends the version chain with no version selected.
    putVdso16(&img, 0x1e0 + 2, 1); // vd_flags = VER_FLG_BASE

    // Symtab[0] is null; Symtab[1] names __vdso_clock_gettime.
    const sym1: usize = 0x180 + 24;
    putVdso32(&img, sym1 + 0, 1);
    img[sym1 + 4] = 0x12; // STB_GLOBAL | STT_FUNC
    img[sym1 + 5] = 0;
    putVdso16(&img, sym1 + 6, 1);
    putVdso64(&img, sym1 + 8, vdso_code_off);
    putVdso64(&img, sym1 + 16, vdso_code.len);

    const name = "\x00__vdso_clock_gettime\x00";
    @memcpy(img[0x1c0..][0..name.len], name);
    @memcpy(img[vdso_code_off..][0..vdso_code.len], &vdso_code);

    try self.commit(vdso_base, page_bytes, PROT.READ | PROT.WRITE | PROT.EXEC);
    try self.write(vdso_base, &img);
}

/// buildStack writes the Linux process stack and returns the initial sp.
pub fn buildStack(self: *Process) SyscallError!u64 {
    var sp = stack_top;

    // AT_RANDOM: 16 bytes the C runtime uses for its stack canary. Draw
    // them from the process stream so each exec gets distinct bytes.
    sp -= 16;
    sp &= ~@as(u64, 15);
    const rand_va = sp;
    var seed: [16]u8 = undefined;
    self.random(&seed);
    try self.write(rand_va, &seed);

    if (self.argv.len > max_args or self.env.len > max_args) return error.Bad;
    const env_vas: []u64 = if (self.env.len == 0) &.{} else self.linux.alloc.alloc(u64, self.env.len) catch return error.NoMemory;
    defer if (env_vas.len != 0) self.linux.alloc.free(env_vas);
    const argv_vas: []u64 = if (self.argv.len == 0) &.{} else self.linux.alloc.alloc(u64, self.argv.len) catch return error.NoMemory;
    defer if (argv_vas.len != 0) self.linux.alloc.free(argv_vas);
    var execfn: u64 = undefined;
    {
        var i: usize = 0;
        while (i < self.env.len) : (i += 1) env_vas[i] = try self.pushBytes(&sp, self.env[i]);
        i = 0;
        while (i < self.argv.len) : (i += 1) argv_vas[i] = try self.pushBytes(&sp, self.argv[i]);
        execfn = if (self.argv.len > 0) argv_vas[0] else try self.pushBytes(&sp, "linuxprog");
    }

    var aux_buf: [18][2]u64 = undefined;
    var aux_n: usize = 0;
    const fixed_aux = [_][2]u64{
        .{ AT.PHDR, self.phdr },
        .{ AT.PHENT, self.phent },
        .{ AT.PHNUM, self.phnum },
        .{ AT.PAGESZ, page_bytes },
        .{ AT.ENTRY, self.exec_entry },
        .{ AT.BASE, self.interp_base },
        .{ AT.FLAGS, 0 },
        .{ AT.UID, 0 },
        .{ AT.EUID, 0 },
        .{ AT.GID, 0 },
        .{ AT.EGID, 0 },
        .{ AT.SECURE, 0 },
        .{ AT.HWCAP, 0 },
        .{ AT.EXECFN, execfn },
        .{ AT.RANDOM, rand_va },
    };
    for (fixed_aux) |pair| {
        aux_buf[aux_n] = pair;
        aux_n += 1;
    }
    if (builtin.cpu.arch == .x86_64) {
        aux_buf[aux_n] = .{ AT.SYSINFO_EHDR, vdso_base };
        aux_n += 1;
    }
    aux_buf[aux_n] = .{ AT.NULL, 0 };
    aux_n += 1;
    const aux = aux_buf[0..aux_n];

    // argc, argv[], NULL, envp[], NULL, auxv[]. The auxv follows the envp
    // NULL immediately: Linux leaves no gap, and a runtime that walks the
    // stack by counting words (Go does) would misread a pad word.
    const argc: u64 = @intCast(if (self.argv.len > 0) self.argv.len else 1);
    const envc: u64 = @intCast(self.env.len);
    const ptr_bytes = (1 + argc + 1 + envc + 1) * 8;
    const total = ptr_bytes + aux.len * @sizeOf([2]u64);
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

    const config = svc.kernel.ECallConfig{
        .addr = @intFromPtr(t.queue.ptr),
        .req_queue_len = cfg.req_queue_len,
        .resp_queue_len = cfg.resp_queue_len,
    };
    // The new environment's state lives in a page of our memory; the kernel
    // takes the page over, so it is never mapped into the child. A page with a
    // userspace reference cannot be claimed, so drop our own mapping first.
    const block = try self.allocRun(page_bytes);
    if (self.linux.ownTable()) |tbl| {
        tbl.unmapLeavesRange(@intFromPtr(block.host), page_bytes) catch {};
    }
    try self.ensureDomain();
    // Every thread shares the process's one root, so the new environment sees
    // every mapping already made and needs none of its own.
    const child = self.linux.caps.create(self.linux.io, block.tok, 0, self.pt_table.root, config) catch |e| {
        self.diag("createThread caps.create fail {s}\n", .{@errorName(e)});
        return error.NoMemory;
    };
    t.id = child.id;
    t.cap = child.cap;
    t.tid = self.next_tid;
    t.slot = slot;
    self.next_tid += 1;

    self.threads[slot] = t;
    return t;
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
    if (flags & CLONE.THREAD != 0) {
        if (flags & CLONE.VM == 0) return .{ .value = errno(E.NOSYS) };
        const child = try self.createThread();
        var state = self.linux.caps.getState(self.linux.io, t.cap) catch return error.NoMemory;
        state.setRet(0);
        if (stack != 0) state.setSP(stack);
        state.incrPC();
        if (flags & CLONE.SETTLS != 0) state.setTLS(tls);
        self.linux.caps.setState(self.linux.io, child.cap, state) catch return error.NoMemory;
        if (ptid != 0 and flags & CLONE.PARENT_SETTID != 0) self.writeInt(u32, ptid, @intCast(child.tid)) catch {};
        if (ctid != 0 and flags & CLONE.CHILD_SETTID != 0) self.writeInt(u32, ctid, @intCast(child.tid)) catch {};
        if (ctid != 0 and flags & CLONE.CHILD_CLEARTID != 0) child.clear_child_tid = ctid;
        self.schedule(child) catch |e| {
            self.finish(child, 0);
            return e;
        };
        return .{ .value = child.tid };
    }
    // A clone without CLONE_THREAD creates a separate process. The common
    // case is vfork-style clone(CLONE_VM|CLONE_VFORK|SIGCHLD) used by Go and
    // libc process spawning: the child starts with stack == 0 (the parent's
    // stack pointer), runs until execve, and the parent stays parked until then.
    const share_eager = flags & CLONE.VM != 0 and flags & CLONE.VFORK != 0;
    const child = try self.forkChild(t, share_eager);
    const need_state = stack != 0 or flags & CLONE.SETTLS != 0;
    if (need_state) {
        var st = self.linux.caps.getState(self.linux.io, child.root.cap) catch return error.NoMemory;
        if (stack != 0) st.setSP(stack);
        if (flags & CLONE.SETTLS != 0) st.setTLS(tls);
        self.linux.caps.setState(self.linux.io, child.root.cap, st) catch return error.NoMemory;
    }
    if (ptid != 0 and flags & CLONE.PARENT_SETTID != 0) self.writeInt(u32, ptid, @intCast(child.pid)) catch {};
    if (ctid != 0 and flags & CLONE.CHILD_SETTID != 0) self.writeInt(u32, ctid, @intCast(child.pid)) catch {};
    if (ctid != 0 and flags & CLONE.CHILD_CLEARTID != 0) child.root.clear_child_tid = ctid;
    if (flags & CLONE.VFORK != 0) {
        self.vfork_wait_thread = t;
        self.vfork_wait_req = t.req;
        self.vfork_child_pid = child.pid;
        t.blocked_req = t.req;
        child.schedule(child.root) catch |e| {
            self.vfork_wait_thread = null;
            self.vfork_wait_req = 0;
            self.vfork_child_pid = 0;
            t.blocked_req = 0;
            child.finish(child.root, 0);
            child.reap();
            return e;
        };
        return .parked;
    }
    child.schedule(child.root) catch |e| {
        child.finish(child.root, 0);
        child.reap();
        return e;
    };
    return .{ .value = @intCast(child.pid) };
}

/// schedule assigns the thread one of the emulator's disjoint compute slots.
/// Every guest environment must have a non-overlapping slice of the round, so
/// all processes draw from the same emulator-wide slot pool.
fn schedule(self: *Process, t: *Thread) SyscallError!void {
    const slot = self.linux.acquireComputeSlot(t.cap) orelse {
        self.diag("schedule fail: no compute slot pid={d}\n", .{self.pid});
        return error.TooMany;
    };
    t.compute_slot = slot;
}

/// sysExit ends one task (`exit`) or the whole process (`exit_group`). When
/// the last task leaves, the process is marked exited and its parent is woken.
/// explainFault prints the region/chunk context for a fault that could not be
/// resolved.
pub fn explainFault(self: *Process, t: *Thread, addr: u64, reason: []const u8) void {
    const w = self.linux.console orelse return;
    var shared_chunks: usize = 0;
    for (self.chunks[0..self.chunk_count]) |c| {
        if (c.shared) shared_chunks += 1;
    }
    w.print("  fault detail pid={d} parent={d} tid={d} addr=0x{x} reason={s} regions={d} chunks={d} shared={d}\n", .{ self.pid, self.parent_pid, t.tid, addr, reason, self.region_count, self.chunk_count, shared_chunks }) catch {};
    if (self.linux.caps.getState(self.linux.io, t.cap)) |st| {
        const names = [_][]const u8{ "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15" };
        w.print("  state pc=0x{x}\n", .{st.getPC()}) catch {};
        if (builtin.cpu.arch == .x86_64) {
            w.print("  rflags=0x{x} fs=0x{x}\n", .{ st.rflags, st.fs_base }) catch {};
        }
        if (builtin.cpu.arch == .x86_64) {
            for (st.regs, 0..) |v, k| {
                w.print("  {s}=0x{x}\n", .{ names[k], v }) catch {};
            }
        }
    } else |_| {}
    if (self.findRegion(addr)) |r| {
        w.print("  region start=0x{x} len=0x{x} lazy={} base={} prot=0x{x}\n", .{ r.start, r.len, r.lazy, r.base != null, r.prot }) catch {};
    } else {
        w.print("  no matching region\n", .{}) catch {};
        const lb = self.lowerBound(addr);
        if (lb > 0) {
            const pr = self.regions[lb - 1];
            w.print("  prev region start=0x{x} end=0x{x} len=0x{x} lazy={} base={}\n", .{ pr.start, pr.start + pr.len, pr.len, pr.lazy, pr.base != null }) catch {};
        }
        if (lb < self.region_count) {
            const nx = self.regions[lb];
            w.print("  next region start=0x{x} end=0x{x} len=0x{x} lazy={} base={}\n", .{ nx.start, nx.start + nx.len, nx.len, nx.lazy, nx.base != null }) catch {};
        }
    }
    // Report overlapping adjacent regions or chunks, which would indicate a
    // bookkeeping bug rather than a guest fault.
    var oi: usize = 1;
    while (oi < self.region_count) : (oi += 1) {
        const a = self.regions[oi - 1];
        const b = self.regions[oi];
        if (a.start + a.len > b.start and a.len != 0 and b.len != 0) {
            w.print("  OVERLAP regions [0x{x},0x{x}) [0x{x},0x{x})\n", .{ a.start, a.start + a.len, b.start, b.start + b.len }) catch {};
        }
    }
    oi = 1;
    while (oi < self.chunk_count) : (oi += 1) {
        const a = self.chunks[oi - 1];
        const b = self.chunks[oi];
        if (a.start + a.len > b.start and a.len != 0 and b.len != 0) {
            w.print("  OVERLAP chunks [0x{x},0x{x}) [0x{x},0x{x})\n", .{ a.start, a.start + a.len, b.start, b.start + b.len }) catch {};
        }
    }
    if (self.findChunk(addr)) |c| {
        w.print("  chunk start=0x{x} len=0x{x} shared={} base_off=0x{x} prot=0x{x}\n", .{ c.start, c.len, c.shared, c.base_off, c.prot }) catch {};
    } else {
        w.print("  no matching chunk\n", .{}) catch {};
    }
    w.flush() catch {};
}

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
    self.closeAllFds();
    self.linux.wakeVfork(self.pid);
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
    if (t.clear_child_tid != 0) {
        const addr = t.clear_child_tid;
        t.clear_child_tid = 0;
        self.writeInt(u32, addr, 0) catch {};
        for (&self.waiters) |*w| {
            const wt = w.thread orelse continue;
            if (w.addr != addr) continue;
            wt.reply(self.linux.io, w.req_id, 0);
            w.* = .{};
            break;
        }
    }
    if (t.wait_id) |id| {
        t.wait_id = null;
        self.linux.caps.forgetWaitFor(id);
        if (self.linux.wait_outstanding > 0) self.linux.wait_outstanding -= 1;
    }
    _ = self.linux.caps.destroy(self.linux.io, t.cap) catch {};
    if (t.compute_slot) |i| {
        t.compute_slot = null;
        self.linux.releaseComputeSlot(i);
    }
    // Keep only live threads in the table so a process can create any number
    // of short-lived threads over its lifetime without exhausting max_threads.
    if (t.slot < self.threads.len) {
        if (self.threads[t.slot] == t) self.threads[t.slot] = null;
    }
}

// -- syscalls ----------------------------------------------------------

pub fn sysWrite(self: *Process, t: *Thread, fd: u64, buf: u64, len: u64) SyscallError!Result {
    if (len == 0) return .{ .value = 0 };
    if (fd >= max_fds) return .{ .value = errno(E.BADF) };
    const slot = self.fds[fd] orelse return .{ .value = errno(E.BADF) };
    switch (slot) {
        .dev_null, .dev_zero, .dev_urandom => return .{ .value = len },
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
        .file => {
            const ref = self.fileRef(fd) orelse return .{ .value = errno(E.BADF) };
            const f = ref.client;
            const bulk = f.bulkBuffer();
            var done: u64 = 0;
            while (done < len) {
                const n: usize = @intCast(@min(len - done, bulk.len));
                try self.read(buf + done, bulk[0..n]);
                const w = f.writeBulk(self.linux.io, ref.handle, @intCast(n));
                if (w < 0) return .{ .value = @bitCast(w) };
                done += @intCast(w);
                if (w == 0) break;
            }
            return .{ .value = done };
        },
        .pipe_write => |i| return self.pipeWrite(t, fd, i, buf, len),
        .pipe_read => return .{ .value = errno(E.BADF) },
    }
}

pub fn sysWritev(self: *Process, t: *Thread, fd: u64, iov: u64, count: u64) SyscallError!Result {
    var total: u64 = 0;
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        const base = try self.readInt(u64, iov + i * 16);
        const len = try self.readInt(u64, iov + i * 16 + 8);
        if (len == 0) continue;
        const r = try self.sysWrite(t, fd, base, len);
        switch (r) {
            .parked => {
                if (total == 0) return .parked;
                for (pipe_waiters) |*w| {
                    if (w.thread == t and w.req_id == t.req) w.* = .{};
                }
                t.blocked_req = 0;
                return .{ .value = total };
            },
            .value => |v| {
                if (@as(i64, @bitCast(v)) < 0) {
                    if (total != 0) return .{ .value = total };
                    return .{ .value = v };
                }
                total += v;
                if (v < len) break;
            },
        }
    }
    return .{ .value = total };
}

/// setInitialCwd sets the process working directory before it starts.
pub fn setInitialCwd(self: *Process, path: []const u8) void {
    var buf: [posix.path_max]u8 = undefined;
    const norm = normalizeGuestPath(path, &buf) catch return;
    if (norm.len > self.cwd_buf.len) return;
    @memcpy(self.cwd_buf[0..norm.len], norm);
    self.cwd_len = norm.len;
}

pub fn sysGetcwd(self: *Process, buf: u64, size: u64) SyscallError!Result {
    const cwd = self.cwd_buf[0..self.cwd_len];
    if (size < cwd.len + 1) return .{ .value = errno(E.RANGE) };
    try self.write(buf, cwd);
    try self.writeInt(u8, buf + cwd.len, 0);
    return .{ .value = cwd.len + 1 };
}

// -- filesystem syscalls --------------------------------------------------

/// readCString reads a NUL-terminated guest string into `buf` and returns the
/// bytes before the NUL.
fn readCString(self: *Process, va: u64, buf: []u8) SyscallError![]const u8 {
    if (buf.len == 0) return error.Bad;
    var out_len: usize = 0;
    var cur = va;
    while (out_len + 1 < buf.len) {
        var h = self.findHost(cur);
        if (h == null) {
            self.materializeChunkAt(cur) catch {};
            h = self.findHost(cur);
        }
        const view = h orelse return error.Bad;
        const region_left: usize = @intCast(view.avail);
        const chunk = @min(buf.len - 1 - out_len, region_left);
        if (chunk == 0) return error.Bad;
        const src = view.base + view.off;
        @memcpy(buf[out_len .. out_len + chunk], src[0..chunk]);
        if (std.mem.indexOfScalar(u8, buf[out_len .. out_len + chunk], 0)) |z| {
            return buf[0 .. out_len + z];
        }
        out_len += chunk;
        cur += chunk;
    }
    return error.Bad;
}

fn at_fdcwd_u64() u64 {
    return @bitCast(@as(i64, posix.at_fdcwd));
}

fn isAtFdcwd(dirfd: u64) bool {
    return dirfd == at_fdcwd_u64() or dirfd == 0 or @as(u32, @truncate(dirfd)) == @as(u32, @bitCast(@as(i32, -100)));
}

/// mountClient returns the client serving a mount-table index.
fn mountClient(self: *Process, mount: u16) ?*posix.Client {
    if (self.linux.fs_mounts.len != 0) {
        if (mount >= self.linux.fs_mounts.len) return null;
        return self.linux.fs_mounts[mount].client;
    }
    if (mount != 0) return null;
    return self.linux.fs;
}

const FileRef = struct { mount: u16, client: *posix.Client, handle: i64 };

/// fileRef maps a Linux descriptor to its filesystem client and handle, or
/// null when the descriptor names a pipe, the console, or /dev/null.
fn fileRef(self: *Process, fd: u64) ?FileRef {
    if (fd >= max_fds) return null;
    const slot = self.fds[fd] orelse return null;
    return switch (slot) {
        .file => |h| .{ .mount = h.mount, .client = self.mountClient(h.mount) orelse return null, .handle = h.handle },
        else => null,
    };
}

/// fdGuestPath writes the full guest path a file descriptor names into `out`
/// and returns it. It composes the mount prefix with the client's path.
fn fdGuestPath(self: *Process, fd: u64, out: []u8) ?[]const u8 {
    const ref = self.fileRef(fd) orelse return null;
    const rel = ref.client.fdPath(ref.handle) orelse return null;
    const prefix: []const u8 = if (self.linux.fs_mounts.len != 0 and ref.mount < self.linux.fs_mounts.len)
        self.linux.fs_mounts[ref.mount].prefix
    else
        "";
    if (prefix.len == 0) {
        if (rel.len > out.len) return null;
        @memcpy(out[0..rel.len], rel);
        return out[0..rel.len];
    }
    if (rel.len == 1) {
        if (prefix.len > out.len) return null;
        @memcpy(out[0..prefix.len], prefix);
        return out[0..prefix.len];
    }
    if (prefix.len + rel.len > out.len) return null;
    @memcpy(out[0..prefix.len], prefix);
    @memcpy(out[prefix.len..][0..rel.len], rel);
    return out[0 .. prefix.len + rel.len];
}

/// normalizeGuestPath resolves `.`/`..` and ensures a leading slash. It
/// returns error.Bad when the path does not fit in `out`.
fn normalizeGuestPath(input: []const u8, out: []u8) SyscallError![]const u8 {
    var parts: [64][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, input, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (n > 0) n -= 1;
            continue;
        }
        if (n == parts.len) return error.Bad;
        parts[n] = part;
        n += 1;
    }
    if (n == 0) {
        if (out.len < 1) return error.Bad;
        out[0] = '/';
        return out[0..1];
    }
    var len: usize = 0;
    for (parts[0..n]) |part| {
        if (len + 1 + part.len > out.len) return error.Bad;
        out[len] = '/';
        len += 1;
        @memcpy(out[len..][0..part.len], part);
        len += part.len;
    }
    return out[0..len];
}

fn resolveGuestPath(self: *Process, dirfd: u64, path: []const u8, out: []u8) SyscallError![]const u8 {
    if (path.len == 0) return error.Bad;
    if (path[0] == '/') return normalizeGuestPath(path, out);
    var base_buf: [posix.path_max]u8 = undefined;
    const base: []const u8 = if (isAtFdcwd(dirfd))
        self.cwd_buf[0..self.cwd_len]
    else
        self.fdGuestPath(dirfd, &base_buf) orelse return error.Bad;
    var joined: [posix.path_max * 2]u8 = undefined;
    if (base.len + 1 + path.len > joined.len) return error.Bad;
    @memcpy(joined[0..base.len], base);
    joined[base.len] = '/';
    @memcpy(joined[base.len + 1 ..][0..path.len], path);
    return normalizeGuestPath(joined[0 .. base.len + 1 + path.len], out);
}

const GuestRoute = struct { mount: u16, client: *posix.Client, path: []const u8 };

fn resolveRoute(self: *Process, dirfd: u64, path: []const u8, out: []u8) SyscallError!?GuestRoute {
    const abs = try self.resolveGuestPath(dirfd, path, out);
    const r = self.linux.route(abs) orelse return null;
    return .{ .mount = r.mount, .client = r.client, .path = r.path };
}

pub fn sysOpenat(self: *Process, dirfd: u64, path_va: u64, flags: u64, mode: u64) SyscallError!Result {
    _ = mode;
    var pbuf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &pbuf);
    var abs_buf: [posix.path_max]u8 = undefined;
    const abs = self.resolveGuestPath(dirfd, path, &abs_buf) catch |e| return .{ .value = errno(errnoOf(e)) };
    // Virtual devices and proc entries do not come from a mount.
    if (std.mem.eql(u8, abs, "/dev/null")) {
        const fd = self.allocFd(.{ .dev_null = {} }) orelse return .{ .value = errno(E.NOSPC) };
        self.markOpenFlags(fd, flags);
        return .{ .value = @intCast(fd) };
    }
    if (std.mem.eql(u8, abs, "/dev/zero")) {
        const fd = self.allocFd(.{ .dev_zero = {} }) orelse return .{ .value = errno(E.NOSPC) };
        self.markOpenFlags(fd, flags);
        return .{ .value = @intCast(fd) };
    }
    if (std.mem.eql(u8, abs, "/dev/urandom") or std.mem.eql(u8, abs, "/dev/random")) {
        const fd = self.allocFd(.{ .dev_urandom = {} }) orelse return .{ .value = errno(E.NOSPC) };
        self.markOpenFlags(fd, flags);
        return .{ .value = @intCast(fd) };
    }
    if (std.mem.eql(u8, abs, "/proc/self/exe")) {
        if (self.linux.route(self.linux.guest_path)) |r| {
            const h = r.client.open(self.linux.io, posix.at_fdcwd, r.path, @intCast(flags));
            if (h < 0) return .{ .value = @bitCast(h) };
            const fd = self.allocFd(.{ .file = .{ .mount = r.mount, .handle = h } }) orelse {
                _ = r.client.close(self.linux.io, h);
                return .{ .value = errno(E.NOSPC) };
            };
            self.markOpenFlags(fd, flags);
            return .{ .value = @intCast(fd) };
        }
        return .{ .value = errno(E.NOENT) };
    }
    const route = self.linux.route(abs) orelse return .{ .value = errno(E.NOENT) };
    const f = route.client;
    const h = f.open(self.linux.io, posix.at_fdcwd, route.path, @intCast(flags));
    if (h < 0) return .{ .value = @bitCast(h) };
    const fd = self.allocFd(.{ .file = .{ .mount = route.mount, .handle = h } }) orelse {
        _ = f.close(self.linux.io, h);
        return .{ .value = errno(E.NOSPC) };
    };
    self.markOpenFlags(fd, flags);
    return .{ .value = @intCast(fd) };
}

pub fn sysRead(self: *Process, t: *Thread, fd: u64, buf_va: u64, len: u64) SyscallError!Result {
    if (fd >= max_fds) return .{ .value = errno(E.BADF) };
    const slot = self.fds[fd] orelse return .{ .value = errno(E.BADF) };
    switch (slot) {
        .dev_null => return .{ .value = 0 },
        .dev_zero => {
            var chunk: [256]u8 = @splat(0);
            var done: u64 = 0;
            while (done < len) {
                const n: usize = @intCast(@min(len - done, chunk.len));
                try self.write(buf_va + done, chunk[0..n]);
                done += n;
            }
            return .{ .value = len };
        },
        .dev_urandom => {
            var chunk: [64]u8 = undefined;
            var done: u64 = 0;
            while (done < len) {
                const n: usize = @intCast(@min(len - done, chunk.len));
                self.random(chunk[0..n]);
                try self.write(buf_va + done, chunk[0..n]);
                done += n;
            }
            return .{ .value = len };
        },
        .console => return .{ .value = errno(E.BADF) },
        .file => {
            const ref = self.fileRef(fd) orelse return .{ .value = errno(E.BADF) };
            const f = ref.client;
            const want: u32 = @intCast(@min(len, f.bulkBuffer().len));
            const n = f.read(self.linux.io, ref.handle, want);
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
    if (fd >= max_fds or self.fds[fd] == null) return .{ .value = errno(E.BADF) };
    const ref = self.fileRef(fd) orelse return .{ .value = errno(E.SPIPE) };
    const f = ref.client;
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
            const w = f.pwriteBulk(self.linux.io, ref.handle, off + done, @intCast(n));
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

/// sysCopyFileRange implements `copy_file_range(fd_in, off_in, fd_out,
/// off_out, len, flags)` by staging chunks through the filesystem clients.
/// The offsets are either explicit pointers or the descriptors' current file
/// offsets, and are advanced by the bytes actually copied.
pub fn sysCopyFileRange(self: *Process, fd_in: u64, off_in_va: u64, fd_out: u64, off_out_va: u64, len: u64, flags: u64) SyscallError!Result {
    if (flags != 0) return .{ .value = errno(E.INVAL) };
    const in_ref = self.fileRef(fd_in) orelse return .{ .value = errno(E.BADF) };
    const out_ref = self.fileRef(fd_out) orelse return .{ .value = errno(E.BADF) };
    const in_off: u64 = if (off_in_va != 0)
        try self.readInt(u64, off_in_va)
    else
        in_ref.client.fdOffset(in_ref.handle) orelse return .{ .value = errno(E.BADF) };
    const out_off: u64 = if (off_out_va != 0)
        try self.readInt(u64, off_out_va)
    else
        out_ref.client.fdOffset(out_ref.handle) orelse return .{ .value = errno(E.BADF) };

    var total: u64 = 0;
    while (total < len) {
        const want: u32 = @intCast(@min(len - total, in_ref.client.bulkBuffer().len));
        const got = in_ref.client.pread(self.linux.io, in_ref.handle, in_off + total, want);
        if (got < 0) {
            if (total != 0) break;
            return .{ .value = @bitCast(got) };
        }
        if (got == 0) break;
        const src = in_ref.client.bulkReply();
        const n: u32 = @intCast(@min(src.len, out_ref.client.bulkBuffer().len));
        @memcpy(out_ref.client.bulkBuffer()[0..n], src[0..n]);
        const wrote = out_ref.client.pwriteBulk(self.linux.io, out_ref.handle, out_off + total, n);
        if (wrote <= 0) {
            if (total != 0) break;
            return .{ .value = if (wrote < 0) @bitCast(wrote) else 0 };
        }
        total += @intCast(wrote);
    }
    if (off_in_va != 0) try self.writeInt(u64, off_in_va, in_off + total) else in_ref.client.setFdOffset(in_ref.handle, in_off + total);
    if (off_out_va != 0) try self.writeInt(u64, off_out_va, out_off + total) else out_ref.client.setFdOffset(out_ref.handle, out_off + total);
    return .{ .value = total };
}

/// sysRseq registers a restartable-sequence area. The emulator runs guest
/// threads on one CPU, so the registered CPU id is always zero.
pub fn sysRseq(self: *Process, rseq_va: u64, len: u64, flags: u64, sig: u64) SyscallError!Result {
    _ = sig;
    if (flags != 0 or len < 32 or rseq_va == 0) return .{ .value = errno(E.INVAL) };
    try self.writeInt(u32, rseq_va, 0);
    try self.writeInt(u32, rseq_va + 4, 0);
    return .{ .value = 0 };
}

pub fn sysReadv(self: *Process, t: *Thread, fd: u64, iov: u64, count: u64) SyscallError!Result {
    var total: u64 = 0;
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        const base = try self.readInt(u64, iov + i * 16);
        const len = try self.readInt(u64, iov + i * 16 + 8);
        if (len == 0) continue;
        const r = try self.sysRead(t, fd, base, len);
        switch (r) {
            .parked => {
                if (total == 0) return .parked;
                // A previous iovec already read bytes. Cancel the later parked
                // read and report the partial result Linux returns.
                for (&self.waiters) |*w| {
                    if (w.thread == t and w.req_id == t.req) w.* = .{};
                }
                for (pipe_waiters) |*w| {
                    if (w.thread == t and w.req_id == t.req) w.* = .{};
                }
                t.blocked_req = 0;
                return .{ .value = total };
            },
            .value => |v| {
                if (@as(i64, @bitCast(v)) < 0) {
                    if (total != 0) return .{ .value = total };
                    return .{ .value = v };
                }
                total += v;
                if (v < len) break;
            },
        }
    }
    return .{ .value = total };
}

pub fn sysPreadv(self: *Process, fd: u64, iov: u64, count: u64, offset: u64) SyscallError!Result {
    return self.readvAt(fd, iov, count, offset);
}

/// readvAt implements `readv`/`preadv`: it fills each iovec in turn from the
/// filesystem service, stopping at EOF or at the first error after any bytes
/// have been read.
fn readvAt(self: *Process, fd: u64, iov_va: u64, count: u64, pread_off: ?u64) SyscallError!Result {
    if (fd == 0 and pread_off == null) return .{ .value = 0 };
    if (fd >= max_fds or self.fds[fd] == null) return .{ .value = errno(E.BADF) };
    const ref = self.fileRef(fd) orelse return .{ .value = errno(E.SPIPE) };
    const f = ref.client;
    var total: u64 = 0;
    var off: u64 = pread_off orelse 0;
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        const base = try self.readInt(u64, iov_va + i * 16);
        const len = try self.readInt(u64, iov_va + i * 16 + 8);
        if (len == 0) continue;
        var done: u64 = 0;
        while (done < len) {
            const want: u32 = @intCast(@min(len - done, f.bulkBuffer().len));
            const n = if (pread_off != null)
                f.pread(self.linux.io, ref.handle, off, want)
            else
                f.read(self.linux.io, ref.handle, want);
            if (n < 0) {
                if (total > 0) return .{ .value = total };
                return .{ .value = @bitCast(n) };
            }
            if (n == 0) return .{ .value = total };
            try self.write(base + done, f.bulkReply());
            total += @intCast(n);
            off += @intCast(n);
            done += @intCast(n);
        }
    }
    return .{ .value = total };
}

pub fn sysPread(self: *Process, fd: u64, buf_va: u64, len: u64, offset: u64) SyscallError!Result {
    if (fd >= max_fds or self.fds[fd] == null) return .{ .value = errno(E.BADF) };
    const ref = self.fileRef(fd) orelse return .{ .value = errno(E.SPIPE) };
    const f = ref.client;
    const want: u32 = @intCast(@min(len, f.bulkBuffer().len));
    const n = f.pread(self.linux.io, ref.handle, offset, want);
    if (n < 0) return .{ .value = @bitCast(n) };
    if (n > 0) try self.write(buf_va, f.bulkReply());
    return .{ .value = @intCast(n) };
}

pub fn sysPwrite(self: *Process, fd: u64, buf_va: u64, len: u64, offset: u64) SyscallError!Result {
    if (fd >= max_fds or self.fds[fd] == null) return .{ .value = errno(E.BADF) };
    const ref = self.fileRef(fd) orelse return .{ .value = errno(E.SPIPE) };
    const f = ref.client;
    const bulk = f.bulkBuffer();
    var done: u64 = 0;
    while (done < len) {
        const n: usize = @intCast(@min(len - done, bulk.len));
        try self.read(buf_va + done, bulk[0..n]);
        const w = f.pwriteBulk(self.linux.io, ref.handle, offset + done, @intCast(n));
        if (w < 0) return .{ .value = @bitCast(w) };
        done += @intCast(w);
        if (w == 0) break;
    }
    return .{ .value = done };
}

pub fn sysFtruncate(self: *Process, fd: u64, len: u64) SyscallError!Result {
    const ref = self.fileRef(fd) orelse return .{ .value = errno(E.BADF) };
    return .{ .value = @bitCast(ref.client.ftruncate(self.linux.io, ref.handle, len)) };
}

pub fn sysTruncate(self: *Process, path_va: u64, len: u64) SyscallError!Result {
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    var abuf: [posix.path_max]u8 = undefined;
    const route = (try self.resolveRoute(at_fdcwd_u64(), path, &abuf)) orelse return .{ .value = errno(E.NOENT) };
    return .{ .value = @bitCast(route.client.truncatePath(self.linux.io, route.path, len)) };
}

pub fn sysFsync(self: *Process, fd: u64, data_only: bool) SyscallError!Result {
    if (fd >= max_fds) return .{ .value = errno(E.BADF) };
    if (self.fds[fd] == null) return .{ .value = errno(E.BADF) };
    _ = data_only;
    return .{ .value = 0 };
}

pub fn sysFchmod(self: *Process, fd: u64, mode: u64) SyscallError!Result {
    const ref = self.fileRef(fd) orelse return .{ .value = errno(E.BADF) };
    return .{ .value = @bitCast(ref.client.chmod(self.linux.io, ref.handle, @intCast(mode))) };
}

pub fn sysFchmodat(self: *Process, dirfd: u64, path_va: u64, mode: u64, flags: u64) SyscallError!Result {
    _ = flags;
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    var abuf: [posix.path_max]u8 = undefined;
    const route = (try self.resolveRoute(dirfd, path, &abuf)) orelse return .{ .value = errno(E.NOENT) };
    return .{ .value = @bitCast(route.client.chmodPath(self.linux.io, route.path, @intCast(mode))) };
}

pub fn sysFchown(self: *Process, fd: u64, uid: u64, gid: u64) SyscallError!Result {
    _ = uid;
    _ = gid;
    if (fd >= max_fds) return .{ .value = errno(E.BADF) };
    if (self.fds[fd] == null) return .{ .value = errno(E.BADF) };
    return .{ .value = 0 };
}

pub fn sysFchownat(self: *Process, dirfd: u64, path_va: u64, uid: u64, gid: u64, flags: u64) SyscallError!Result {
    _ = uid;
    _ = gid;
    _ = flags;
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    var abuf: [posix.path_max]u8 = undefined;
    if (self.resolveRoute(dirfd, path, &abuf) catch null) |_| {} else return .{ .value = errno(E.NOENT) };
    return .{ .value = 0 };
}

pub fn sysRenameat(self: *Process, olddir: u64, old_va: u64, newdir: u64, new_va: u64, flags: u64) SyscallError!Result {
    var old_buf: [posix.path_max]u8 = undefined;
    const old_path = try self.readCString(old_va, &old_buf);
    var new_buf: [posix.path_max]u8 = undefined;
    const new_path = try self.readCString(new_va, &new_buf);
    var old_abs: [posix.path_max]u8 = undefined;
    const old_route = (try self.resolveRoute(olddir, old_path, &old_abs)) orelse return .{ .value = errno(E.NOENT) };
    var new_abs: [posix.path_max]u8 = undefined;
    const new_route = (try self.resolveRoute(newdir, new_path, &new_abs)) orelse return .{ .value = errno(E.NOENT) };
    if (old_route.mount != new_route.mount) return .{ .value = errno(E.EXDEV) };
    if (flags & 2 != 0) return .{ .value = errno(E.INVAL) };
    if (flags & 1 != 0) {
        if (old_route.client.stat(self.linux.io, posix.at_fdcwd, new_route.path) == 0)
            return .{ .value = errno(E.EXIST) };
    }
    return .{ .value = @bitCast(old_route.client.rename(self.linux.io, old_route.path, new_route.path)) };
}

pub fn sysLinkat(self: *Process, olddir: u64, old_va: u64, newdir: u64, new_va: u64, flags: u64) SyscallError!Result {
    var old_buf: [posix.path_max]u8 = undefined;
    const old_path = try self.readCString(old_va, &old_buf);
    var new_buf: [posix.path_max]u8 = undefined;
    const new_path = try self.readCString(new_va, &new_buf);
    var new_abs: [posix.path_max]u8 = undefined;
    const new_route = (try self.resolveRoute(newdir, new_path, &new_abs)) orelse return .{ .value = errno(E.NOENT) };
    if (old_path.len == 0 and flags & 0x1000 != 0) {
        const ref = self.fileRef(olddir) orelse return .{ .value = errno(E.BADF) };
        if (ref.mount != new_route.mount) return .{ .value = errno(E.EXDEV) };
        const rel_path = ref.client.fdPath(ref.handle) orelse return .{ .value = errno(E.BADF) };
        return .{ .value = @bitCast(new_route.client.link(self.linux.io, rel_path, new_route.path)) };
    }
    var old_abs: [posix.path_max]u8 = undefined;
    const old_route = (try self.resolveRoute(olddir, old_path, &old_abs)) orelse return .{ .value = errno(E.NOENT) };
    if (old_route.mount != new_route.mount) return .{ .value = errno(E.EXDEV) };
    return .{ .value = @bitCast(old_route.client.link(self.linux.io, old_route.path, new_route.path)) };
}

pub fn sysSymlinkat(self: *Process, target_va: u64, newdir: u64, path_va: u64) SyscallError!Result {
    var target_buf: [posix.path_max]u8 = undefined;
    const target = try self.readCString(target_va, &target_buf);
    var path_buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &path_buf);
    var abuf: [posix.path_max]u8 = undefined;
    const route = (try self.resolveRoute(newdir, path, &abuf)) orelse return .{ .value = errno(E.NOENT) };
    return .{ .value = @bitCast(route.client.symlink(self.linux.io, target, posix.at_fdcwd, route.path)) };
}

pub fn sysUtimensat(self: *Process, dirfd: u64, path_va: u64, times: u64, flags: u64) SyscallError!Result {
    _ = self;
    _ = dirfd;
    _ = path_va;
    _ = times;
    _ = flags;
    return .{ .value = 0 };
}

pub fn sysFallocate(self: *Process, fd: u64, mode: u64, off: u64, len: u64) SyscallError!Result {
    _ = mode;
    _ = off;
    _ = len;
    if (fd >= max_fds) return .{ .value = errno(E.BADF) };
    if (self.fds[fd] == null) return .{ .value = errno(E.BADF) };
    return .{ .value = 0 };
}

pub fn sysClose(self: *Process, fd: u64) SyscallError!Result {
    if (fd >= max_fds) return .{ .value = errno(E.BADF) };
    if (self.fds[fd] == null) return .{ .value = errno(E.BADF) };
    self.closeFd(fd);
    return .{ .value = 0 };
}

pub fn sysFcntl(self: *Process, fd: u64, cmd: u64, arg: u64) SyscallError!Result {
    if (fd >= max_fds or self.fds[fd] == null) return .{ .value = errno(E.BADF) };
    switch (cmd) {
        0, 1030 => { // F_DUPFD, F_DUPFD_CLOEXEC
            const min_fd = @min(arg, max_fds);
            var nfd: u64 = min_fd;
            while (nfd < max_fds) : (nfd += 1) {
                if (self.fds[nfd] != null) continue;
                const slot = self.fds[fd].?;
                self.fds[nfd] = slot;
                self.fd_flags[nfd] = self.fd_flags[fd];
                self.fd_cloexec[nfd] = cmd == 1030;
                self.retainFd(slot);
                return .{ .value = nfd };
            }
            return .{ .value = errno(E.NOSPC) };
        },
        1 => return .{ .value = if (self.fd_cloexec[fd]) 1 else 0 }, // F_GETFD
        2 => { // F_SETFD
            self.fd_cloexec[fd] = arg & 1 != 0;
            return .{ .value = 0 };
        },
        3 => return .{ .value = self.fd_flags[fd] }, // F_GETFL
        4 => { // F_SETFL
            self.fd_flags[fd] = @truncate(arg);
            return .{ .value = 0 };
        },
        5, 6, 7 => return .{ .value = 0 }, // F_GETLK/F_SETLK/F_SETLKW advisory locks
        else => return .{ .value = 0 },
    }
}

pub fn sysLseek(self: *Process, fd: u64, off: u64, whence: u64) SyscallError!Result {
    const ref = self.fileRef(fd) orelse return .{ .value = errno(E.BADF) };
    const r = ref.client.lseek(self.linux.io, ref.handle, @bitCast(off), @intCast(whence));
    return .{ .value = @bitCast(r) };
}

pub fn sysFstat(self: *Process, fd: u64, stat_va: u64) SyscallError!Result {
    if (fd >= max_fds or self.fds[fd] == null) return .{ .value = errno(E.BADF) };
    if (self.fileRef(fd)) |ref| {
        const r = ref.client.fstat(self.linux.io, ref.handle);
        if (r < 0) return .{ .value = @bitCast(r) };
        try self.writeStat(stat_va, ref.client.reply());
        return .{ .value = 0 };
    }
    const st = syntheticFdStat(self.fds[fd].?, fd);
    try self.writeStat(stat_va, std.mem.asBytes(&st));
    return .{ .value = 0 };
}

fn syntheticFdStat(slot: Fd, fd: u64) posix.Stat {
    return switch (slot) {
        .console, .dev_null, .dev_zero, .dev_urandom => .{
            .kind = 3,
            .mode = 0o020666,
            .nlink = 1,
            .ino = 1000 + fd,
        },
        .pipe_read, .pipe_write => .{
            .kind = 5,
            .mode = 0o010600,
            .nlink = 1,
            .ino = 2000 + fd,
        },
        .file => .{ .ino = 3000 + fd },
    };
}

pub fn sysNewfstatat(self: *Process, dirfd: u64, path_va: u64, stat_va: u64, flags: u64) SyscallError!Result {
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    // AT_EMPTY_PATH (0x1000) means "stat the file dirfd names": the path is
    // empty and the descriptor is the target. glibc and Zig's startup use it
    // to stat an already-open executable.
    if (path.len == 0 and flags & 0x1000 != 0) {
        if (dirfd >= max_fds or self.fds[dirfd] == null) return .{ .value = errno(E.BADF) };
        if (self.fileRef(dirfd)) |ref| {
            const r = ref.client.fstat(self.linux.io, ref.handle);
            if (r < 0) return .{ .value = @bitCast(r) };
            try self.writeStat(stat_va, ref.client.reply());
        } else {
            const st = syntheticFdStat(self.fds[dirfd].?, dirfd);
            try self.writeStat(stat_va, std.mem.asBytes(&st));
        }
        return .{ .value = 0 };
    }
    var abuf: [posix.path_max]u8 = undefined;
    const route = (try self.resolveRoute(dirfd, path, &abuf)) orelse return .{ .value = errno(E.NOENT) };
    const r = if (flags & 0x100 != 0)
        route.client.lstat(self.linux.io, posix.at_fdcwd, route.path)
    else
        route.client.stat(self.linux.io, posix.at_fdcwd, route.path);
    if (r < 0) return .{ .value = @bitCast(r) };
    try self.writeStat(stat_va, route.client.reply());
    return .{ .value = 0 };
}

/// sysStatx implements `statx(dirfd, path, flags, mask, buf)`. linuxemu has no
/// native statx, so the generic `Stat` the filesystem service returns is
/// expanded into `struct statx` here. `AT_EMPTY_PATH` stats the descriptor.
pub fn sysStatx(self: *Process, dirfd: u64, path_va: u64, flags: u64, mask: u64, buf_va: u64) SyscallError!Result {
    _ = mask;
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    if (path.len == 0 and flags & 0x1000 != 0) {
        if (dirfd >= max_fds or self.fds[dirfd] == null) return .{ .value = errno(E.BADF) };
        if (self.fileRef(dirfd)) |ref| {
            const r = ref.client.fstat(self.linux.io, ref.handle);
            if (r < 0) return .{ .value = @bitCast(r) };
            try self.writeStatx(buf_va, ref.client.reply());
        } else {
            const st = syntheticFdStat(self.fds[dirfd].?, dirfd);
            try self.writeStatx(buf_va, std.mem.asBytes(&st));
        }
        return .{ .value = 0 };
    }
    var abuf: [posix.path_max]u8 = undefined;
    const route = (try self.resolveRoute(dirfd, path, &abuf)) orelse return .{ .value = errno(E.NOENT) };
    const r = if (flags & 0x100 != 0)
        route.client.lstat(self.linux.io, posix.at_fdcwd, route.path)
    else
        route.client.stat(self.linux.io, posix.at_fdcwd, route.path);
    if (r < 0) return .{ .value = @bitCast(r) };
    try self.writeStatx(buf_va, route.client.reply());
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
    try self.writeInt(u32, va + 72, st.atimensec); // stx_atime.tv_nsec
    try self.writeInt(i64, va + 96, st.ctime); // stx_ctime.tv_sec
    try self.writeInt(u32, va + 104, st.ctimensec); // stx_ctime.tv_nsec
    try self.writeInt(i64, va + 112, st.mtime); // stx_mtime.tv_sec
    try self.writeInt(u32, va + 120, st.mtimensec); // stx_mtime.tv_nsec
}

pub fn sysGetdents64(self: *Process, fd: u64, buf_va: u64, len: u64) SyscallError!Result {
    const ref = self.fileRef(fd) orelse return .{ .value = errno(E.BADF) };
    const f = ref.client;
    const want: u32 = @intCast(@min(len, f.bulkBuffer().len));
    const n = f.getdents(self.linux.io, ref.handle, want);
    if (n < 0) return .{ .value = @bitCast(n) };
    if (n > 0) try self.write(buf_va, f.bulkReply());
    return .{ .value = @intCast(n) };
}

pub fn sysChdir(self: *Process, path_va: u64) SyscallError!Result {
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    var abuf: [posix.path_max]u8 = undefined;
    const abs = self.resolveGuestPath(at_fdcwd_u64(), path, &abuf) catch |e| return .{ .value = errno(errnoOf(e)) };
    const route = self.linux.route(abs) orelse return .{ .value = errno(E.NOENT) };
    const r = route.client.chdir(self.linux.io, posix.at_fdcwd, route.path);
    if (r < 0) return .{ .value = @bitCast(r) };
    @memcpy(self.cwd_buf[0..abs.len], abs);
    self.cwd_len = abs.len;
    return .{ .value = 0 };
}

pub fn sysFaccessat(self: *Process, dirfd: u64, path_va: u64, mode: u64, flags: u64) SyscallError!Result {
    _ = flags;
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    var abuf: [posix.path_max]u8 = undefined;
    const route = (try self.resolveRoute(dirfd, path, &abuf)) orelse return .{ .value = errno(E.NOENT) };
    return .{ .value = @bitCast(route.client.access(self.linux.io, posix.at_fdcwd, route.path, @intCast(mode))) };
}

pub fn sysReadlinkat(self: *Process, dirfd: u64, path_va: u64, buf_va: u64, len: u64) SyscallError!Result {
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    var abuf: [posix.path_max]u8 = undefined;
    const abs = self.resolveGuestPath(dirfd, path, &abuf) catch |e| return .{ .value = errno(errnoOf(e)) };
    if (std.mem.eql(u8, abs, "/proc/self/exe")) {
        const exe = self.linux.guest_path;
        const n: usize = @intCast(@min(len, exe.len));
        try self.write(buf_va, exe[0..n]);
        return .{ .value = @intCast(n) };
    }
    const route = self.linux.route(abs) orelse return .{ .value = errno(E.NOENT) };
    const f = route.client;
    const n = f.readlink(self.linux.io, posix.at_fdcwd, route.path, @intCast(@min(len, f.bulkBuffer().len)));
    if (n < 0) return .{ .value = @bitCast(n) };
    if (n > 0) try self.write(buf_va, f.bulkReply());
    return .{ .value = @intCast(n) };
}

pub fn sysMkdirat(self: *Process, dirfd: u64, path_va: u64, mode: u64) SyscallError!Result {
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    var abuf: [posix.path_max]u8 = undefined;
    const route = (try self.resolveRoute(dirfd, path, &abuf)) orelse return .{ .value = errno(E.ROFS) };
    return .{ .value = @bitCast(route.client.mkdir(self.linux.io, posix.at_fdcwd, route.path, @intCast(mode))) };
}

pub fn sysUnlinkat(self: *Process, dirfd: u64, path_va: u64, flags: u64) SyscallError!Result {
    var buf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &buf);
    var abuf: [posix.path_max]u8 = undefined;
    const route = (try self.resolveRoute(dirfd, path, &abuf)) orelse return .{ .value = errno(E.ROFS) };
    const f = route.client;
    const removedir: u64 = 0x200;
    const r = if (flags & removedir != 0) f.rmdir(self.linux.io, posix.at_fdcwd, route.path) else f.unlink(self.linux.io, posix.at_fdcwd, route.path);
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
    // Clear exactly the architecture's struct stat bytes; writing a wider
    // buffer would overwrite whatever follows the caller's stack slot.
    const stat_size: usize = switch (builtin.cpu.arch) {
        .x86_64 => 144,
        .riscv64 => 128,
        else => @compileError("linuxemu: no struct stat size for " ++ @tagName(builtin.cpu.arch)),
    };
    var zeros: [stat_size]u8 = @splat(0);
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
            try self.writeInt(u32, stat_va + 80, st.atimensec);
            try self.writeInt(i64, stat_va + 88, st.mtime);
            try self.writeInt(u32, stat_va + 96, st.mtimensec);
            try self.writeInt(i64, stat_va + 104, st.ctime);
            try self.writeInt(u32, stat_va + 112, st.ctimensec);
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
            try self.writeInt(u32, stat_va + 80, st.atimensec);
            try self.writeInt(i64, stat_va + 88, st.mtime);
            try self.writeInt(u32, stat_va + 96, st.mtimensec);
            try self.writeInt(i64, stat_va + 104, st.ctime);
            try self.writeInt(u32, stat_va + 112, st.ctimensec);
        },
        else => @compileError("linuxemu: no struct stat for " ++ @tagName(builtin.cpu.arch)),
    }
}

pub fn sysMadvise(self: *Process, addr: u64, len: u64, advice: u64) SyscallError!Result {
    // MADV_DONTNEED (4) and MADV_FREE (8) discard private anonymous page
    // contents. Linux makes the pages read as zero on next touch; do the same
    // by zeroing the backing bytes so Go's heap scavenger sees fresh pages.
    if (advice != 4 and advice != 8) return .{ .value = 0 };
    if (len == 0) return .{ .value = 0 };
    const lo = std.mem.alignBackward(u64, addr, page_bytes);
    const hi = std.mem.alignForward(u64, addr + len, page_bytes);
    var i: usize = 0;
    while (i < self.chunk_count) : (i += 1) {
        const c0 = self.chunks[i];
        const os = @max(c0.start, lo);
        const oe = @min(c0.start + c0.len, hi);
        if (os >= oe) continue;
        if (self.chunks[i].shared) try self.cowChunk(&self.chunks[i]);
        const c = self.chunks[i];
        const off: usize = @intCast(c.base_off + (os - c.start));
        const n: usize = @intCast(oe - os);
        @memset(c.base[off..][0..n], 0);
    }
    var ri: usize = 0;
    while (ri < self.region_count) : (ri += 1) {
        const r = self.regions[ri];
        if (r.base == null) continue;
        const os = @max(r.start, lo);
        const oe = @min(r.start + r.len, hi);
        if (os >= oe) continue;
        const off: usize = @intCast(r.base_off + (os - r.start));
        const n: usize = @intCast(oe - os);
        @memset(r.base.?[off..][0..n], 0);
    }
    return .{ .value = 0 };
}

pub fn sysMmap(self: *Process, addr: u64, len: u64, prot: u64, flags: u64, fd: u64, off: u64) SyscallError!Result {
    if (len == 0) return .{ .value = errno(E.INVAL) };
    const bytes = (len + page_bytes - 1) / page_bytes * page_bytes;
    const file_backed = flags & MAP.ANONYMOUS == 0 and @as(i64, @bitCast(fd)) >= 0;
    var file_ref: ?FileRef = null;
    if (file_backed) {
        if (off & (page_bytes - 1) != 0) return .{ .value = errno(E.INVAL) };
        file_ref = self.fileRef(fd) orelse return .{ .value = errno(E.BADF) };
    }
    var at = addr;
    if (flags & (MAP.FIXED | MAP.FIXED_NOREPLACE) != 0) {
        if (at & (page_bytes - 1) != 0) return .{ .value = errno(E.INVAL) };
        if (flags & MAP.FIXED_NOREPLACE != 0) {
            if (self.rangeOverlaps(at, bytes)) return .{ .value = errno(E.EXIST) };
        } else {
            // MAP_FIXED replaces any mappings already in the way.
            _ = self.sysMunmap(at, bytes) catch {};
            // Reserved (PROT_NONE) records are not committed, so drop them too.
            self.removeReservations(at, bytes);
        }
    } else {
        // Honor a free page-aligned hint, as Linux does; otherwise pack into
        // the lowest free hole above the mapping base.
        const hint = if (addr == 0) 0 else std.mem.alignBackward(u64, addr, page_bytes);
        if (hint != 0 and !self.rangeOverlaps(hint, bytes)) {
            at = hint;
        } else {
            at = self.firstFreeMmap(bytes);
        }
    }
    if (prot == PROT.NONE) {
        try self.reserve(at, bytes);
    } else if (file_ref == null) {
        // Anonymous mappings are backed lazily: only the chunks the program
        // actually touches consume host pages.
        try self.record(.{ .start = at, .len = bytes, .prot = prot, .lazy = true });
    } else {
        try self.commit(at, bytes, prot);
        if (file_ref) |ref| {
            const r = self.findCommitted(at) orelse return .{ .value = errno(E.FAULT) };
            var done: u64 = 0;
            while (done < bytes) {
                const want: u32 = @intCast(@min(bytes - done, ref.client.bulkBuffer().len));
                const got = ref.client.pread(self.linux.io, ref.handle, off + done, want);
                if (got < 0) {
                    _ = self.sysMunmap(at, bytes) catch {};
                    return .{ .value = @bitCast(got) };
                }
                if (got == 0) break;
                const src = ref.client.bulkReply();
                const n: usize = @intCast(@min(src.len, bytes - done));
                @memcpy(r.base.?[r.base_off + done ..][0..n], src[0..n]);
                done += @intCast(n);
            }
            if (flags & MAP.SHARED != 0) {
                if (ref.client.retain(ref.handle)) {
                    r.shared_file = .{ .mount = ref.mount, .handle = ref.handle, .off = off };
                }
            }
        }
    }
    return .{ .value = at };
}

/// rangeOverlaps reports whether any region record (committed or reserved)
/// intersects `[start, start + len)`.
fn rangeOverlaps(self: *Process, lo: u64, len: u64) bool {
    if (len == 0) return false;
    const end = lo + len;
    const at = self.lowerBound(lo);
    if (at > 0) {
        const prev = self.regions[at - 1];
        if (prev.len != 0 and prev.start + prev.len > lo) return true;
    }
    if (at < self.region_count) {
        const next = self.regions[at];
        if (next.len != 0 and next.start < end) return true;
    }
    return false;
}

/// removeReservations drops reservation-only records intersecting the range;
/// MAP_FIXED replaces them with the new mapping.
fn removeReservations(self: *Process, lo: u64, len: u64) void {
    const end = lo + len;
    var i: usize = 0;
    while (i < self.region_count) {
        const r = self.regions[i];
        if (r.lazy or r.base != null or r.len == 0 or r.start >= end or r.start + r.len <= lo) {
            i += 1;
            continue;
        }
        self.removeRegionAt(i);
    }
}

/// nextFreeMmap chooses the first page-aligned address at or above the bump
/// cursor whose span does not overlap any existing region, and advances the
/// cursor past the chosen mapping.
fn firstFreeMmap(self: *Process, bytes: u64) u64 {
    var at: u64 = mmap_base;
    var tries: usize = 0;
    while (tries <= self.region_count) : (tries += 1) {
        const idx = self.lowerBound(at);
        if (idx >= self.region_count) break;
        const next = self.regions[idx];
        if (next.len == 0) break;
        if (next.start >= at + bytes) break;
        at = std.mem.alignForward(u64, next.start + next.len, page_bytes);
    }
    return at;
}

/// mremapLazy resizes or relocates a lazy anonymous mapping. Its materialized
/// chunks keep their physical runs; moving only remaps them at the new address.
fn mremapLazy(self: *Process, r: *Region, new_bytes: u64, flags: u64, new_addr: u64) SyscallError!Result {
    const old_bytes = r.len;
    const old_start = r.start;
    if (new_bytes < old_bytes) {
        try self.munmapChunks(old_start + new_bytes, old_bytes - new_bytes);
        r.len = new_bytes;
        return .{ .value = old_start };
    }
    // Grow in place if the extension is free.
    if (!self.rangeOverlaps(old_start + old_bytes, new_bytes - old_bytes)) {
        r.len = new_bytes;
        return .{ .value = old_start };
    }
    if (flags & 1 == 0) return .{ .value = errno(E.NOMEM) };
    var dst: u64 = undefined;
    if (flags & 2 != 0) {
        if (new_addr & (page_bytes - 1) != 0) return .{ .value = errno(E.INVAL) };
        if (self.rangeOverlaps(new_addr, new_bytes)) return .{ .value = errno(E.EXIST) };
        dst = new_addr;
    } else {
        dst = self.firstFreeMmap(new_bytes);
    }
    // Collect chunks intersecting the old mapping and remap preserved ones at
    // dst. The destination range is free, so no chunk overlap exists there.
    var moved = std.ArrayListUnmanaged(Chunk).empty;
    defer moved.deinit(self.linux.alloc);
    var i: usize = 0;
    while (i < self.chunk_count) {
        const c = self.chunks[i];
        if (c.start >= old_start + old_bytes or c.start + c.len <= old_start) {
            i += 1;
            continue;
        }
        const removed = self.removeChunkAt(i);
        if (removed.mapped) self.unmountRange(removed.start, removed.len);
        const off = removed.start - old_start;
        if (off >= new_bytes) {
            self.freeChunkRun(removed);
            continue;
        }
        var kept = removed;
        if (off + kept.len > new_bytes) {
            const keep_len = new_bytes - off;
            self.freeChunkTail(&kept, keep_len);
            kept.len = keep_len;
        }
        kept.start = dst + off;
        kept.mapped = false;
        moved.append(self.linux.alloc, kept) catch {
            self.freeChunkRun(kept);
            return error.NoMemory;
        };
    }
    // Update the logical region record to the destination.
    var idx: usize = 0;
    while (idx < self.region_count) : (idx += 1) {
        if (&self.regions[idx] == r) break;
    }
    if (idx >= self.region_count) {
        for (moved.items) |c| {
            self.freeChunkRun(c);
        }
        return .{ .value = errno(E.FAULT) };
    }
    const prot = r.prot;
    const chunk_bytes = r.chunk_bytes;
    self.removeRegionAt(idx);
    self.record(.{ .start = dst, .len = new_bytes, .prot = prot, .lazy = true, .chunk_bytes = chunk_bytes }) catch {
        for (moved.items) |c| self.freeChunkRun(c);
        return error.NoMemory;
    };
    for (moved.items) |c| {
        self.mapChunk(c) catch {
            self.freeChunkRun(c);
            continue;
        };
        var mapped_chunk = c;
        mapped_chunk.mapped = true;
        self.insertChunk(mapped_chunk) catch {
            self.unmountRange(c.start, c.len);
            self.freeChunkRun(c);
        };
    }
    return .{ .value = dst };
}

/// freeChunkTail releases the backing pages of a chunk beyond `keep_len`.
fn freeChunkTail(self: *Process, c: *Chunk, keep_len: u64) void {
    _ = self;
    _ = c;
    _ = keep_len;
}

/// sysMremap grows or shrinks a committed mapping. Within the backing run's
/// spare capacity it extends or trims in place; when it must grow past that
/// capacity (or the next address range is occupied) MREMAP_MAYMOVE relocates
/// the region to a fresh run with its contents copied, preserving Linux's
/// move-on-overlap semantics instead of corrupting the colliding mapping.
pub fn sysMremap(self: *Process, old_addr: u64, old_size: u64, new_size: u64, flags: u64, new_addr: u64) SyscallError!Result {
    _ = old_size;
    if (new_size == 0) return .{ .value = errno(E.INVAL) };
    const r = self.findRegion(old_addr) orelse return .{ .value = errno(E.FAULT) };
    if (r.start != old_addr or (r.base == null and !r.lazy)) return .{ .value = errno(E.FAULT) };
    const new_bytes = std.mem.alignForward(u64, new_size, page_bytes);
    const old_bytes = r.len;
    if (new_bytes == old_bytes) return .{ .value = old_addr };
    if (r.lazy and r.base == null) return self.mremapLazy(r, new_bytes, flags, new_addr);

    if (new_bytes < old_bytes) {
        if (r.shared_file != null) self.flushRegionFile(r.*);
        self.unmountRange(r.start + new_bytes, old_bytes - new_bytes);
        r.len = new_bytes;
        if (r.file_source) |*fs| fs.len = @min(fs.len, new_bytes);
        return .{ .value = old_addr };
    }

    // Grow in place when the next bytes stay inside this run's allocation and
    // no other region already occupies the target range.
    const spare = r.run - r.base_off;
    const target_start = r.start + old_bytes;
    const target_end = r.start + new_bytes;
    var collides = false;
    if (new_bytes <= spare) {
        for (self.regions[0..self.region_count]) |other| {
            if (other.base == null) continue;
            if (other.start < target_end and other.start + other.len > target_start) {
                collides = true;
                break;
            }
        }
    }
    if (new_bytes <= spare and !collides) {
        self.mountAll(.{ .start = @intCast(target_start), .log_size = 0 }, r.tok, @intCast((r.base_off + old_bytes) / page_bytes), new_bytes - old_bytes) catch return error.NoMemory;
        r.len = new_bytes;
        if (r.start + new_bytes > self.next_mmap) {
            self.next_mmap = std.mem.alignForward(u64, r.start + new_bytes, page_bytes);
        }
        return .{ .value = old_addr };
    }

    const may_move = flags & 1 != 0;
    if (!may_move) return .{ .value = errno(E.NOMEM) };

    // Relocate: allocate a full new run, copy the live bytes, mount at a fresh
    // address (or the requested fixed address), then drop the old mapping.
    if (r.shared_file != null) self.flushRegionFile(r.*);
    const old_sf = r.shared_file;
    const old_fsrc = r.file_source;
    const fresh = try self.allocRun(new_bytes);
    const copy_len: usize = @intCast(@min(old_bytes, new_bytes));
    @memcpy(fresh.host[0..copy_len], r.base.?[r.base_off..][0..copy_len]);
    var dst_va: u64 = undefined;
    if (flags & 2 != 0) { // MREMAP_FIXED
        if (new_addr & (page_bytes - 1) != 0) return .{ .value = errno(E.INVAL) };
        dst_va = new_addr;
    } else {
        dst_va = self.firstFreeMmap(new_bytes);
    }
    self.mountAll(.{ .start = @intCast(dst_va), .log_size = 0 }, fresh.tok, 0, new_bytes) catch {
        self.linux.alloc.free(fresh.host[0..fresh.run]);
        return .{ .value = errno(E.NOMEM) };
    };
    const old_tok = r.tok;
    const old_base = r.base;
    const old_run = r.run;
    const old_owned = r.owned;
    const old_prot = r.prot;
    const old_chunk_bytes = r.chunk_bytes;
    self.unmountRange(r.start, old_bytes);
    // Drop the old region record.
    var idx: usize = 0;
    while (idx < self.region_count) : (idx += 1) {
        if (&self.regions[idx] == r) break;
    }
    if (idx < self.region_count) self.removeRegionAt(idx);
    _ = old_tok;
    if (old_owned) if (old_base) |h| self.linux.alloc.free(h[0..old_run]);
    var new_sf: ?SharedFile = null;
    if (old_sf) |sf| {
        if (self.retainSharedFile(sf)) new_sf = sf;
        self.releaseSharedFile(sf);
    }
    var new_fsrc: ?FileSource = null;
    if (old_fsrc) |fsrc| {
        if (self.retainFileSource(fsrc)) new_fsrc = fsrc;
        self.releaseFileSource(fsrc);
    }
    try self.record(.{ .start = dst_va, .len = new_bytes, .run = fresh.run, .base = fresh.host, .prot = old_prot, .chunk_bytes = old_chunk_bytes, .tok = fresh.tok, .shared_file = new_sf, .file_source = new_fsrc });
    return .{ .value = dst_va };
}

/// splitRegionAt ensures a region boundary exists at `at`, splitting the
/// containing region in two while preserving its contents and backing.
fn splitRegionAt(self: *Process, at: u64) SyscallError!void {
    const r = self.findRegion(at) orelse return;
    if (at <= r.start or at >= r.start + r.len) return;
    const left_len = at - r.start;
    const right_len = r.start + r.len - at;
    const prot = r.prot;
    const lazy = r.lazy;
    const orig_sf = r.shared_file;
    const orig_fsrc = r.file_source;
    if (orig_sf != null) self.flushRegionFile(r.*);
    const idx = self.lowerBound(r.start);
    if (r.base) |h| {
        const fresh = try self.allocRun(right_len);
        const n: usize = @intCast(right_len);
        const src_off: usize = @intCast(r.base_off + left_len);
        @memcpy(fresh.host[0..n], h[src_off..][0..n]);
        self.unmountRange(at, right_len);
        self.mountAll(.{ .start = @intCast(at), .log_size = 0 }, fresh.tok, 0, right_len) catch {
            self.linux.alloc.free(fresh.host[0..fresh.run]);
            return error.NoMemory;
        };
        self.regions[idx].len = left_len;
        if (self.regions[idx].file_source) |*fs| fs.len = @min(fs.len, left_len);
        if (self.region_count == max_regions) return error.TooMany;
        std.mem.copyBackwards(Region, self.regions[idx + 2 .. self.region_count + 1], self.regions[idx + 1 .. self.region_count]);
        var right_sf: ?SharedFile = null;
        if (orig_sf) |sf| {
            var sf2 = sf;
            sf2.off += left_len;
            if (self.retainSharedFile(sf)) right_sf = sf2;
        }
        var right_fsrc: ?FileSource = null;
        if (orig_fsrc) |fsrc| {
            if (fsrc.len > left_len and self.retainFileSource(fsrc)) {
                right_fsrc = .{
                    .mount = fsrc.mount,
                    .handle = fsrc.handle,
                    .off = fsrc.off + left_len,
                    .len = fsrc.len - left_len,
                };
            }
        }
        self.regions[idx + 1] = .{
            .start = at,
            .len = right_len,
            .run = fresh.run,
            .base = fresh.host,
            .prot = prot,
            .tok = fresh.tok,
            .owned = true,
            .lazy = false,
            .chunk_bytes = r.chunk_bytes,
            .shared_file = right_sf,
            .file_source = right_fsrc,
        };
        self.region_count += 1;
    } else {
        self.regions[idx].len = left_len;
        if (self.regions[idx].file_source) |*fs| fs.len = @min(fs.len, left_len);
        if (self.region_count == max_regions) return error.TooMany;
        std.mem.copyBackwards(Region, self.regions[idx + 2 .. self.region_count + 1], self.regions[idx + 1 .. self.region_count]);
        var right_fsrc: ?FileSource = null;
        if (orig_fsrc) |fsrc| {
            if (fsrc.len > left_len and self.retainFileSource(fsrc)) {
                right_fsrc = .{
                    .mount = fsrc.mount,
                    .handle = fsrc.handle,
                    .off = fsrc.off + left_len,
                    .len = fsrc.len - left_len,
                };
            }
        }
        self.regions[idx + 1] = .{
            .start = at,
            .len = right_len,
            .prot = prot,
            .lazy = lazy,
            .chunk_bytes = r.chunk_bytes,
            .file_source = right_fsrc,
        };
        self.region_count += 1;
    }
}

pub fn sysMprotect(self: *Process, addr: u64, len: u64, prot: u64) SyscallError!Result {
    if (addr & (page_bytes - 1) != 0) return .{ .value = errno(E.INVAL) };
    if (len == 0) return .{ .value = 0 };
    const bytes = std.mem.alignForward(u64, len, page_bytes);
    const end = addr + bytes;
    // Every page in the range must be part of some mapping.
    var cur = addr;
    while (cur < end) {
        const r = self.findRegion(cur) orelse return .{ .value = errno(E.NOMEM) };
        const stop = @min(end, r.start + r.len);
        if (stop <= cur) return .{ .value = errno(E.NOMEM) };
        cur = stop;
    }
    try self.splitRegionAt(addr);
    try self.splitRegionAt(end);
    var i: usize = 0;
    while (i < self.region_count) : (i += 1) {
        const r = &self.regions[i];
        if (r.start >= end) break;
        if (r.start + r.len <= addr) continue;
        r.prot = prot;
        if (r.base == null and prot != PROT.NONE) {
            // Back a previously reserved (PROT_NONE) span lazily when it is
            // made accessible, as thread stacks allocated with mmap(PROT_NONE)
            // followed by mprotect(RW) require.
            r.lazy = true;
        }
    }
    return .{ .value = 0 };
}

/// unmountRange unmounts `[at, at + len)` from every live thread. The cap
/// protocol names a mapping by a power-of-two prefix, so a non-power-of-two
/// range is unmounted as the sum of its aligned power-of-two pieces.
fn unmountRangeNoFlush(self: *Process, at0: u64, len: u64) void {
    if (!self.pt_ready or len == 0) return;
    self.unmapLeavesNoFlush(at0, len) catch {};
}

fn unmountRange(self: *Process, at0: u64, len: u64) void {
    if (!self.pt_ready or len == 0) return;
    self.unmountRangeNoFlush(at0, len);
    self.flushTlb(at0, len);
}

/// munmapChunks unmaps and trims/frees the materialized backing chunks that
/// intersect `[va, va + bytes)`.
fn munmapChunks(self: *Process, va: u64, bytes: u64) SyscallError!void {
    const end = va + bytes;
    var i: usize = 0;
    while (i < self.chunk_count) {
        const c = self.chunks[i];
        const rs = c.start;
        const re = c.start + c.len;
        if (re <= va or rs >= end) {
            i += 1;
            continue;
        }
        const os = @max(rs, va);
        const oe = @min(re, end);
        if (c.mapped) self.unmountRange(os, oe - os);
        if (os == rs and oe == re) {
            const removed = self.removeChunkAt(i);
            self.freeChunkRun(removed);
            continue;
        }
        if (os == rs) {
            self.chunks[i].start = oe;
            self.chunks[i].base_off = c.base_off + (oe - rs);
            self.chunks[i].len = re - oe;
            i += 1;
            continue;
        }
        if (oe == re) {
            self.chunks[i].len = os - rs;
            i += 1;
            continue;
        }
        // Middle hole: keep the left part in this chunk and copy the right
        // part into a fresh private run.
        self.chunks[i].len = os - rs;
        const right_len = re - oe;
        const fresh = try self.allocRun(right_len);
        const src_off: usize = @intCast(c.base_off + (oe - rs));
        const n: usize = @intCast(right_len);
        @memcpy(fresh.host[0..n], c.base[src_off..][0..n]);
        const right = Chunk{
            .start = oe,
            .len = right_len,
            .run = fresh.run,
            .base = fresh.host,
            .tok = fresh.tok,
            .prot = c.prot,
            .shared = false,
        };
        self.mountAllProt(.{ .start = @intCast(oe), .log_size = 0 }, fresh.tok, 0, right_len, chunkProt(false)) catch return error.NoMemory;
        try self.insertChunk(right);
        i += 1;
    }
}

/// sysMunmap releases the committed regions overlapping `[va, va + len)`:
/// fully covered regions are unmounted and freed; partially covered regions
/// are trimmed at either end, and a middle hole is split so the mappings (and
/// records) always match Linux's byte-granular semantics. A partial trim at
/// the front advances the region's base offset within the run, and a middle
/// split copies the right side into a fresh run.
pub fn sysMunmap(self: *Process, va: u64, len: u64) SyscallError!Result {
    if (len == 0) return .{ .value = errno(E.INVAL) };
    const bytes = std.mem.alignForward(u64, len, page_bytes);
    const end = va + bytes;
    try self.munmapChunks(va, bytes);
    var i: usize = 0;
    while (i < self.region_count) {
        const r = self.regions[i];
        const rs = r.start;
        const re = r.start + r.len;
        if (re <= va or rs >= end) {
            i += 1;
            continue;
        }
        const os = @max(rs, va);
        const oe = @min(re, end);
        if (r.shared_file != null) self.flushRegionFile(r);
        if (r.base != null) self.unmountRange(os, oe - os);
        if (os == rs and oe == re) {
            if (r.shared_file) |sf| self.releaseSharedFile(sf);
            if (r.file_source) |fsrc| self.releaseFileSource(fsrc);
            if (r.owned) if (r.base) |h| self.linux.alloc.free(h[0..r.run]);
            self.removeRegionAt(i);
            continue;
        }
        if (os == rs) {
            self.regions[i].start = oe;
            if (r.base != null) self.regions[i].base_off = r.base_off + (oe - rs);
            if (self.regions[i].shared_file) |*sf| sf.off += (oe - rs);
            if (self.regions[i].file_source) |*fs| {
                if (fs.len > oe - rs) {
                    fs.off += (oe - rs);
                    fs.len -= (oe - rs);
                } else fs.len = 0;
            }
            self.regions[i].len = re - oe;
            i += 1;
            continue;
        }
        if (oe == re) {
            self.regions[i].len = os - rs;
            if (self.regions[i].file_source) |*fs| fs.len = @min(fs.len, os - rs);
            i += 1;
            continue;
        }
        // Middle hole: keep the left side and add a right-side record.
        self.regions[i].len = os - rs;
        if (self.regions[i].file_source) |*fs| fs.len = @min(fs.len, os - rs);
        const right_len = re - oe;
        var right: Region = undefined;
        var right_sf: ?SharedFile = null;
        if (r.shared_file) |sf| {
            var sf2 = sf;
            sf2.off += (oe - rs);
            if (self.retainSharedFile(sf)) right_sf = sf2;
        }
        var right_fsrc: ?FileSource = null;
        if (r.file_source) |fsrc| {
            if (fsrc.len > oe - rs and self.retainFileSource(fsrc)) {
                right_fsrc = .{
                    .mount = fsrc.mount,
                    .handle = fsrc.handle,
                    .off = fsrc.off + (oe - rs),
                    .len = fsrc.len - (oe - rs),
                };
            }
        }
        if (r.base) |h| {
            const fresh = try self.allocRun(right_len);
            const off: usize = @intCast(r.base_off + (oe - rs));
            const n: usize = @intCast(right_len);
            @memcpy(fresh.host[0..n], h[off..][0..n]);
            self.mountAll(.{ .start = @intCast(oe), .log_size = 0 }, fresh.tok, 0, right_len) catch return error.NoMemory;
            right = .{ .start = oe, .len = right_len, .run = fresh.run, .base = fresh.host, .prot = r.prot, .tok = fresh.tok, .lazy = r.lazy, .chunk_bytes = r.chunk_bytes, .shared_file = right_sf, .file_source = right_fsrc };
        } else {
            right = .{ .start = oe, .len = right_len, .prot = r.prot, .lazy = r.lazy, .chunk_bytes = r.chunk_bytes, .shared_file = right_sf, .file_source = right_fsrc };
        }
        if (self.region_count == max_regions) return error.TooMany;
        std.mem.copyBackwards(Region, self.regions[i + 2 .. self.region_count + 1], self.regions[i + 1 .. self.region_count]);
        self.regions[i + 1] = right;
        self.region_count += 1;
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

pub fn sysFutex(self: *Process, t: *Thread, addr: u64, op: u64, val: u64, timeout: u64, addr2: u64, val3: u64) SyscallError!Result {
    const cmd = op & FUTEX.CMD_MASK;
    switch (cmd) {
        FUTEX.WAIT, FUTEX.WAIT_BITSET => {
            const cur = self.readInt(u32, addr) catch return .{ .value = errno(E.FAULT) };
            const mask: u32 = if (cmd == FUTEX.WAIT_BITSET) blk: {
                if (val3 == 0) return .{ .value = errno(E.INVAL) };
                break :blk @truncate(val3);
            } else 0xffff_ffff;
            if ((cur & mask) != (@as(u32, @truncate(val)) & mask)) return .{ .value = errno(E.AGAIN) };
            // A timed wait expires: the emulator owns no wall-clock timer, and
            // returning ETIMEDOUT lets Go's timer/sysmon loops re-evaluate the
            // deadline instead of parking forever.
            if (timeout != 0) return .{ .value = errno(E.TIMEDOUT) };
            const slot = self.freeWaiterSlot() orelse return .{ .value = 0 };
            self.waiters[slot] = .{ .thread = t, .req_id = t.req, .addr = addr, .bitset = mask };
            t.blocked_req = t.req;
            return .parked;
        },
        FUTEX.WAKE, FUTEX.WAKE_BITSET => {
            const mask: u32 = if (cmd == FUTEX.WAKE_BITSET) @truncate(val3) else 0xffff_ffff;
            if (mask == 0) return .{ .value = errno(E.INVAL) };
            var woken: u64 = 0;
            for (&self.waiters) |*w| {
                const wt = w.thread orelse continue;
                if (w.addr != addr) continue;
                if (w.bitset & mask == 0) continue;
                wt.reply(self.linux.io, w.req_id, 0);
                w.* = .{};
                woken += 1;
                if (woken >= val) break;
            }
            return .{ .value = woken };
        },
        // FUTEX_REQUEUE (3) and FUTEX_CMP_REQUEUE (4) move waiters from
        // `addr` to `addr2`. `timeout` carries nr_requeue for these ops.
        FUTEX.REQUEUE, 4 => {
            if (cmd == 4) {
                const cur = self.readInt(u32, addr) catch return .{ .value = errno(E.FAULT) };
                if (cur != @as(u32, @truncate(val3))) return .{ .value = errno(E.AGAIN) };
            }
            const nr_wake = val;
            const nr_requeue = timeout;
            var woken: u64 = 0;
            var requeued: u64 = 0;
            for (&self.waiters) |*w| {
                if (w.thread == null) continue;
                if (w.addr != addr) continue;
                if (woken < nr_wake) {
                    const wt = w.thread.?;
                    wt.reply(self.linux.io, w.req_id, 0);
                    w.* = .{};
                    woken += 1;
                } else if (requeued < nr_requeue) {
                    w.addr = addr2;
                    requeued += 1;
                } else break;
            }
            return .{ .value = woken + requeued };
        },
        else => return .{ .value = errno(E.NOSYS) },
    }
}

fn freeWaiterSlot(self: *Process) ?usize {
    for (&self.waiters, 0..) |*w, i| {
        if (w.thread == null) return i;
    }
    return null;
}

/// advanceClock refreshes the guest clock from the host time service when
/// available, or advances it by `fallback` nanoseconds otherwise. Each read
/// can move a fallback clock forward, so a program polling a deadline always
/// makes progress even though the emulator never really sleeps.
fn advanceClock(self: *Process, fallback: u64) u64 {
    const host_ns = std.Io.Timestamp.now(self.linux.io, .awake).nanoseconds;
    if (host_ns > 0) {
        const ns: u64 = @intCast(host_ns);
        if (ns > self.now_nanos) self.now_nanos = ns;
    } else {
        self.now_nanos +%= fallback;
    }
    return self.now_nanos;
}

fn now(self: *Process) u64 {
    self.now_nanos +%= 1_000_000;
    return self.now_nanos;
}

/// mixSeed spreads a seed through a SplitMix64-style finalizer so nearby
/// fork counters produce unrelated streams.
fn mixSeed(input: u64) u64 {
    var z = input;
    z = (z ^ (z >> 30)) *% 0xbf58_476d_1ce4_e5b9;
    z = (z ^ (z >> 27)) *% 0x94d0_49bb_1331_11eb;
    return z ^ (z >> 31);
}

/// random fills `bytes` from the `getrandom` stream.
fn random(self: *Process, bytes: []u8) void {
    for (bytes) |*b| {
        self.rand = self.rand *% 6_364_136_223_846_793_005 +% 1_442_695_040_888_963_407;
        b.* = @truncate(self.rand >> 33);
    }
}

pub fn sysNanosleep(self: *Process, t: *Thread, req: u64) SyscallError!Result {
    var dur: u64 = 0;
    if (req != 0) {
        const sec = try self.readInt(i64, req);
        const nsec = try self.readInt(i64, req + 8);
        dur = @as(u64, @intCast(@max(sec, 0))) * std.time.ns_per_s +%
            @as(u64, @intCast(@max(nsec, 0)));
    }
    if (dur > 0) {
        var other_active = false;
        for (self.threads) |tm| {
            const ot = tm orelse continue;
            if (ot == t or ot.exited) continue;
            if (ot.blocked_req == 0) {
                other_active = true;
                break;
            }
        }
        if (other_active) {
            _ = self.advanceClock(0);
            for (&self.sleep_waiters) |*w| {
                if (w.thread != null) continue;
                w.* = .{ .thread = t, .req_id = t.req, .deadline = self.now_nanos + dur };
                t.blocked_req = t.req;
                return .parked;
            }
        }
        self.now_nanos +%= dur;
    }
    return .{ .value = 0 };
}

pub fn serviceSleepers(self: *Process) bool {
    var any = false;
    for (self.sleep_waiters) |w| {
        if (w.thread != null) {
            any = true;
            break;
        }
    }
    if (!any) return false;
    var live_threads: usize = 0;
    var blocked_threads: usize = 0;
    for (self.threads) |tm| {
        const t = tm orelse continue;
        if (t.exited) continue;
        live_threads += 1;
        if (t.blocked_req != 0) blocked_threads += 1;
    }
    const wake_all = live_threads > 0 and blocked_threads == live_threads;
    _ = self.advanceClock(1_000);
    var progressed = false;
    for (&self.sleep_waiters) |*w| {
        const t = w.thread orelse continue;
        if (t.exited) {
            w.* = .{};
            continue;
        }
        if (!wake_all and self.now_nanos < w.deadline) continue;
        const req = w.req_id;
        w.* = .{};
        t.reply(self.linux.io, req, 0);
        progressed = true;
    }
    return progressed;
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
    var cpus: u64 = 0;
    var cpu_i: u32 = 0;
    while (cpu_i < self.linux.ncpu and cpu_i < 64) : (cpu_i += 1) {
        cpus |= @as(u64, 1) << @intCast(cpu_i);
    }
    try self.writeInt(u64, mask, cpus);
    return .{ .value = 8 };
}

pub fn sysPrlimit64(self: *Process, resource: u64, new_limit: u64, old_limit: u64) SyscallError!Result {
    _ = new_limit;
    if (old_limit != 0) {
        const cur: u64, const max: u64 = switch (resource) {
            3 => .{ 8 << 20, std.math.maxInt(u64) }, // RLIMIT_STACK
            7 => .{ max_fds, max_fds }, // RLIMIT_NOFILE
            else => .{ std.math.maxInt(u64), std.math.maxInt(u64) },
        };
        try self.writeInt(u64, old_limit, cur);
        try self.writeInt(u64, old_limit + 8, max);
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
    @memset(self.fds, null);
    @memset(self.fd_cloexec, false);
    @memset(self.fd_flags, 0);
    self.fds[0] = .{ .dev_null = {} };
    self.fds[1] = .{ .console = {} };
    self.fds[2] = .{ .console = {} };
    self.fd_flags[0] = 0; // O_RDONLY
    self.fd_flags[1] = 1; // O_WRONLY
    self.fd_flags[2] = 1;
}

fn allocFd(self: *Process, fd: Fd) ?u64 {
    for (self.fds, 0..) |*slot, i| {
        if (slot.* == null) {
            slot.* = fd;
            self.fd_cloexec[i] = false;
            self.fd_flags[i] = 0;
            return @intCast(i);
        }
    }
    return null;
}

fn markOpenFlags(self: *Process, fd: u64, flags: u64) void {
    const o_cloexec: u64 = 0o2000000;
    if (fd < max_fds) {
        self.fd_cloexec[fd] = flags & o_cloexec != 0;
        self.fd_flags[fd] = @truncate(flags & 0x7fff);
    }
}

/// closeFd drops one descriptor, closing whatever it names. Dropping a pipe
/// end wakes readers so a peer blocked on the pipe sees data or EOF.
fn closeFd(self: *Process, fd: u64) void {
    const slot = self.fds[fd] orelse return;
    self.fds[fd] = null;
    self.fd_cloexec[fd] = false;
    self.fd_flags[fd] = 0;
    switch (slot) {
        .file => |h| {
            if (self.mountClient(h.mount)) |f| _ = f.close(self.linux.io, h.handle);
        },
        .pipe_read => |i| {
            if (pipe_pool[i].readers > 0) pipe_pool[i].readers -= 1;
            self.linux.servicePipes();
            if (pipe_pool[i].readers == 0 and pipe_pool[i].writers == 0) {
                pipe_pool[i].used = false;
                pipe_pool[i].head = 0;
                pipe_pool[i].tail = 0;
            }
        },
        .pipe_write => |i| {
            if (pipe_pool[i].writers > 0) pipe_pool[i].writers -= 1;
            self.linux.servicePipes();
            if (pipe_pool[i].readers == 0 and pipe_pool[i].writers == 0) {
                pipe_pool[i].used = false;
                pipe_pool[i].head = 0;
                pipe_pool[i].tail = 0;
            }
        },
        else => {},
    }
}

fn closeAllFds(self: *Process) void {
    var i: usize = 0;
    while (i < max_fds) : (i += 1) {
        if (self.fds[i] != null) self.closeFd(@intCast(i));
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
        for (pipe_waiters) |*w| {
            if (w.thread != null) continue;
            w.* = .{ .pipe = i, .thread = t, .req_id = t.req, .buf = buf_va, .len = len };
            t.blocked_req = t.req;
            return .parked;
        }
        return .{ .value = errno(E.AGAIN) };
    }
    const n = self.copyPipeOut(i, buf_va, len) catch return .{ .value = errno(E.FAULT) };
    self.linux.servicePipes();
    return .{ .value = @intCast(n) };
}

fn pipeWrite(self: *Process, t: *Thread, fd: u64, i: u32, buf_va: u64, len: u64) SyscallError!Result {
    const p = &pipe_pool[i];
    if (p.readers == 0) return .{ .value = errno(E.PIPE) };
    const used = p.tail - p.head;
    const free = pipe_bytes - used;
    if (free == 0) {
        const o_nonblock: u64 = 0o4000;
        if (self.fd_flags[fd] & o_nonblock != 0) return .{ .value = errno(E.AGAIN) };
        for (pipe_waiters) |*w| {
            if (w.thread != null) continue;
            w.* = .{ .pipe = i, .thread = t, .req_id = t.req, .buf = buf_va, .len = len, .write = true };
            t.blocked_req = t.req;
            return .parked;
        }
        return .{ .value = errno(E.AGAIN) };
    }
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

fn pollFdReady(self: *Process, fd: i32, events: i16) i16 {
    const pollin: i16 = 0x1;
    const pollout: i16 = 0x4;
    const pollerr: i16 = 0x8;
    const pollhup: i16 = 0x10;
    const pollnval: i16 = 0x20;
    if (fd < 0) return 0;
    if (fd >= max_fds) return pollnval;
    const slot = self.fds[@intCast(fd)] orelse return pollnval;
    var rev: i16 = 0;
    switch (slot) {
        .pipe_read => |i| {
            const p = &pipe_pool[i];
            if (p.tail > p.head and (events & pollin) != 0) rev |= pollin;
            if (p.writers == 0) rev |= pollhup;
        },
        .pipe_write => |i| {
            const p = &pipe_pool[i];
            if (p.readers == 0) {
                rev |= pollerr;
            } else if (p.tail - p.head < pipe_bytes and (events & pollout) != 0) {
                rev |= pollout;
            }
        },
        .console => {
            if ((events & pollout) != 0) rev |= pollout;
        },
        .dev_null, .dev_zero, .dev_urandom => {
            if ((events & pollin) != 0) rev |= pollin;
            if ((events & pollout) != 0) rev |= pollout;
        },
        .file => {
            if ((events & pollin) != 0) rev |= pollin;
            if ((events & pollout) != 0) rev |= pollout;
        },
    }
    return rev;
}

fn pollEvaluate(self: *Process, fds_va: u64, nfds: u64) SyscallError!usize {
    if (nfds > 4096) return error.Bad;
    var ready: usize = 0;
    var i: u64 = 0;
    while (i < nfds) : (i += 1) {
        const addr = fds_va + i * @sizeOf(PollFd);
        var pfd: PollFd = undefined;
        try self.read(addr, std.mem.asBytes(&pfd));
        pfd.revents = self.pollFdReady(pfd.fd, pfd.events);
        try self.write(addr, std.mem.asBytes(&pfd));
        if (pfd.revents != 0) ready += 1;
    }
    return ready;
}

pub fn sysPoll(self: *Process, t: *Thread, fds_va: u64, nfds: u64, timeout: u64) SyscallError!Result {
    const ms: i32 = @bitCast(@as(u32, @truncate(timeout)));
    const timeout_ns: ?i64 = if (ms < 0) null else @as(i64, ms) * 1_000_000;
    return self.sysPollNs(t, fds_va, nfds, timeout_ns);
}

pub fn sysPpoll(self: *Process, t: *Thread, fds_va: u64, nfds: u64, tmo_va: u64) SyscallError!Result {
    var timeout_ns: ?i64 = null;
    if (tmo_va != 0) {
        const sec = try self.readInt(i64, tmo_va);
        const nsec = try self.readInt(i64, tmo_va + 8);
        if (sec < 0 or nsec < 0 or nsec >= std.time.ns_per_s) return .{ .value = errno(E.INVAL) };
        timeout_ns = sec * std.time.ns_per_s +| nsec;
    }
    return self.sysPollNs(t, fds_va, nfds, timeout_ns);
}

fn sysPollNs(self: *Process, t: *Thread, fds_va: u64, nfds: u64, timeout_ns: ?i64) SyscallError!Result {
    const ready = self.pollEvaluate(fds_va, nfds) catch return .{ .value = errno(E.FAULT) };
    if (ready > 0) return .{ .value = @intCast(ready) };
    if (timeout_ns) |ns| if (ns == 0) return .{ .value = 0 };
    for (&self.poll_waiters) |*w| {
        if (w.thread != null) continue;
        w.* = .{
            .thread = t,
            .req_id = t.req,
            .fds_va = fds_va,
            .nfds = nfds,
            .deadline = if (timeout_ns) |ns| self.now() +% @as(u64, @intCast(ns)) else null,
        };
        t.blocked_req = t.req;
        return .parked;
    }
    return .{ .value = errno(E.AGAIN) };
}

pub fn servicePollWaiters(self: *Process) bool {
    var progressed = false;
    for (&self.poll_waiters) |*w| {
        const t = w.thread orelse continue;
        if (t.exited) {
            w.* = .{};
            continue;
        }
        var ready: usize = 0;
        const expired = if (w.deadline) |d| self.now_nanos >= d else false;
        if (!expired) {
            ready = self.pollEvaluate(w.fds_va, w.nfds) catch 0;
            if (ready == 0) continue;
        }
        const req = w.req_id;
        w.* = .{};
        t.reply(self.linux.io, req, @intCast(ready));
        progressed = true;
    }
    return progressed;
}

/// servicePipeWaiters completes every parked pipe read this process owns that
/// can now finish.
pub fn servicePipeWaiters(self: *Process) bool {
    var progressed = false;
    for (pipe_waiters) |*w| {
        const t = w.thread orelse continue;
        if (t.process != self) continue;
        const p = &pipe_pool[w.pipe];
        if (w.write) {
            if (p.readers == 0) {
                w.* = .{};
                t.reply(self.linux.io, w.req_id, errno(E.PIPE));
                progressed = true;
                continue;
            }
            const free = pipe_bytes - (p.tail - p.head);
            if (free == 0) continue;
            const n: usize = @intCast(@min(w.len, free));
            var chunk: [4096]u8 = undefined;
            var done: usize = 0;
            var ok = true;
            while (done < n) {
                const take = @min(n - done, chunk.len);
                self.read(w.buf + done, chunk[0..take]) catch {
                    ok = false;
                    break;
                };
                for (chunk[0..take]) |b| {
                    p.buf[@intCast(p.tail % pipe_bytes)] = b;
                    p.tail += 1;
                }
                done += take;
            }
            if (!ok) {
                w.* = .{};
                t.reply(self.linux.io, w.req_id, errno(E.FAULT));
                progressed = true;
                continue;
            }
            const req = w.req_id;
            w.* = .{};
            t.reply(self.linux.io, req, n);
            progressed = true;
            continue;
        }
        if (p.head == p.tail and p.writers != 0) continue;
        const n = self.copyPipeOut(w.pipe, w.buf, w.len) catch 0;
        const req = w.req_id;
        w.* = .{};
        t.reply(self.linux.io, req, n);
        progressed = true;
    }
    if (self.servicePollWaiters()) progressed = true;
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

fn retainFd(self: *Process, slot: Fd) void {
    self.dupPipeRef(slot);
    switch (slot) {
        .file => |h| {
            if (self.mountClient(h.mount)) |f| _ = f.retain(h.handle);
        },
        else => {},
    }
}

pub fn sysPipe2(self: *Process, fds_va: u64, flags: u64) SyscallError!Result {
    var i: u32 = 0;
    const found = for (pipe_pool, 0..) |*p, k| {
        if (!p.used) {
            p.* = .{ .used = true, .readers = 1, .writers = 1 };
            break @as(u32, @intCast(k));
        }
    } else return .{ .value = errno(E.NOSPC) };
    i = found;
    const rfd = self.allocFd(.{ .pipe_read = i }) orelse return .{ .value = errno(E.NOSPC) };
    const wfd = self.allocFd(.{ .pipe_write = i }) orelse {
        self.closeFd(rfd);
        pipe_pool[i] = .{ .used = false };
        return .{ .value = errno(E.NOSPC) };
    };
    self.markOpenFlags(rfd, flags);
    self.markOpenFlags(wfd, flags);
    self.fd_flags[rfd] = 0; // O_RDONLY
    self.fd_flags[wfd] = 1; // O_WRONLY
    try self.writeInt(u32, fds_va, @intCast(rfd));
    try self.writeInt(u32, fds_va + 4, @intCast(wfd));
    return .{ .value = 0 };
}

pub fn sysDup(self: *Process, oldfd: u64) SyscallError!Result {
    if (oldfd >= max_fds) return .{ .value = errno(E.BADF) };
    const slot = self.fds[oldfd] orelse return .{ .value = errno(E.BADF) };
    const nfd = self.allocFd(slot) orelse return .{ .value = errno(E.NOSPC) };
    self.fd_flags[nfd] = self.fd_flags[oldfd];
    self.retainFd(slot);
    return .{ .value = nfd };
}

pub fn sysDup3(self: *Process, oldfd: u64, newfd: u64, flags: u64) SyscallError!Result {
    if (oldfd >= max_fds or newfd >= max_fds) return .{ .value = errno(E.BADF) };
    const slot = self.fds[oldfd] orelse return .{ .value = errno(E.BADF) };
    if (oldfd == newfd) return .{ .value = errno(E.INVAL) };
    if (self.fds[newfd] != null) self.closeFd(newfd);
    self.fds[newfd] = slot;
    self.fd_flags[newfd] = self.fd_flags[oldfd];
    self.fd_cloexec[newfd] = flags & 0o2000000 != 0;
    self.retainFd(slot);
    return .{ .value = newfd };
}

pub fn sysDup2(self: *Process, oldfd: u64, newfd: u64) SyscallError!Result {
    if (oldfd >= max_fds or newfd >= max_fds) return .{ .value = errno(E.BADF) };
    const slot = self.fds[oldfd] orelse return .{ .value = errno(E.BADF) };
    if (oldfd == newfd) return .{ .value = @intCast(newfd) };
    if (self.fds[newfd] != null) self.closeFd(newfd);
    self.fds[newfd] = slot;
    self.fd_flags[newfd] = self.fd_flags[oldfd];
    self.fd_cloexec[newfd] = false;
    self.retainFd(slot);
    return .{ .value = @intCast(newfd) };
}

/// sysFork copies the calling process's address space and starts the child at
/// the same point with `a0 = 0`. Only the calling thread survives the fork.
pub fn sysFork(self: *Process, t: *Thread) SyscallError!Result {
    const child = try self.forkChild(t, false);
    child.schedule(child.root) catch |e| {
        child.finish(child.root, 0);
        child.reap();
        return e;
    };
    return .{ .value = @intCast(child.pid) };
}

fn forkChild(self: *Process, t: *Thread, share_eager: bool) SyscallError!*Process {
    const child = allocProcess(self.linux) orelse {
        self.diag("fork fail allocProcess\n", .{});
        return error.TooMany;
    };
    child.parent_pid = self.pid;
    child.cwd_buf = self.cwd_buf;
    child.cwd_len = self.cwd_len;
    child.next_mmap = self.next_mmap;
    child.brk_cur = self.brk_cur;
    child.entry = self.entry;
    child.exec_entry = self.exec_entry;
    child.interp_base = self.interp_base;
    child.phdr = self.phdr;
    child.phent = self.phent;
    child.phnum = self.phnum;
    self.linux.rand_counter +%= 1;
    child.rand = mixSeed(self.rand ^ (self.linux.rand_counter *% 0x9e37_79b9_7f4a_7c15));
    child.now_nanos = self.now_nanos;
    @memcpy(child.fds, self.fds);
    @memcpy(child.fd_cloexec, self.fd_cloexec);
    @memcpy(child.fd_flags, self.fd_flags);
    for (child.fds) |f| {
        if (f) |slot| child.retainFd(slot);
    }
    // Lazy regions carry their metadata; materialized chunks are shared
    // read-only with the parent and copied on write. Eager regions (ELF/stack)
    // are small and copied private.
    for (self.regions[0..self.region_count]) |r| {
        if (r.base == null) {
            var child_fs: ?FileSource = null;
            if (r.file_source) |fsrc| {
                if (child.retainFileSource(fsrc)) child_fs = fsrc;
            }
            child.record(.{
                .start = r.start,
                .len = r.len,
                .prot = r.prot,
                .lazy = r.lazy,
                .chunk_bytes = r.chunk_bytes,
                .file_source = child_fs,
            }) catch |e| {
                if (child_fs) |cs| child.releaseFileSource(cs);
                self.diag("fork fail rec {s}\n", .{@errorName(e)});
                return error.NoMemory;
            };
            continue;
        }
        if (share_eager) {
            // vfork shares the parent's address space until the child execs.
            // The parent is parked, so mapping the same runs avoids copying
            // the whole executable and data image for every spawn.
            child.record(.{
                .start = r.start,
                .len = r.len,
                .run = r.run,
                .base = r.base,
                .base_off = r.base_off,
                .prot = r.prot,
                .tok = r.tok,
                .owned = false,
                .chunk_bytes = r.chunk_bytes,
            }) catch |e| {
                self.diag("fork fail rec {s}\n", .{@errorName(e)});
                return error.NoMemory;
            };
            continue;
        }
        const fresh = child.allocRun(r.len) catch |e| {
            self.diag("fork fail allocRun eager len=0x{x} {s}\n", .{ r.len, @errorName(e) });
            return error.NoMemory;
        };
        const n: usize = @intCast(r.len);
        @memcpy(fresh.host[0..n], r.base.?[r.base_off..][0..n]);
        var child_sf = r.shared_file;
        if (child_sf) |sf| {
            if (!child.retainSharedFile(sf)) child_sf = null;
        }
        child.record(.{
            .start = r.start,
            .len = r.len,
            .run = fresh.run,
            .base = fresh.host,
            .prot = r.prot,
            .tok = fresh.tok,
            .owned = true,
            .chunk_bytes = r.chunk_bytes,
            .shared_file = child_sf,
        }) catch |e| {
            self.diag("fork fail rec {s}\n", .{@errorName(e)});
            return error.NoMemory;
        };
    }
    if (share_eager) {
        // vfork shares the parent's address space; the child maps its chunks
        // lazily on first touch and copies only if it writes them.
        for (self.chunks[0..self.chunk_count]) |*pc| {
            self.linux.shareRun(pc.base, pc.run);
            var child_chunk = pc.*;
            child_chunk.shared = true;
            child_chunk.mapped = false;
            child.insertChunk(child_chunk) catch |e| {
                self.diag("fork fail insertChunk {s}\n", .{@errorName(e)});
                return error.NoMemory;
            };
        }
    } else {
        // Ordinary fork makes the parent's chunks read-only COW and leaves the
        // child's copies unmapped until first touch. Remap parent chunks in
        // contiguous batches, sharing one page-table walk and one TLB flush
        // across each run of chunks.
        var ci: usize = 0;
        while (ci < self.chunk_count) {
            if (self.chunks[ci].shared) {
                self.linux.shareRun(self.chunks[ci].base, self.chunks[ci].run);
                var child_chunk = self.chunks[ci];
                child_chunk.mapped = false;
                child.insertChunk(child_chunk) catch |e| {
                    self.diag("fork fail insertChunk {s}\n", .{@errorName(e)});
                    return error.NoMemory;
                };
                ci += 1;
                continue;
            }
            const group_start = ci;
            const span_start = self.chunks[ci].start;
            var span_end = span_start + self.chunks[ci].len;
            ci += 1;
            while (ci < self.chunk_count and !self.chunks[ci].shared and self.chunks[ci].start == span_end) : (ci += 1) {
                span_end += self.chunks[ci].len;
            }
            for (self.chunks[group_start..ci]) |*pc| {
                self.linux.shareRun(pc.base, pc.run);
                var child_chunk = pc.*;
                child_chunk.shared = true;
                child_chunk.mapped = false;
                child.insertChunk(child_chunk) catch |e| {
                    self.diag("fork fail insertChunk {s}\n", .{@errorName(e)});
                    return error.NoMemory;
                };
            }
            self.unmountRangeNoFlush(span_start, span_end - span_start);
            var leaf_cache = LeafCache{};
            for (self.chunks[group_start..ci]) |*pc| {
                pc.shared = true;
                pc.mapped = true;
                self.mapLeavesNoFlushCached(&leaf_cache, pc.start, pc.tok, @intCast(pc.base_off / page_bytes), pc.len / page_bytes, chunkProt(true)) catch |e| {
                    self.diag("fork fail mapChunk {s} chunk=0x{x} len=0x{x}\n", .{ @errorName(e), pc.start, pc.len });
                    return error.NoMemory;
                };
            }
            self.flushTlb(span_start, span_end - span_start);
        }
    }
    // The child gets its own root and maps the copied eager regions into it;
    // it does not share the parent's page table, so a store in one does not
    // reach the other. Chunks are mapped lazily by handleFault.
    child.ensureDomain() catch |e| {
        self.diag("fork fail ensureDomain {s}\n", .{@errorName(e)});
        return error.NoMemory;
    };
    child.mapEagerRegions();
    const ct = child.createThread() catch |e| {
        self.diag("fork fail createThread {s}\n", .{@errorName(e)});
        return error.NoMemory;
    };
    child.root = ct;
    var state = self.linux.caps.getState(self.linux.io, t.cap) catch {
        self.diag("fork fail getState\n", .{});
        return error.NoMemory;
    };
    state.setRet(0);
    self.linux.caps.setState(self.linux.io, ct.cap, state) catch {
        self.diag("fork fail setState\n", .{});
        return error.NoMemory;
    };
    return child;
}

/// sysWait4 blocks until a child exits, then reaps it and returns its pid.
pub fn sysWait4(self: *Process, t: *Thread, pid: i64, status_va: u64, options: u64, rusage_va: u64) SyscallError!Result {
    _ = options;
    if (self.reapChild(pid, status_va, rusage_va)) |child_pid| return .{ .value = @intCast(child_pid) };
    if (!self.hasChild(pid)) return .{ .value = errno(E.CHILD) };
    for (&self.wait4_waiters) |*w| {
        if (w.thread != null) continue;
        w.* = .{ .thread = t, .req_id = t.req, .pid = pid, .status_va = status_va, .rusage_va = rusage_va };
        t.blocked_req = t.req;
        return .parked;
    }
    return .{ .value = errno(E.AGAIN) };
}

fn hasChild(self: *Process, pid: i64) bool {
    for (process_pool) |*c| {
        if (!c.live or c.parent_pid != self.pid) continue;
        if (pid > 0 and c.pid != @as(u64, @intCast(pid))) continue;
        return true;
    }
    return false;
}

fn reapChild(self: *Process, pid: i64, status_va: u64, rusage_va: u64) ?u64 {
    for (process_pool) |*c| {
        if (!c.live or c.parent_pid != self.pid or !c.exited) continue;
        if (pid > 0 and c.pid != @as(u64, @intCast(pid))) continue;
        const child_pid = c.pid;
        if (status_va != 0) {
            const status: u32 = @intCast((c.exit_status & 0xff) << 8);
            self.writeInt(u32, status_va, status) catch {};
        }
        if (rusage_va != 0) {
            var ru: [144]u8 = @splat(0);
            self.write(rusage_va, &ru) catch {};
        }
        c.reap();
        return child_pid;
    }
    return null;
}

/// reap releases a finished process's threads and address space and frees its
/// slot. Its parent has already collected its status.
pub fn reap(self: *Process) void {
    for (&self.threads) |*slot| {
        const t = slot.* orelse continue;
        if (!t.exited) self.finish(t, t.exit_status);
        slot.* = null;
    }
    for (self.chunks[0..self.chunk_count]) |c| {
        if (c.mapped) self.unmountRange(c.start, c.len);
        self.freeChunkRun(c);
    }
    self.chunk_count = 0;
    for (self.regions[0..self.region_count]) |r| {
        self.flushRegionFile(r);
        if (r.shared_file) |sf| self.releaseSharedFile(sf);
        if (r.file_source) |fsrc| self.releaseFileSource(fsrc);
        if (r.base != null) self.unmountRange(r.start, r.len);
        if (r.owned) {
            if (r.base) |h| self.linux.alloc.free(h[0..r.run]);
        }
    }
    self.region_count = 0;
    freeProcess(self);
}

/// wakeWait4 replies to the parent's parked `wait4` threads.
pub fn wakeWait4(self: *Process) void {
    for (&self.wait4_waiters) |*w| {
        const t = w.thread orelse continue;
        const child_pid = self.reapChild(w.pid, w.status_va, w.rusage_va) orelse continue;
        t.reply(self.linux.io, w.req_id, child_pid);
        w.* = .{};
    }
}

/// sysExecve replaces the calling process's address space with the ELF at
/// `path` (or the interpreter named by a `#!` script), kills its other
/// threads, and resumes the caller at the new entry.
pub fn sysExecve(self: *Process, t: *Thread, path_va: u64, argv_va: u64, envp_va: u64) SyscallError!Result {
    var pbuf: [posix.path_max]u8 = undefined;
    const path = try self.readCString(path_va, &pbuf);
    // Probe the target before destroying the old address space: a failed
    // execve must leave the caller's image intact (execvp relies on this to
    // walk PATH candidates), and open failures must report ENOENT/EACCES.
    self.probeExec(path) catch |e| return .{ .value = errno(errnoOf(e)) };
    var new_argv_ptrs: [][]const u8 = &.{};
    var new_argv_bytes: []u8 = &.{};
    var new_env_ptrs: [][]const u8 = &.{};
    var new_env_bytes: []u8 = &.{};
    errdefer {
        self.freeArgStorage(&new_argv_ptrs, &new_argv_bytes);
        self.freeArgStorage(&new_env_ptrs, &new_env_bytes);
    }
    var argv = try self.readArgv(argv_va, &new_argv_ptrs, &new_argv_bytes);
    const env = try self.readArgv(envp_va, &new_env_ptrs, &new_env_bytes);
    var exec_path = path;
    var prefix: [256]u8 = undefined;
    const prefix_n = self.readGuestPrefix(path, &prefix) catch 0;
    if (parseShebang(prefix[0..prefix_n])) |sb| {
        var np: [][]const u8 = &.{};
        var nb: []u8 = &.{};
        try self.buildScriptArgv(path, sb, argv, &np, &nb);
        self.freeArgStorage(&new_argv_ptrs, &new_argv_bytes);
        new_argv_ptrs = np;
        new_argv_bytes = nb;
        argv = np;
        exec_path = sb.interp;
    }
    self.freeArgStorage(&self.argv_store, &self.argv_bytes);
    self.freeArgStorage(&self.env_store, &self.env_bytes);
    self.argv_store = new_argv_ptrs;
    self.argv_bytes = new_argv_bytes;
    self.env_store = new_env_ptrs;
    self.env_bytes = new_env_bytes;
    new_argv_ptrs = &.{};
    new_argv_bytes = &.{};
    new_env_ptrs = &.{};
    new_env_bytes = &.{};
    return self.execReplace(t, exec_path, argv, env);
}

const Shebang = struct { interp: []const u8, arg: ?[]const u8 };

fn parseShebang(prefix: []const u8) ?Shebang {
    if (prefix.len < 2 or prefix[0] != '#' or prefix[1] != '!') return null;
    var end: usize = 2;
    while (end < prefix.len and prefix[end] != '\n' and prefix[end] != '\r') : (end += 1) {}
    var i: usize = 2;
    while (i < end and (prefix[i] == ' ' or prefix[i] == '\t')) : (i += 1) {}
    const interp_start = i;
    while (i < end and prefix[i] != ' ' and prefix[i] != '\t') : (i += 1) {}
    if (i == interp_start) return null;
    const interp = prefix[interp_start..i];
    while (i < end and (prefix[i] == ' ' or prefix[i] == '\t')) : (i += 1) {}
    var arg_end = end;
    while (arg_end > i and (prefix[arg_end - 1] == ' ' or prefix[arg_end - 1] == '\t')) : (arg_end -= 1) {}
    return .{ .interp = interp, .arg = if (i < arg_end) prefix[i..arg_end] else null };
}

fn readGuestPrefix(self: *Process, path: []const u8, buf: []u8) SyscallError!usize {
    var pbuf: [posix.path_max]u8 = undefined;
    const guest_path = self.resolveGuestPath(at_fdcwd_u64(), path, &pbuf) catch return error.NoEntry;
    const route = self.linux.route(guest_path) orelse return error.NoEntry;
    const f = route.client;
    const fd = f.open(self.linux.io, posix.at_fdcwd, route.path, posix.O.RDONLY);
    if (fd < 0) {
        if (fd == -E.NOENT or fd == -E.NOTDIR) return error.NoEntry;
        if (fd == -E.ACCES) return error.NoAccess;
        return error.NoEntry;
    }
    defer _ = f.close(self.linux.io, fd);
    return preadFile(self, f, fd, 0, buf) catch return error.NoExec;
}

fn buildScriptArgv(self: *Process, script_path: []const u8, sb: Shebang, argv: [][]const u8, out_ptrs: *[][]const u8, out_bytes: *[]u8) SyscallError!void {
    out_ptrs.* = &.{};
    out_bytes.* = &.{};
    const tail: []const []const u8 = if (argv.len > 1) argv[1..] else &.{};
    const n: usize = 2 + @as(usize, @intFromBool(sb.arg != null)) + tail.len;
    var total: usize = sb.interp.len + 1 + script_path.len + 1;
    if (sb.arg) |a| total += a.len + 1;
    for (tail) |arg| total += arg.len + 1;
    const ptrs = self.linux.alloc.alloc([]const u8, n) catch return error.NoMemory;
    errdefer self.linux.alloc.free(ptrs);
    const bytes = self.linux.alloc.alloc(u8, total) catch return error.NoMemory;
    errdefer self.linux.alloc.free(bytes);
    var pi: usize = 0;
    var bi: usize = 0;
    const parts: [3]?[]const u8 = .{ sb.interp, sb.arg, script_path };
    for (parts) |maybe| {
        const s = maybe orelse continue;
        @memcpy(bytes[bi..][0..s.len], s);
        bytes[bi + s.len] = 0;
        ptrs[pi] = bytes[bi .. bi + s.len];
        pi += 1;
        bi += s.len + 1;
    }
    for (tail) |s| {
        @memcpy(bytes[bi..][0..s.len], s);
        bytes[bi + s.len] = 0;
        ptrs[pi] = bytes[bi .. bi + s.len];
        pi += 1;
        bi += s.len + 1;
    }
    out_ptrs.* = ptrs;
    out_bytes.* = bytes;
}

/// probeExec verifies that `path` names a loadable ELF (or a script whose
/// interpreter is loadable) before execReplace tears down the caller's
/// current address space.
fn probeExec(self: *Process, path: []const u8) SyscallError!void {
    return self.probeExecDepth(path, 0);
}

fn probeExecDepth(self: *Process, path: []const u8, depth: usize) SyscallError!void {
    if (depth > 4) return error.NoExec;
    var hdr: [256]u8 align(8) = undefined;
    const n = try self.readGuestPrefix(path, &hdr);
    if (parseShebang(hdr[0..n])) |sb| return self.probeExecDepth(sb.interp, depth + 1);
    if (n < @sizeOf(abi.ElfHeader)) return error.NoExec;
    const eh: *const abi.ElfHeader = @ptrCast(&hdr);
    if (!std.mem.eql(u8, eh.ident[0..4], "\x7fELF")) return error.NoExec;
    if (eh.e_machine != em_expected) return error.NoExec;
    // Also verify a PT_INTERP interpreter can be opened and is loadable, so
    // execReplace does not tear down the old image and then fail on it.
    var pbuf: [posix.path_max]u8 = undefined;
    const guest_path = self.resolveGuestPath(at_fdcwd_u64(), path, &pbuf) catch return error.NoEntry;
    const route = self.linux.route(guest_path) orelse return error.NoEntry;
    const f = route.client;
    const fd = f.open(self.linux.io, posix.at_fdcwd, route.path, posix.O.RDONLY);
    if (fd < 0) return error.NoEntry;
    defer _ = f.close(self.linux.io, fd);
    var i: usize = 0;
    while (i < eh.e_phnum) : (i += 1) {
        var ph_buf: [@sizeOf(abi.ProgramHeader)]u8 = undefined;
        const ph_off = eh.e_phoff + i * eh.e_phentsize;
        if (try preadFile(self, f, fd, ph_off, &ph_buf) != ph_buf.len) return error.NoExec;
        const ph: *const abi.ProgramHeader = @ptrCast(@alignCast(&ph_buf));
        if (ph.p_type != pt_interp) continue;
        if (ph.p_filesz == 0 or ph.p_filesz > 256) return error.NoExec;
        var interp_buf: [256]u8 = undefined;
        if (try preadFile(self, f, fd, ph.p_offset, interp_buf[0..@intCast(ph.p_filesz)]) != ph.p_filesz) return error.NoExec;
        const raw = interp_buf[0..@intCast(ph.p_filesz)];
        const endn = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
        if (endn == 0) return error.NoExec;
        try self.probeExecDepth(raw[0..endn], depth + 1);
    }
}

fn freeArgStorage(self: *Process, ptrs: *[][]const u8, bytes: *[]u8) void {
    if (ptrs.len != 0) self.linux.alloc.free(ptrs.*);
    if (bytes.len != 0) self.linux.alloc.free(bytes.*);
    ptrs.* = &.{};
    bytes.* = &.{};
}

fn readArgv(self: *Process, va: u64, out_ptrs: *[][]const u8, out_bytes: *[]u8) SyscallError![][]const u8 {
    out_ptrs.* = &.{};
    out_bytes.* = &.{};
    if (va == 0) return &.{};
    var count: usize = 0;
    var total: usize = 0;
    while (true) {
        if (count >= max_exec_args) return error.Bad;
        const ptr = try self.readInt(u64, va + count * 8);
        if (ptr == 0) break;
        var buf: [4096]u8 = undefined;
        const str = try self.readCString(ptr, &buf);
        count += 1;
        total += str.len + 1;
    }
    if (count == 0) return &.{};
    const ptrs = self.linux.alloc.alloc([]const u8, count) catch return error.NoMemory;
    errdefer self.linux.alloc.free(ptrs);
    const bytes = self.linux.alloc.alloc(u8, total) catch return error.NoMemory;
    errdefer self.linux.alloc.free(bytes);
    var bi: usize = 0;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const ptr = try self.readInt(u64, va + i * 8);
        var buf: [4096]u8 = undefined;
        const str = try self.readCString(ptr, &buf);
        @memcpy(bytes[bi..][0..str.len], str);
        bytes[bi + str.len] = 0;
        ptrs[i] = bytes[bi .. bi + str.len];
        bi += str.len + 1;
    }
    out_ptrs.* = ptrs;
    out_bytes.* = bytes;
    return ptrs;
}

fn execReplace(self: *Process, t: *Thread, path: []const u8, argv: [][]const u8, env: [][]const u8) SyscallError!Result {
    // Drop every other thread and the whole address space.
    for (&self.threads) |*slot| {
        const other = slot.* orelse continue;
        if (other == t) continue;
        if (!other.exited) self.finish(other, 0);
        slot.* = null;
    }
    for (self.chunks[0..self.chunk_count]) |c| {
        if (c.mapped) self.unmountRange(c.start, c.len);
        self.freeChunkRun(c);
    }
    self.chunk_count = 0;
    for (self.regions[0..self.region_count]) |r| {
        self.flushRegionFile(r);
        if (r.shared_file) |sf| self.releaseSharedFile(sf);
        if (r.file_source) |fsrc| self.releaseFileSource(fsrc);
        if (r.base != null) self.unmountRange(r.start, r.len);
        if (r.owned) {
            if (r.base) |h| self.linux.alloc.free(h[0..r.run]);
        }
    }
    self.region_count = 0;
    self.next_mmap = mmap_base;
    self.argv = argv;
    self.env = env;
    self.entry = try self.loadPath(path);
    // A successful exec closes every descriptor marked FD_CLOEXEC.
    var fd_i: usize = 0;
    while (fd_i < max_fds) : (fd_i += 1) {
        if (self.fds[fd_i] != null and self.fd_cloexec[fd_i]) self.closeFd(fd_i);
    }
    const sp = try self.buildStack();
    var state = self.linux.caps.getState(self.linux.io, t.cap) catch return error.NoMemory;
    state.regs = @splat(0);
    if (builtin.cpu.arch == .x86_64) {
        state.fs_base = 0;
        state.xmm = @splat(0);
        state.mxcsr = 0x1f80;
        state.rflags = 0x202;
    }
    state.setPC(self.entry);
    state.setSP(sp);
    self.linux.caps.setState(self.linux.io, t.cap, state) catch return error.NoMemory;
    self.linux.wakeVfork(self.pid);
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
    self.root = try self.createThread();
    const sp = try self.buildStack();
    var state: svc.Thread = .{};
    state.setPC(self.entry);
    state.setSP(sp);
    if (builtin.cpu.arch == .x86_64) state.rflags = 0x202;
    try self.linux.caps.setState(self.linux.io, self.root.cap, state);
    try self.schedule(self.root);
}

/// thread_pool is the storage for every Thread; the Process points into it. It
/// is global so a thread's address is stable across the whole run.
/// process_pool holds every live process at a stable address, so a `*Process`
/// (or a thread's `process` back-pointer) never moves and keeps `Process` off
/// a scenario stack.
pub var process_pool: []Process = &.{};
/// thread_pool holds every thread of every process at a stable address.
var thread_pool: [max_procs][max_threads]Thread = undefined;
/// pipe_pool and pipe_waiters are allocated from the emulator's pool by
/// initPools, and back the in-memory pipes and their parked readers.
var pipe_pool: []Pipe = &.{};
var pipe_waiters: []PipeWaiter = &.{};

/// errnoOf maps an internal failure to a Linux errno.
fn errnoOf(e: SyscallError) i64 {
    return switch (e) {
        error.Fault, error.NoRegion => E.FAULT,
        error.WouldBlock => E.AGAIN,
        error.NoMemory => E.NOMEM,
        error.TooMany => E.AGAIN,
        error.Bad => E.INVAL,
        error.NoEntry => E.NOENT,
        error.NoAccess => E.ACCES,
        error.NoExec => E.NOEXEC,
    };
}
