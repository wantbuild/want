//! linuxemu runs a Linux/RISC-V program on top of dnu.
//!
//! It is an ordinary dnu user-space program. It creates one dnu environment for
//! the Linux program (and one per Linux thread), loads the program's ELF into
//! that environment, builds the Linux process stack, and gives the environment
//! a forwarded-ecall queue. The Linux program is ABI-agnostic: it does a plain
//! `ecall` and never knows it is being emulated. The kernel captures the call
//! and forwards it to this process, which decodes it as a Linux syscall,
//! performs it against the shared address space, and returns the result.
//!
//! The address space is shared, not copied: every page this process maps for the
//! guest is a capability over the process's own pages, mounted at the guest's
//! virtual address. A syscall that reads or writes guest memory (`write`,
//! `clock_gettime`, ...) just reads or writes the process's own mapping. A
//! thread is a second dnu environment over the same pages, so `clone`
//! (`CLONE_VM`) is a `mount` of every live region into the new environment.
//!
//! Scope: enough of Linux to bring up a statically linked Go program. There is
//! no real file system (paths answer `ENOENT`), no networking, and no signal
//! delivery (handlers are recorded and `tgkill` succeeds, but nothing is
//! raised). `PROT_NONE` reservations are tracked lazily and only backed when
//! they are committed.
//!
//! `Linux` is the emulator's state; `Process` is the guest it is running and
//! `Thread` is one task in it. A program builds the `Linux` on its stack and
//! calls `run` with the image.

const std = @import("std");
const user = @import("dnu/user");
const svc = @import("dnu/svc");
const cap = svc.cap;
const kernel = svc.kernel;
const pagetable = svc.pagetable;

/// max_wait_for is how many live guest tasks the emulator tracks with
/// asynchronous waitFor requests at once. The capability client's in-flight
/// table has cap.client_inflight_capacity slots; leave headroom for the
/// synchronous capability calls the emulator makes alongside them.
const max_wait_for = kernel.client_inflight_capacity - 32;

/// max_compute_bookings bounds guest compute-slot bookings. Every core can be
/// split into up to 63 pieces at the kernel's minimum slice size, so eight
/// cores yield 504 slots; leave a little headroom.
const max_compute_bookings = 512;

/// posix is the path/descriptor filesystem the guest's file syscalls go to,
/// built on the virtio-fs FUSE protocol. It lives in `dnu/svc` and is
/// re-exported here so a linuxemu user keeps naming it through this module.
pub const posix = svc.posix;

/// Process is the one emulated process, and Thread is one task in it.
pub const Process = @import("Process.zig");

/// default_seed is the deterministic seed a caller with no entropy source
/// starts the guest's `getrandom` stream from.
pub const default_seed: u64 = 0x9e37_79b9_7f4a_7c15;

/// seedFromEntropy folds 32 bytes of entropy into the 64-bit seed the guest's
/// `getrandom` stream takes. The LCG only carries 64 bits, so XORing the four
/// words keeps the whole value in play.
pub fn seedFromEntropy(entropy: [32]u8) u64 {
    const words: [4]u64 = @bitCast(entropy);
    return words[0] ^ words[1] ^ words[2] ^ words[3];
}

/// seedFromIo draws 32 bytes from a `std.Io` random service and folds them into
/// the guest's seed. It is how a scenario host, which was handed a
/// `user.Config` rather than the boot handoff, seeds the guest from the entropy
/// service its parent hosts. A missing service falls back to `default_seed`.
pub fn seedFromIo(io: std.Io) u64 {
    var entropy: [32]u8 = @splat(0);
    std.Io.randomSecure(io, &entropy) catch return default_seed;
    return seedFromEntropy(entropy);
}
pub const Thread = Process.Thread;

/// FsMount is one filesystem served to the guest at a path prefix. The
/// mount table lives on `Linux`; the root mount has an empty prefix and
/// longer prefixes take precedence over shorter ones.
pub const FsMount = struct {
    /// prefix is the normalized guest path prefix ("" for the root, or
    /// "/out" with no trailing slash).
    prefix: []const u8,
    client: *posix.Client,
};

/// FsRoute is the client and client-relative path serving a guest path.
pub const FsRoute = struct {
    mount: u16,
    client: *posix.Client,
    path: []const u8,
};

/// Linux is one emulator instance and the state it runs on. A dnu guest program
/// is a single task, so a program builds exactly one of these on its stack and
/// hands it an image to run.
///
/// The host resources (`caps`, `io`, `alloc`, `console`) are what the emulator
/// uses to reach dnu: the capability client creates the guest's environments,
/// mints and mounts their memory, and schedules them; the allocator backs those
/// pages; the console is where guest output goes. The `root` process is the
/// guest itself, spawned by `run`.
pub const Linux = struct {
    /// Config is the emulator's environment configuration: how large each
    /// thread's forwarded-ecall queue is. A program supplies it, so the
    /// emulator hardcodes no environment state.
    pub const Config = struct {
        /// req_queue_len and resp_queue_len size each thread's forwarded-ecall
        /// queue: the emulator's own memory the kernel writes a guest's ecalls
        /// to.
        req_queue_len: u32 = 16,
        resp_queue_len: u32 = 16,
        /// seed initializes the guest's `getrandom` stream. A caller with real
        /// entropy (the sandbox root, from the boot handoff; a scenario host,
        /// from the entropy service its parent translated that handoff into)
        /// passes a value derived from it; the default is the deterministic
        /// seed the guests have always used.
        seed: u64 = default_seed,
    };

    /// caps is the capability client the emulator uses to talk to the kernel:
    /// it creates the guest's environments, mints and mounts their memory, and
    /// schedules them.
    caps: *kernel.Client,
    /// io is the dnu I/O interface the emulator runs on.
    io: std.Io,
    /// alloc backs the guest's host pages: every page the guest sees is a
    /// capability over a slice of this allocator's memory.
    alloc: std.mem.Allocator,
    /// console is where the guest's stdout and stderr go; null discards them.
    console: ?*std.Io.Writer,
    /// console_sync, when set, appends new console bytes to a host file while
    /// the emulator is still running, so output survives a long build.
    console_sync: ?*const fn (ctx: ?*anyopaque, data: []const u8) void = null,
    console_sync_ctx: ?*anyopaque = null,
    console_synced: usize = 0,
    wait_outstanding: usize = 0,
    /// compute_slots holds disjoint slices of the emulator's compute rounds.
    /// Slot 0 is left for the emulator itself; guest slots are redistributed
    /// evenly among the guest threads assigned to each core.
    compute_slots: []cap.Cap.Token = &.{},
    /// compute_slot_cores is the core each compute_slots entry belongs to.
    compute_slot_cores: []u8 = &.{},
    /// compute_slot_owners is the booking index currently scheduled on each
    /// compute slot, or 0 while the slot is free.
    compute_slot_owners: []u16 = &.{},
    /// compute_bookings tracks the guest threads taking part in the round.
    compute_bookings: [max_compute_bookings]ComputeBooking = @splat(.{}),
    compute_ready: bool = false,
    /// fs is the filesystem client the guest's file syscalls go to, or null
    /// when no filesystem was mounted (paths then answer `ENOENT`). It is the
    /// legacy single-mount root; `fs_mounts`, when present, is the mount table.
    fs: ?*posix.Client = null,
    /// fs_mounts maps guest path prefixes to filesystem clients. A path is
    /// served by the longest matching prefix; the empty prefix is the root.
    fs_mounts: []const FsMount = &.{},
    /// config is the environment configuration the emulator was given.
    config: Config,
    /// compute_tokens are the per-core full compute slices the boot handed the
    /// emulator. They are split so guest threads can run on every core;
    /// empty falls back to the caller's current slice.
    compute_tokens: []const cap.Cap.Token = &.{},
    /// ncpu is the number of guest CPUs reflected by sched_getaffinity.
    ncpu: u32 = 1,
    /// next_pid numbers Linux processes across the emulator; pid 1 is the
    /// process the emulator started.
    next_pid: u64 = 0,
    /// rand_counter distinguishes each forked process's random stream.
    rand_counter: u64 = 0,
    /// guest_path is where the guest ELF sits in the mounted filesystem. The
    /// emulator answers `/proc/self/exe` (open and readlink) with it, so a
    /// program that looks up its own executable finds a real path.
    guest_path: []const u8 = &.{},
    /// workdir is the initial working directory of the guest process.
    workdir: []const u8 = "/",
    /// shared_root lets the first guest process map into the emulator's own
    /// page-table root, avoiding CR3 switches and TLB flushes per syscall.
    shared_root: bool = false,
    /// own is the capability naming this emulator process, cached from
    /// `whoami`. It is how the emulator drops a mapping from its own space.
    own: ?cap.Cap.Token = null,
    /// own_table is the page table of the emulator's own space, built lazily
    /// from its root. Unmounting never allocates nodes, so it needs no pools:
    /// it is only used to drop the emulator's own mappings (the pages it hands
    /// the kernel, for instance).
    own_table: ?pagetable.PageTable = null,
    /// run_refs tracks host runs shared across forked processes.
    run_refs: std.AutoHashMapUnmanaged(usize, u32) = .empty,

    /// init builds the emulator's host state from the services a dnu program
    /// was given. The caller owns the environment: it turns the queue addresses
    /// it knows into these clients (`user.entrypoint(options)` does exactly
    /// that) and passes the result in, so the emulator itself names no
    /// environment. It does not spawn the guest: `run` fills in `root` and runs
    /// it.
    pub fn init(
        caps: *kernel.Client,
        io: std.Io,
        alloc: std.mem.Allocator,
        console: ?*std.Io.Writer,
        fs_client: ?*posix.Client,
        config: Config,
    ) Linux {
        return .{
            .caps = caps,
            .io = io,
            .alloc = alloc,
            .console = console,
            .fs = fs_client,
            .config = config,
        };
    }

    /// runCapture spawns the root process, loads `image`, and services the
    /// guest's ecalls until it exits, returning the guest's status. `argv` and
    /// `env` are laid out on the guest's initial stack. It is `run` without the
    /// exit, so a caller can flush a captured console first.
    pub fn runCapture(self: *Linux, image: []const u8, argv: []const []const u8, env: []const []const u8) !u64 {
        try Process.initPools(self);
        const root = Process.allocProcess(self) orelse return error.OutOfMemory;
        root.rand = self.config.seed;
        root.setInitialCwd(self.workdir);
        return root.run(image, argv, env);
    }

    /// runPath is `runCapture` for a guest ELF named by a filesystem path: the
    /// emulator reads the image through its filesystem client instead of being
    /// handed the bytes, so a multi-hundred-MiB compiler is never held twice.
    pub fn runPath(self: *Linux, path: []const u8, argv: []const []const u8, env: []const []const u8) !u64 {
        try Process.initPools(self);
        const root = Process.allocProcess(self) orelse return error.OutOfMemory;
        root.rand = self.config.seed;
        root.setInitialCwd(self.workdir);
        return root.runPath(path, argv, env);
    }

    const ComputeBooking = struct {
        owner: cap.Cap.Token = @splat(0),
        core: u8 = 0,
        active: bool = false,
    };

    fn splitFullSlice(self: *Linux, full: cap.Cap.Token, slice_len: u64, count: usize, out: []cap.Cap.Token) bool {
        var remainder = full;
        var i: usize = 0;
        while (i + 1 < count) : (i += 1) {
            const b0 = slice_len * i / count;
            const b1 = slice_len * (i + 1) / count;
            const cut: u32 = @intCast(b1 - b0);
            if (cut == 0) return false;
            const parts = self.caps.split_compute(self.io, remainder, cut) catch return false;
            out[i] = parts[0];
            remainder = parts[1];
        }
        out[count - 1] = remainder;
        return true;
    }

    fn ensureComputeSlots(self: *Linux) bool {
        if (self.compute_ready) return true;
        // Each slice must carry enough units for the kernel's minimum slot
        // budget (1% of a full round at the default config); 4 of the 256
        // slots is ~1.5% of a round, so split no further than that.
        const min_slice_units: u64 = 4;
        const total: u64 = @intCast(cap.ThreadSlice.all().len);
        if (self.compute_tokens.len == 0) {
            // The boot scheduled the emulator on core 0, so its own slice is
            // read back from there, plaintext and capability together.
            const me = self.caps.whoami(self.io) catch return false;
            const found = self.caps.getComputeByCore(self.io, me.cap, 0, 0, std.math.maxInt(u32)) catch return false;
            const full = found.cap;
            const full_len: u64 = found.slice.len;
            const slot_count: usize = @intCast(@min(@as(u64, 64), @as(u64, full_len) / min_slice_units));
            if (slot_count < 2) return false;
            const slots = self.alloc.alloc(cap.Cap.Token, slot_count) catch return false;
            if (!self.splitFullSlice(full, full_len, slot_count, slots)) {
                self.alloc.free(slots);
                return false;
            }
            return self.installComputeSlots(slots, null);
        }
        const ncores: usize = self.compute_tokens.len;
        const max_slices: usize = @intCast(total / min_slice_units);
        const per_core: usize = @min(max_slices, @min(max_compute_bookings / ncores, 63));
        if (per_core < 2 or ncores * per_core > max_compute_bookings) return false;
        const slots = self.alloc.alloc(cap.Cap.Token, ncores * per_core) catch return false;
        const parts = self.alloc.alloc(cap.Cap.Token, ncores * per_core) catch {
            self.alloc.free(slots);
            return false;
        };
        defer self.alloc.free(parts);
        var core_i: usize = 0;
        while (core_i < ncores) : (core_i += 1) {
            if (!self.splitFullSlice(self.compute_tokens[core_i], total, per_core, parts[core_i * per_core .. core_i * per_core + per_core])) {
                self.alloc.free(slots);
                return false;
            }
        }
        // Slot 0 is the emulator's core-0 slice. Interleave the other cores'
        // slices one per round so successive guest threads spread across the
        // available cores instead of all sharing core 0; core 0's remaining
        // slices come last. Guest slots are assigned by rebalanceCore.
        const cores = self.alloc.alloc(u8, ncores * per_core) catch {
            self.alloc.free(slots);
            return false;
        };
        var out_i: usize = 0;
        slots[out_i] = parts[0];
        cores[out_i] = 0;
        out_i += 1;
        var round: usize = 0;
        while (round < per_core) : (round += 1) {
            core_i = 1;
            while (core_i < ncores) : (core_i += 1) {
                slots[out_i] = parts[core_i * per_core + round];
                cores[out_i] = @intCast(core_i);
                out_i += 1;
            }
        }
        round = 1;
        while (round < per_core) : (round += 1) {
            slots[out_i] = parts[round];
            cores[out_i] = 0;
            out_i += 1;
        }
        return self.installComputeSlots(slots, cores);
    }

    fn installComputeSlots(self: *Linux, slots: []cap.Cap.Token, cores_in: ?[]u8) bool {
        const cores = cores_in orelse blk: {
            const c = self.alloc.alloc(u8, slots.len) catch {
                self.alloc.free(slots);
                return false;
            };
            @memset(c, 0);
            break :blk c;
        };
        const owners = self.alloc.alloc(u16, slots.len) catch {
            self.alloc.free(cores);
            self.alloc.free(slots);
            return false;
        };
        @memset(owners, 0);
        self.compute_slots = slots;
        self.compute_slot_cores = cores;
        self.compute_slot_owners = owners;
        self.compute_bookings = @splat(.{});
        self.compute_ready = true;
        return true;
    }

    fn rebalanceCore(self: *Linux, core: u8) !void {
        var active: [max_compute_bookings]usize = undefined;
        var n: usize = 0;
        for (1..self.compute_bookings.len) |i| {
            const b = self.compute_bookings[i];
            if (b.active and b.core == core) {
                active[n] = i;
                n += 1;
            }
        }
        var guest_slots: [max_compute_bookings]usize = undefined;
        var m: usize = 0;
        for (self.compute_slot_cores, 0..) |sc, si| {
            if (si == 0) continue;
            if (sc == core) {
                guest_slots[m] = si;
                m += 1;
            }
        }
        if (m == 0) return;
        if (n == 0) {
            for (guest_slots[0..m]) |si| self.compute_slot_owners[si] = 0;
            return;
        }
        // Give each active thread a contiguous runs of slots, preserving
        // existing assignments where the split is unchanged.
        for (guest_slots[0..m], 0..) |si, k| {
            const group = k * n / m;
            const target = active[group];
            if (self.compute_slot_owners[si] == @as(u16, @intCast(target))) continue;
            try self.caps.schedSet(self.io, self.compute_slots[si], self.compute_bookings[target].owner);
            self.compute_slot_owners[si] = @intCast(target);
        }
    }

    /// acquireComputeSlot binds a guest thread to the least-loaded core and
    /// shares that core's compute slices evenly among its guest threads.
    pub fn acquireComputeSlot(self: *Linux, owner: cap.Cap.Token) ?usize {
        if (!self.ensureComputeSlots()) return null;
        var counts: [64]u16 = @splat(0);
        for (self.compute_bookings) |b| {
            if (b.active) counts[b.core] += 1;
        }
        var caps_per_core: [64]u16 = @splat(0);
        for (self.compute_slot_cores, 0..) |sc, si| {
            if (si != 0) caps_per_core[sc] += 1;
        }
        var best_core: ?u8 = null;
        var best_count: u16 = std.math.maxInt(u16);
        var c: usize = 0;
        while (c < 64) : (c += 1) {
            if (caps_per_core[c] == 0 or counts[c] >= caps_per_core[c]) continue;
            if (counts[c] < best_count) {
                best_count = counts[c];
                best_core = @intCast(c);
            }
        }
        const core = best_core orelse return null;
        var index: usize = 1;
        while (index < self.compute_bookings.len) : (index += 1) {
            if (!self.compute_bookings[index].active) break;
        }
        if (index >= self.compute_bookings.len) return null;
        self.compute_bookings[index] = .{ .owner = owner, .core = core, .active = true };
        self.rebalanceCore(core) catch |e| {
            self.compute_bookings[index] = .{};
            if (self.console) |w| w.print("linuxemu: sched_set fail {s}\n", .{@errorName(e)}) catch {};
            return null;
        };
        return index;
    }

    pub fn releaseComputeSlot(self: *Linux, index: usize) void {
        if (index == 0 or index >= self.compute_bookings.len) return;
        const b = self.compute_bookings[index];
        if (!b.active) return;
        self.compute_bookings[index] = .{};
        self.rebalanceCore(b.core) catch {};
    }

    /// ownTable returns the page table of the emulator's own space, building
    /// it from the root on first use.
    pub fn ownTable(self: *Linux) ?*pagetable.PageTable {
        if (self.own_table == null) {
            const me = self.ownIdentity() orelse return null;
            const root = self.caps.getRoot(self.io, me) catch return null;
            self.own_table = pagetable.PageTable.init(&self.caps.page_table, self.io, root, 4);
        }
        return &self.own_table.?;
    }

    /// ownIdentity returns the capability naming this emulator process,
    /// asking `whoami` once and caching it.
    pub fn ownIdentity(self: *Linux) ?cap.Cap.Token {
        if (self.own) |t| return t;
        const who = self.caps.whoami(self.io) catch return null;
        self.own = who.cap;
        return self.own;
    }

    /// route returns the client and client-relative path serving `path`.
    /// The path is an absolute normalized guest path; matching is by longest
    /// prefix, with the empty prefix as the root mount. The returned path is
    /// either a suffix of `path` or "/".
    pub fn route(self: *const Linux, path: []const u8) ?FsRoute {
        if (self.fs_mounts.len == 0) {
            const f = self.fs orelse return null;
            return .{ .mount = 0, .client = f, .path = path };
        }
        var best: ?FsRoute = null;
        var best_len: usize = 0;
        for (self.fs_mounts, 0..) |m, i| {
            const matched: usize = if (m.prefix.len == 0)
                0
            else if (path.len < m.prefix.len or !std.mem.startsWith(u8, path, m.prefix))
                continue
            else if (path.len == m.prefix.len)
                m.prefix.len
            else if (path[m.prefix.len] == '/')
                m.prefix.len
            else
                continue;
            if (best == null or matched > best_len) {
                const rel: []const u8 = if (m.prefix.len == 0)
                    path
                else if (path.len == m.prefix.len)
                    "/"
                else
                    path[m.prefix.len..];
                best = .{ .mount = @intCast(i), .client = m.client, .path = rel };
                best_len = matched;
            }
        }
        return best;
    }

    /// shareRun registers one more owner for a host run shared by fork.
    pub fn shareRun(self: *Linux, base: [*]u8, bytes: u64) void {
        _ = bytes;
        const key = @intFromPtr(base);
        if (self.run_refs.getPtr(key)) |count| {
            count.* += 1;
        } else {
            self.run_refs.put(self.alloc, key, 2) catch {};
        }
    }

    /// releaseSharedRun drops one owner of a shared host run and frees it when
    /// the last owner leaves.
    pub fn releaseSharedRun(self: *Linux, base: [*]u8, bytes: u64) void {
        const key = @intFromPtr(base);
        if (self.run_refs.getPtr(key)) |count| {
            if (count.* > 1) {
                count.* -= 1;
                return;
            }
            _ = self.run_refs.remove(key);
            self.alloc.free(base[0..bytes]);
            return;
        }
        self.alloc.free(base[0..bytes]);
    }

    /// nextPid numbers a new process. Pid 1 is the emulator's own process.
    pub fn nextPid(self: *Linux) u64 {
        self.next_pid += 1;
        return self.next_pid;
    }

    /// servicePipes completes every parked pipe read that can now finish.
    pub fn servicePipes(self: *Linux) void {
        _ = self;
        for (Process.process_pool) |*p| {
            if (!p.live) continue;
            _ = p.servicePipeWaiters();
        }
    }

    /// wakeVfork replies to whichever process is parked in a vfork-style
    /// clone waiting for `child_pid` to exec or exit.
    pub fn wakeVfork(self: *Linux, child_pid: u64) void {
        for (Process.process_pool) |*p| {
            if (!p.live or p.vfork_wait_thread == null) continue;
            if (p.vfork_child_pid != child_pid) continue;
            const t = p.vfork_wait_thread.?;
            const req = p.vfork_wait_req;
            p.vfork_wait_thread = null;
            p.vfork_wait_req = 0;
            p.vfork_child_pid = 0;
            t.reply(self.io, req, child_pid);
            return;
        }
    }

    /// wakeWait4 replies to `parent_pid`'s parked `wait4` threads after one of
    /// its children exits.
    pub fn wakeWait4(self: *Linux, parent_pid: u64) void {
        _ = self;
        for (Process.process_pool) |*p| {
            if (p.live and p.pid == parent_pid) {
                p.wakeWait4();
                return;
            }
        }
    }

    /// syncConsole flushes console bytes not yet handed to console_sync.
    pub fn syncConsole(self: *Linux) void {
        const cb = self.console_sync orelse return;
        const w = self.console orelse return;
        const all = w.buffered();
        if (all.len <= self.console_synced) return;
        cb(self.console_sync_ctx, all[self.console_synced..]);
        self.console_synced = all.len;
    }

    fn maybeSync(self: *Linux) void {
        for (Process.process_pool) |*p| {
            if (!p.live) continue;
            // A child whose parent has already been reaped can never be waited
            // for; release its slot so orphaned spawns do not accumulate.
            if (p.exited and p.parent_pid != 0) {
                var parent_live = false;
                for (Process.process_pool) |*q| {
                    if (q.live and q.pid == p.parent_pid) {
                        parent_live = true;
                        break;
                    }
                }
                if (!parent_live) {
                    p.reap();
                    continue;
                }
            }
            _ = p.serviceSleepers();
        }
        self.syncConsole();
    }

    /// runLoop services every live process's forwarded ecalls until they have
    /// all exited, then returns the root process's status. A forked child is a
    /// second process with its own address space; the loop is what makes parent
    /// and child run together.
    pub fn runLoop(self: *Linux) !u64 {
        while (true) {
            self.maybeSync();
            // Capture the wait beliefs first, before checking or servicing any
            // pending work. If a request or capability reply arrives while the
            // watches are being prepared, the checks below see it and loop;
            // if something arrives after they run, the cursor differs from
            // the captured belief and the kernel wakes the await immediately.
            var watches: [Process.max_threads_total + 1]user.WatchAny = undefined;
            var count: usize = 0;
            var any_live = false;
            for (Process.process_pool) |*p| {
                if (!p.live) continue;
                for (p.threads) |tm| {
                    const t = tm orelse continue;
                    if (t.exited) continue;
                    any_live = true;
                    const head = t.server.pipe.lane(0).head;
                    watches[count] = user.Watch64.init(@ptrFromInt(@intFromPtr(head)), head.*).any();
                    count += 1;
                }
            }
            if (!any_live) break;
            const rw = self.caps.replyWake();
            watches[count] = user.Watch64.init(@ptrFromInt(@intFromPtr(rw)), rw.*).any();
            count += 1;

            var progressed = false;
            // Watch live tasks for synchronous faults so a trapped guest
            // exits and surfaces its fault instead of leaving the emulator
            // parked forever. Keep room in the capability client's in-flight
            // table for synchronous requests (create, setState, ...).
            var pending: usize = 0;
            for (Process.process_pool) |*p| {
                if (!p.live) continue;
                for (p.threads) |tm| {
                    const t = tm orelse continue;
                    const id = t.wait_id orelse continue;
                    switch (self.caps.pollWaitFor(id)) {
                        .pending => {
                            if (t.exited) {
                                t.wait_id = null;
                                if (self.wait_outstanding > 0) self.wait_outstanding -= 1;
                            } else {
                                pending += 1;
                            }
                        },
                        .failed => {
                            t.wait_id = null;
                            if (self.wait_outstanding > 0) self.wait_outstanding -= 1;
                        },
                        .stopped => |stop| {
                            t.wait_id = null;
                            if (self.wait_outstanding > 0) self.wait_outstanding -= 1;
                            progressed = true;
                            if (stop.kind == .faulted) {
                                if (p.handleFault(t, stop.addr)) {
                                    progressed = true;
                                } else {
                                    if (self.console) |w| {
                                        w.print("linuxemu: guest fault pid={d} tid={d} cause={d} addr=0x{x} pc=0x{x} last_op={d} a0=0x{x} a1=0x{x}\n", .{ p.pid, t.tid, stop.code, stop.addr, stop.pc, t.last_op, t.last_args[0], t.last_args[1] }) catch {};
                                        w.flush() catch {};
                                    }
                                    p.explainFault(t, stop.addr, "unresolved");
                                    _ = p.sysExit(t, true, 0x100 + stop.code) catch {};
                                    progressed = true;
                                }
                            }
                        },
                    }
                }
            }
            for (Process.process_pool) |*p| {
                if (!p.live) continue;
                for (p.threads) |tm| {
                    const t = tm orelse continue;
                    if (t.exited or t.wait_id != null) continue;
                    if (pending >= max_wait_for or self.wait_outstanding >= max_wait_for) break;
                    t.wait_id = self.caps.submitWaitFor(self.io, t.cap) catch null;
                    if (t.wait_id != null) {
                        pending += 1;
                        self.wait_outstanding += 1;
                    }
                }
            }
            var live: usize = 0;
            var replied = false;
            for (Process.process_pool) |*p| {
                if (!p.live) continue;
                for (p.threads) |tm| {
                    const t = tm orelse continue;
                    if (t.exited) continue;
                    live += 1;
                    while (t.server.serveReady(self.io) catch false) {
                        progressed = true;
                        replied = true;
                    }
                }
            }
            if (replied) {
                user.notify(Process.wake_all_addr, 1);
            }
            if (live == 0) break;
            self.servicePipes();
            if (progressed) continue;
            // If every live guest thread is parked on a deferred syscall, no
            // guest code can run to wake any of them. Surface the state rather
            // than parking the emulator until the host timeout.
            var live_threads: usize = 0;
            var blocked_threads: usize = 0;
            for (Process.process_pool) |*p| {
                if (!p.live) continue;
                for (p.threads) |tm| {
                    const t = tm orelse continue;
                    if (t.exited) continue;
                    live_threads += 1;
                    if (t.blocked_req != 0) blocked_threads += 1;
                }
            }
            if (live_threads > 0 and blocked_threads == live_threads) {
                if (self.console) |w| {
                    w.print("linuxemu: all {d} guest threads blocked\n", .{live_threads}) catch {};
                    for (Process.process_pool) |*p| {
                        if (!p.live) continue;
                        for (p.threads) |tm| {
                            const t = tm orelse continue;
                            if (t.exited) continue;
                            w.print("  pid={d} tid={d} op={d} a0=0x{x} a1=0x{x} a2=0x{x} a3=0x{x}\n", .{
                                p.pid, t.tid, t.last_op, t.last_args[0], t.last_args[1], t.last_args[2], t.last_args[3],
                            }) catch {};
                        }
                    }
                    w.flush() catch {};
                }
                return error.Deadlock;
            }
            _ = user.await(watches[0..count]);
        }
        return Process.process_pool[0].exit_status;
    }

    /// run is `runCapture` followed by exiting with the guest's status. It does
    /// not return.
    pub fn run(self: *Linux, image: []const u8, argv: []const []const u8, env: []const []const u8) noreturn {
        const status = self.runCapture(image, argv, env) catch user.exit(0xfd);
        user.exit(status);
    }
};
