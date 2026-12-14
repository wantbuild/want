const std = @import("std");
const dev = @import("dnu/dev");
const faayn = @import("dnu/faayn");
const mach = @import("dnu/mach");
const ordered = @import("dnu/ordered");

const cap = @import("dnu/svc").cap;
const ecall = @import("dnu/svc").ecall;
const ECallConfig = cap.ECallConfig;
const CapHandler = @import("cap.zig").Service;
const CapServer = @import("cap.zig").Server;
const ComputeSlice = cap.ComputeSlice;
const ThreadSlice = cap.ThreadSlice;

/// ID identifies an environment.
pub const ID = cap.Identity;

/// HWAddr is a physical device address.
pub const HWAddr = u64;

/// Route is one bound device interrupt: the physical futex word an interrupt on
/// the line wakes, and the environment that bound it.
const Route = struct {
    addr: HWAddr,
    owner: ID,
};

const Thread = @import("root.zig").Thread;
const Space = @import("root.zig").Space;
const CACHE_LINE_BYTES = 64;

/// Env is the environment that the kernel requires to run.
pub const Env = struct {
    /// Random fills `buf` with random bytes, or fails when the machine cannot
    /// supply entropy. Kernel initialization fails with it, so a machine with no
    /// entropy never runs on a weak capability secret.
    pub const Random = *const fn (buf: []u8) error{NoEntropy}!void;
    pub const Sleep = *const fn (cycles: u64) void;
    /// Idle parks `core_id` until the kernel has work for it. A boot with no
    /// inter-processor interrupt to wake it spins; one with `wfi`/`hlt` and an
    /// IPI can actually sleep. It must return when work arrives or the kernel
    /// shuts down.
    pub const Idle = *const fn (core_id: u32) void;
    /// WakeCore interrupts `core_id` so a sleeping run loop rechecks for work.
    /// A boot with no inter-processor interrupt makes it a no-op; the core then
    /// relies on its idle loop polling.
    pub const WakeCore = *const fn (core_id: u32) void;
    /// Runner runs one scheduled environment for at most `max_cycles` and
    /// returns how many it used. `ctx` names the environment and the core it
    /// was scheduled on; the machine layer selects per-core state from it.
    pub const Runner = *const fn (ctx: Ctx, vm: *VM, max_cycles: u64) u64;
    /// Mount makes `bytes` of hardware memory starting at `hw` reachable to
    /// the kernel itself and returns the kernel address that names it.
    /// `space`, when given, is the environment the mapping belongs to; memory
    /// the kernel owns alone passes null. It is not the guest mapping: that is
    /// `Space`'s own `mount`.
    pub const Mount = *const fn (space: ?*Space, hw: HWAddr, bytes: u64) anyerror!u64;
    /// Unmount is the inverse of `Mount` for `[at, at + len)`.
    pub const Unmount = *const fn (space: ?*Space, at: u64, len: u64) anyerror!void;
    /// Resolve turns a kernel address into the hardware address of the same
    /// byte. A machine that addresses physical memory directly makes this the
    /// identity.
    pub const Resolve = *const fn (space: ?*Space, va: u64) anyerror!HWAddr;
    random: Random,
    allocator: std.mem.Allocator,
    sleep: Sleep,
    idle: Idle,
    wake_core: WakeCore,
    runner: Runner,
    /// mount, unmount, and resolve are the machine's *kernel-side* memory
    /// operations, supplied by the boot. Guest address-space management is on
    /// `Space`; these hooks exist for a machine that must map hardware into
    /// the kernel's own address space.
    mount: Mount,
    unmount: Unmount,
    resolve: Resolve,
};

/// Ctx is the context a kernel entry runs in. It is only built where every
/// field is known: the per-core run loop defines one before entering a guest,
/// and the trap path reads it back from the core. Identity 0 is the kernel.
pub const Ctx = struct {
    /// identity is the environment making the call.
    identity: ID,
    /// core is the hardware thread running it.
    core: u32,
};

/// Spin is a spinlock built on `std.atomic.Mutex`. It keeps the acquire and
/// release pattern in one place; the kernel has several independent locks.
const Spin = struct {
    mu: std.atomic.Mutex = .unlocked,

    fn lock(self: *Spin) void {
        while (!self.mu.tryLock()) {}
    }

    fn tryLock(self: *Spin) bool {
        return self.mu.tryLock();
    }

    fn unlock(self: *Spin) void {
        self.mu.unlock();
    }
};

pub const Kernel = struct {
    env: Env,
    config: Config,
    a: std.mem.Allocator,
    secret: *[32]u8,

    last_id: std.atomic.Value(ID) = .init(0),
    /// envs maps every live identity to its environment.
    envs: std.AutoHashMapUnmanaged(ID, *align(Space.PAGE_BYTES) VMEnv) = .empty,
    /// locks indexes parked environments by the address they wait on.
    locks: Locks,
    /// irq_routes maps a machine IRQ number to the physical futex word a bound
    /// driver parks on. An interrupt on a routed line wakes that word; the
    /// driver never handles the interrupt itself.
    irq_routes: std.AutoHashMapUnmanaged(u32, Route) = .empty,
    /// refcounts counts the live mounts of each hardware page. Every `mount`
    /// takes a page reference and every `unmount` drops one, so `unmapAll` and
    /// `destroy` release exactly what an environment held. The kernel needs the
    /// count to know when a hardware page has no user left before it hands a
    /// control block back or frees it.
    refcounts: Refcounts,
    /// cores is one scheduler per core.
    cores: []Core,
    /// envs_mu guards `envs`. Environments are removed by `destroy`, so a
    /// pointer returned by `lookup` is only valid while the caller's operation
    /// holds the environment lock and the identity has not been destroyed.
    envs_mu: Spin = .{},
    /// shutdown is set once the root environment exits, or by the boot, so
    /// every core's run loop returns.
    shutdown: std.atomic.Value(bool) = .init(false),
    /// shutdown_hook is called once when the kernel shuts down, with the
    /// identity of the last environment to halt. The boot installs it to
    /// capture that environment's final state before the machine stops.
    shutdown_hook: ?*const fn (k: *Kernel, last: ID) void = null,
    /// shutdown_ran guards `shutdown_hook` so it fires at most once.
    shutdown_ran: std.atomic.Value(bool) = .init(false),

    pub const Config = struct {
        /// round_cycles is how long a full round of a core runs, in the
        /// runner's units. A timeslice gets its fraction of that: a half-round
        /// slice gets half the cycles.
        round_cycles: u64,
        /// slot_min_cycles is the shortest a timeslice may be, in cycles. A
        /// subdivision whose slice would run shorter is refused rather than
        /// admitted, so a caller cannot split a round past usability.
        slot_min_cycles: u32,
        // await_max is the maximum number of watches a single await call can have.
        await_max: u32 = 1_000_000,
    };

    /// init makes a kernel with `num_cores` schedulers. `random` fills the cap
    /// secret, so the caller decides where randomness comes from.
    pub fn init(env: Env, num_cores: u32, config: Config) !Kernel {
        const a = env.allocator;
        const secret = try a.create([32]u8);
        errdefer a.destroy(secret);
        try env.random(secret);
        const cores = try a.alloc(Core, num_cores);
        for (cores) |*core| core.* = .{ .shared = .{ .mu = .{}, .sched = Schedule.init(a) }, .local = .{ .pos = 0 } };
        return .{
            .env = env,
            .a = a,
            .secret = secret,
            .config = config,
            .cores = cores,
            .locks = .init(a),
            .refcounts = .init(a),
            .irq_routes = .empty,
        };
    }

    pub fn deinit(self: *Kernel) void {
        var it = self.envs.valueIterator();
        while (it.next()) |env| {
            if (env.*.cap_buf) |buf| self.a.free(buf);
            env.*.vm.space.deinit();
        }
        self.refcounts.deinit();
        self.irq_routes.deinit(self.a);
        self.envs.deinit(self.a);
        self.locks.deinit();
        for (self.cores) |*core| core.shared.sched.deinit();
        self.a.free(self.cores);
        std.crypto.secureZero(u8, self.secret);
        self.a.destroy(self.secret);
        self.* = undefined;
    }

    /// run drives the round-robin schedule on `core_id` until the kernel shuts
    /// down. When there is no runnable work it idles the core; another core
    /// that makes work for it is responsible for waking it.
    pub fn run(self: *Kernel, core_id: u32) !void {
        if (core_id >= self.cores.len) return error.CoreNotFound;
        const core = &self.cores[core_id];
        var idle: usize = 0;
        while (!self.shutdown.load(.acquire)) {
            // The kernel runs with interrupts disabled, so a device line is
            // serviced by polling the controller on every pass. This is what
            // wakes a driver parked on a bound futex even when the run loop
            // never reaches its idle path.
            _ = self.pollInterrupts(core_id);
            const next = core.nextSlot(core.local.pos) orelse {
                self.env.idle(core_id);
                idle = 0;
                continue;
            };
            const slot = next.slot;
            const ent = next.ent;
            core.local.pos = slot;
            const env = self.lookup(ent.iden) orelse continue;
            // A done environment leaves the schedule, so `run` ends when the
            // last one does.
            if (env.isDone()) {
                core.unset(.{ .phase = slot, .len = ent.len }, ent.iden) catch {};
                idle = 0;
                continue;
            }
            // The slot belongs to this environment: run it, or spend it on
            // whatever blocks it. When the budget is gone the core moves on.
            const budget = self.config.round_cycles * @as(u64, ent.len) / Schedule.round_units;
            var worked = self.advance(core_id, core, self.env.runner, ent.iden, env, budget).progress;
            // Serve one pending capability request, then wake whoever waits on
            // the reply lane: `tryProduce` advances the cursor but does not
            // itself wake a guest parked on it.
            if (self.capServer(ent.iden)) |server| {
                // Drain the request lane for this slot, not just one request.
                // `serveOneNB` stops when the lane is empty or the reply lane is
                // full, so the loop is bounded by the client's in-flight depth.
                // It also returns true when it takes a request but holds it (a
                // `waitFor` whose target is still running); only wake the reply
                // lane when a reply actually advanced it.
                const reply_head = server.pipe.lane(cap.ask_base + 1).head;
                while (true) {
                    const before = reply_head.*;
                    if (!server.serveOneNB()) break;
                    if (reply_head.* != before) {
                        self.wake(self.resolveKernel(@intFromPtr(reply_head)), std.math.maxInt(u32));
                    }
                    worked = true;
                }
            }
            if (worked) idle = 0 else idle += 1;
            // A full pass with no progress means every remaining environment is
            // parked; sleep until another core wakes us.
            if (idle > self.envCount()) {
                self.env.idle(core_id);
                idle = 0;
            }
        }
    }

    /// requestShutdown tells every core's run loop to return. The root
    /// environment's exit does it automatically; a boot may also do it. `last`
    /// is the identity of the environment whose halt ended the run.
    pub fn requestShutdown(self: *Kernel, last: ID) void {
        self.shutdown.store(true, .release);
        if (self.shutdown_hook) |hook| {
            if (!self.shutdown_ran.swap(true, .acq_rel)) hook(self, last);
        }
        self.wakeAll();
    }

    /// runOnce runs the next scheduled environment on `core_id` once and
    /// returns. It is `run` bounded to a single entry, for a caller that drives
    /// the loop itself.
    pub fn runOnce(self: *Kernel, core_id: u32, runner: Env.Runner) !void {
        if (core_id >= self.cores.len) return error.CoreNotFound;
        const core = &self.cores[core_id];
        const next = core.nextSlot(null) orelse return;
        const env = self.lookup(next.ent.iden) orelse return;
        const budget = self.config.round_cycles * @as(u64, next.ent.len) / Schedule.round_units;
        _ = self.advance(core_id, core, runner, next.ent.iden, env, budget);
    }

    /// create makes a new environment with an empty guest and returns its
    /// identity. `block` is the hardware address of the single page the
    /// caller has set aside for the environment's state; the kernel never
    /// allocates one. The page must be page-aligned and referenced exactly
    /// once, so the creator is its only user and the kernel can take it over
    /// without unmapping it from anyone else. When `config` is given, the new
    /// environment's ecalls are forwarded to the caller over the queue the
    /// config names in the caller's space; the config is rejected unless that
    /// whole region is mapped there.
    pub fn create(self: *Kernel, caller: ID, block: HWAddr, root: ?cap.PttNode, config: ?ECallConfig) !ID {
        if ((block & (Space.PAGE_BYTES - 1)) != 0) return error.NotMapped;
        try self.refcounts.takeKernel(block);
        errdefer self.refcounts.cancelKernel(block);
        const kva = try self.env.mount(null, block, Space.PAGE_BYTES);
        const env: *align(Space.PAGE_BYTES) VMEnv = @ptrFromInt(kva);
        return self.initEnv(caller, env, root, config);
    }

    /// reserve takes the single mount reference `create` requires on a page the
    /// kernel is about to claim. The boot uses it for the root, whose control
    /// block page exists before any environment does and so is never mounted.
    pub fn reserve(self: *Kernel, block: HWAddr) !void {
        if ((block & (Space.PAGE_BYTES - 1)) != 0) return error.NotMapped;
        try self.refcounts.takeKernel(block);
    }

    /// initEnv fills in `env` in place and records it under a fresh identity.
    fn initEnv(self: *Kernel, caller: ID, env: *align(Space.PAGE_BYTES) VMEnv, root: ?cap.PttNode, config: ?ECallConfig) !ID {
        const id = self.nextID();
        if (root) |r| {
            // Caller-built tree: take a reference on the root and never
            // allocate a table for this environment.
            self.refcounts.refKernel(r.base) catch return error.NotMapped;
            const root_kva = self.env.mount(null, r.base, Space.PAGE_BYTES) catch {
                self.refcounts.unrefKernel(r.base);
                return error.NotMapped;
            };
            env.* = .{
                .parent = caller,
                .ptnode_root = r,
                .vm = .{ .thread = .{}, .space = Space.initRoot(root_kva, self.a) },
            };
        } else {
            env.* = .{
                .parent = caller,
                .vm = .{ .thread = .{}, .space = Space.init(self.a) },
            };
        }
        errdefer env.vm.space.deinit();
        if (config) |cfg| env.ecall = try self.attachEcall(caller, cfg);
        self.envs_mu.lock();
        defer self.envs_mu.unlock();
        try self.envs.put(self.a, id, env);
        return id;
    }

    fn nextID(self: *Kernel) ID {
        return self.last_id.fetchAdd(1, .seq_cst) + 1;
    }

    /// sched places `id` at the span `slice` names on its core. A slice whose
    /// budget is below `slot_min_cycles` is refused: it is too small a share of
    /// the round to be usable.
    pub fn schedSet(self: *Kernel, slice: ComputeSlice, id: ID) !void {
        if (slice.core >= self.cores.len) return error.CoreNotFound;
        const budget = self.config.round_cycles * @as(u64, slice.slice.len) / Schedule.round_units;
        if (budget < self.config.slot_min_cycles) return error.SliceTooShort;
        try (&self.cores[slice.core]).set(slice.slice, id);
        // A sleeping core must be told it has work again.
        self.wakeCore(slice.core);
    }

    /// schedGet reads the first identity scheduled in `slice`, or null.
    pub fn schedGet(self: *Kernel, slice: ComputeSlice) !?ID {
        if (slice.core >= self.cores.len) return error.CoreNotFound;
        return (&self.cores[slice.core]).firstIn(slice.slice);
    }

    /// schedUnset removes `id` from `slice` on its core.
    pub fn schedUnset(self: *Kernel, slice: ComputeSlice, id: ID) !void {
        if (slice.core >= self.cores.len) return error.CoreNotFound;
        return (&self.cores[slice.core]).unset(slice.slice, id);
    }

    /// currentSlice reports the timeslice `id` is currently scheduled in, or
    /// `NotScheduled` when no core has it scheduled.
    pub fn currentSlice(self: *Kernel, id: ID) !ComputeSlice {
        for (self.cores, 0..) |*core, i| {
            core.lock();
            const ts = core.shared.sched.sliceOf(id);
            core.unlock();
            if (ts) |s| return .{ .core = @intCast(i), .slice = s };
        }
        return error.NotScheduled;
    }

    /// mount maps the hardware pages named by `hw` at `at` in `id`'s address
    /// space. It goes through the `Space` abstraction and never touches the
    /// root pointer itself. The environment is locked while its space changes,
    /// and every page it maps takes a reference in the kernel's refcounts.
    pub fn mount(self: *Kernel, id: ID, at: u64, hw: HWAddr, bytes: u64) !void {
        const env = self.lookup(id) orelse return error.EnvNotFound;
        try env.mount(&self.refcounts, at, hw, bytes);
    }

    /// unmount drops the mappings for `[at, at + len)` in `id`'s address space
    /// and releases the kernel's reference on each page it covered.
    pub fn unmount(self: *Kernel, id: ID, at: u64, len: u64) !void {
        const env = self.lookup(id) orelse return error.EnvNotFound;
        try env.unmount(&self.refcounts, at, len);
    }

    /// mintSpace resolves `[addr, addr + len)` in `caller_id`'s own space to
    /// the hardware pages behind it. `svc.cap.span` is still typed against the
    /// emulator's `Space`, so the kernel cannot call it yet; nothing relies on
    /// minting.

    /// mintSpace resolves `[addr, addr + len)` in `caller_id`'s own space to
    /// the prefix of hardware pages behind it. A capability names one run, so
    /// the pages must be physically contiguous and the span a power of two.
    pub fn mintSpace(self: *Kernel, caller_id: ID, addr: u64, len: u64) cap.Error!cap.MemPrefix {
        if (len == 0) return error.CapDecryptFailed;
        const env = self.lookup(caller_id) orelse return error.NotMapped;
        if (!env.mu.tryLock()) return error.NotMapped;
        defer env.mu.unlock();
        const space = &env.vm.space;

        const page_bytes: u64 = Space.PAGE_BYTES;
        const first = std.mem.alignBackward(u64, addr, page_bytes);
        const end = std.math.add(u64, addr, len) catch return error.NotMapped;
        const last = std.mem.alignForward(u64, end, page_bytes);
        const count = (last - first) >> Space.PAGE_LOG_BYTES;

        const head = space.resolve(first) catch return error.NotMapped;
        var i: u64 = 1;
        while (i < count) : (i += 1) {
            const hw = space.resolve(first + i * page_bytes) catch return error.NotMapped;
            // A capability names one run, so the pages must be next to each
            // other in hardware, not merely next to each other here.
            if (hw != head + i * page_bytes) return error.NotContiguous;
        }

        const bytes = count * page_bytes;
        if (bytes & (bytes - 1) != 0) return error.NotContiguous;
        return .{
            .start = @intCast(head),
            .log_size = @intCast(std.math.log2_int(u64, bytes)),
        };
    }

    /// exitStatus reports what an environment left behind: its exit status, or
    /// the trap cause if it is parked on a fault. A missing environment is null.
    pub fn exitStatus(self: *Kernel, target: ID) ?u64 {
        const env = self.lookup(target) orelse return null;
        return env.exitStatus();
    }

    /// getState reads `target`'s hart state.
    pub fn getState(self: *Kernel, target: ID) cap.Error!Thread {
        const env = self.lookup(target) orelse return error.NotMapped;
        return env.getState();
    }

    /// setState installs `target`'s hart state.
    pub fn setState(self: *Kernel, target: ID, state: Thread) cap.Error!void {
        const env = self.lookup(target) orelse return error.NotMapped;
        env.setState(state);
    }

    /// waitFor reports `target`'s stop event if it has already stopped, or null
    /// so the capability server holds the request until `target` stops. A
    /// target that is already gone is `Destroyed`: the creator must wait before
    /// it destroys, and a destroyed identity has no status left to report.
    pub fn waitFor(self: *Kernel, caller: ID, target: ID) cap.Error!?cap.Stop {
        _ = caller;
        const env = self.lookup(target) orelse return error.Destroyed;
        return env.waitFor();
    }

    /// destroy drops every mapping `target` names, releases its page
    /// references, detaches its capability server, unschedules it, and removes
    /// it from the environment table. It refuses while the environment is in
    /// user mode. It returns the hardware page the environment's state lived
    /// in, so the capability service can reseal it for the caller; the kernel
    /// is done with the identity after this returns.
    pub fn destroy(self: *Kernel, target: ID) cap.Error!cap.MemPrefix {
        const env = self.lookup(target) orelse return error.NotMapped;
        // A kernel-owned space releases its mounts by walking; a caller-built
        // space is the caller's to unwind, and walking it is not the kernel's
        // job. Leaked references are safe: a referenced page is never reused.
        if (!env.vm.space.external) {
            env.unmapAll(&self.refcounts) catch return error.NotMapped;
        }
        self.unschedule(target);
        if (env.cap_buf) |buf| self.a.free(buf);
        env.vm.space.deinit();
        self.envs_mu.lock();
        _ = self.envs.remove(target);
        self.envs_mu.unlock();
        // The environment lives in its control block; translate its kernel
        // address back to the hardware page the capability names.
        if (env.ptnode_root) |r| self.refcounts.unrefKernel(r.base);
        const hw = self.env.resolve(null, @intFromPtr(env)) catch @intFromPtr(env);
        self.refcounts.releaseKernel(hw) catch {};
        // Zero the control page before handing it back.
        const kva = self.env.mount(null, hw, Space.PAGE_BYTES) catch @intFromPtr(env);
        const page: [*]u8 = @ptrFromInt(kva);
        @memset(page[0..@intCast(Space.PAGE_BYTES)], 0);
        return pagePrefix(hw);
    }

    /// spaceRefcount reports how many mounts the hardware frame named by
    /// `frame` carries. `control` (MaxU32) means the kernel holds the page as
    /// an environment's control block, so it cannot be mounted; a free page is
    /// zero. The frame is a page-sized prefix, so all of it shares one count.
    pub fn spaceRefcount(self: *Kernel, frame: cap.MemPrefix) cap.Error!i64 {
        if (frame.log_size != Space.PAGE_LOG_BYTES) return error.NotMapped;
        return self.refcounts.countOf(@intCast(frame.start));
    }

    /// getRoot reads `target`'s caller-provided page-table root, or
    /// `NotMounted` when the kernel owns its tables.
    pub fn getRoot(self: *Kernel, target: ID) cap.Error!cap.NodeInfo {
        const env = self.lookup(target) orelse return error.NotMapped;
        const r = env.ptnode_root orelse return error.NotMounted;
        return .{ .base = r.base, .count = r.count, .level = r.level };
    }

    /// setRoot installs `root` as `target`'s caller-provided page-table root.
    pub fn setRoot(self: *Kernel, target: ID, root: cap.PttNode) cap.Error!void {
        const env = self.lookup(target) orelse return error.NotMapped;
        env.lock();
        defer env.unlock();
        if (env.isRunningLocked()) return error.NotMapped;
        const root_kva = self.env.mount(null, root.base, Space.PAGE_BYTES) catch return error.NotMapped;
        self.refcounts.refKernel(root.base) catch return error.NotMapped;
        if (env.ptnode_root) |old| self.refcounts.unrefKernel(old.base);
        if (!env.vm.space.external) env.vm.space.deinit();
        env.ptnode_root = root;
        env.vm.space = Space.initRoot(root_kva, self.a);
    }

    /// ptnodeCreate turns a run of frames named by `mem` into page-table nodes
    /// at `level`, refusing any page that is still referenced.
    pub fn ptnodeCreate(self: *Kernel, caller: ID, mem: cap.MemPrefix, count: u16, level: u8) cap.Error!cap.NodeInfo {
        _ = caller;
        if (level > 3) return error.BadIndex;
        if (count == 0) return error.BadIndex;
        const page_bytes: u64 = Space.PAGE_BYTES;
        if (mem.bytes() != @as(u64, count) * page_bytes) return error.BadIndex;
        const hw: u64 = mem.start;
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            self.refcounts.takeKernel(hw + i * page_bytes) catch return error.NotEmpty;
        }
        i = 0;
        while (i < count) : (i += 1) {
            const kva = self.env.mount(null, hw + i * page_bytes, page_bytes) catch return error.NotMapped;
            const t: [*]Space.Entry = @ptrFromInt(kva);
            @memset(t[0..512], 0);
        }
        return .{ .base = hw, .count = count, .level = level };
    }

    /// ptnodeDestroy turns a node run back into the frame prefix it was made
    /// from, failing while any node is still referenced.
    pub fn ptnodeDestroy(self: *Kernel, caller: ID, node: cap.PttNode) cap.Error!cap.MemPrefix {
        _ = caller;
        const page_bytes: u64 = Space.PAGE_BYTES;
        const hw: u64 = node.base;
        var i: u64 = 0;
        while (i < node.count) : (i += 1) {
            const page = hw + i * page_bytes;
            self.refcounts.releaseKernel(page) catch return error.NotEmpty;
        }
        return .{ .start = @intCast(hw), .log_size = @intCast(std.math.log2_int(u64, @as(u64, node.count) * page_bytes)) };
    }

    /// ptnodePutEntry installs a leaf mapping in `node`, entry `slot`, backed
    /// by `frame`.
    pub fn ptnodePutEntry(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, prot: cap.Prot) cap.Error!void {
        _ = caller;
        if (slot >= 512) return error.BadIndex;
        if (index >= node.count) return error.BadIndex;
        if (node.level != 0) return error.BadIndex;
        const page_bytes: u64 = Space.PAGE_BYTES;
        const kva = self.env.mount(null, @as(u64, node.base) + @as(u64, index) * page_bytes, page_bytes) catch return error.NotMapped;
        const t: [*]Space.Entry = @ptrFromInt(kva);
        const frame_hw = @as(u64, frame.start) + @as(u64, frame_off) * page_bytes;
        self.refcounts.acquire(frame_hw) catch return error.NotEmpty;
        t[slot] = Space.encodeLeaf(frame_hw, .{ .read = prot.read, .write = prot.write, .execute = prot.execute });
    }

    /// ptnodePutRange installs `count` consecutive leaf mappings in `node`,
    /// starting at `slot`, backed by `count` pages of `frame` from page
    /// `frame_off`. The kernel loops, but `count` is bounded by one table.
    pub fn ptnodePutRange(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, count: u16, prot: cap.Prot) cap.Error!void {
        _ = caller;
        if (count == 0) return;
        if (@as(u32, slot) + @as(u32, count) > 512) return error.BadIndex;
        if (index >= node.count) return error.BadIndex;
        if (node.level != 0) return error.BadIndex;
        const page_bytes: u64 = Space.PAGE_BYTES;
        const kva = self.env.mount(null, @as(u64, node.base) + @as(u64, index) * page_bytes, page_bytes) catch return error.NotMapped;
        const t: [*]Space.Entry = @ptrFromInt(kva);
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            const frame_hw = @as(u64, frame.start) + (@as(u64, frame_off) + i) * page_bytes;
            self.refcounts.acquire(frame_hw) catch return error.NotEmpty;
            t[@as(usize, slot) + @as(usize, @intCast(i))] = Space.encodeLeaf(frame_hw, .{ .read = prot.read, .write = prot.write, .execute = prot.execute });
        }
    }

    /// ptnodePutBlock installs a block mapping at `node`'s entry `slot`,
    /// spanning `2^(9*level)` pages of `frame` from page `frame_off`. The frame
    /// must be aligned to the block's size.
    pub fn ptnodePutBlock(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, level: u4, prot: cap.Prot) cap.Error!void {
        _ = caller;
        if (level == 0 or level > Space.max_block_level) return error.BadIndex;
        if (slot >= 512) return error.BadIndex;
        if (index >= node.count) return error.BadIndex;
        if (node.level != level) return error.BadIndex;
        const page_bytes: u64 = Space.PAGE_BYTES;
        const size = @as(u64, 1) << @intCast(12 + 9 * @as(u6, level));
        const frame_hw = @as(u64, frame.start) + @as(u64, frame_off) * page_bytes;
        if (frame_hw & (size - 1) != 0) return error.BadIndex;
        const kva = self.env.mount(null, @as(u64, node.base) + @as(u64, index) * page_bytes, page_bytes) catch return error.NotMapped;
        const t: [*]Space.Entry = @ptrFromInt(kva);
        self.refcounts.acquireBlock(frame_hw, level) catch return error.NotEmpty;
        t[slot] = Space.encodeBlock(frame_hw, level, .{ .read = prot.read, .write = prot.write, .execute = prot.execute });
    }

    /// ptnodePutIndex installs an index entry in `node`, entry `slot`, pointing
    /// at `child`.
    pub fn ptnodePutIndex(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16, child: cap.PttNode, child_index: u16) cap.Error!void {
        _ = caller;
        if (slot >= 512) return error.BadIndex;
        if (index >= node.count or child_index >= child.count) return error.BadIndex;
        if (node.level == 0 or @as(u8, node.level) != @as(u8, child.level) + 1) return error.BadIndex;
        const page_bytes: u64 = Space.PAGE_BYTES;
        const kva = self.env.mount(null, @as(u64, node.base) + @as(u64, index) * page_bytes, page_bytes) catch return error.NotMapped;
        const t: [*]Space.Entry = @ptrFromInt(kva);
        const child_page = @as(u64, child.base) + @as(u64, child_index) * page_bytes;
        self.refcounts.refKernel(child_page) catch return error.NotMapped;
        t[slot] = Space.encodeIndex(child_page);
    }

    /// ptnodeGet reads `node`, entry `slot` and describes the capability it
    /// names.
    pub fn ptnodeGet(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16) cap.Error!cap.EntryInfo {
        _ = caller;
        if (slot >= 512) return error.BadIndex;
        if (index >= node.count) return error.BadIndex;
        const page_bytes: u64 = Space.PAGE_BYTES;
        const kva = self.env.mount(null, @as(u64, node.base) + @as(u64, index) * page_bytes, page_bytes) catch return error.NotMapped;
        const t: [*]Space.Entry = @ptrFromInt(kva);
        const e: Space.Entry = t[slot];
        if (!Space.entryPresent(e)) return error.NotMounted;
        const phys = Space.entryPaddr(e);
        if (node.level == 0 or Space.entryIsBlock(e, node.level)) {
            const prot = Space.entryProt(e);
            return .{ .kind = .frame, .phys = phys, .read = prot.read, .write = prot.write, .execute = prot.execute };
        }
        return .{ .kind = .node, .phys = phys, .count = 1, .level = @intCast(node.level - 1) };
    }

    /// ptnodeList reads `count` raw entries from `node`, starting at `offset`.
    pub fn ptnodeList(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, offset: u16, count: u16) cap.Error!cap.ListResult {
        _ = caller;
        if (index >= node.count) return error.BadIndex;
        if (count > cap.list_count) return error.BadIndex;
        if (@as(u32, offset) + @as(u32, count) > 512) return error.BadIndex;
        const page_bytes: u64 = Space.PAGE_BYTES;
        const kva = self.env.mount(null, @as(u64, node.base) + @as(u64, index) * page_bytes, page_bytes) catch return error.NotMapped;
        const t: [*]Space.Entry = @ptrFromInt(kva);
        var result: cap.ListResult = .{ .len = count };
        var i: u16 = 0;
        while (i < count) : (i += 1) result.entries[i] = t[offset + i];
        return result;
    }

    /// ptnodeDelete clears `node`, entry `slot`.
    pub fn ptnodeDelete(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16) cap.Error!void {
        _ = caller;
        if (slot >= 512) return error.BadIndex;
        if (index >= node.count) return error.BadIndex;
        const page_bytes: u64 = Space.PAGE_BYTES;
        const kva = self.env.mount(null, @as(u64, node.base) + @as(u64, index) * page_bytes, page_bytes) catch return error.NotMapped;
        const t: [*]Space.Entry = @ptrFromInt(kva);
        const e: Space.Entry = t[slot];
        if (Space.entryPresent(e)) {
            const phys = Space.entryPaddr(e);
            if (node.level == 0) {
                self.refcounts.release(phys);
            } else if (Space.entryIsBlock(e, node.level)) {
                self.refcounts.releaseBlock(phys, node.level);
            } else {
                self.refcounts.unrefKernel(phys);
            }
        }
        t[slot] = 0;
    }

    /// unschedule removes `id` from every core's schedule, so a removed
    /// environment is never looked up by a run loop again.
    fn unschedule(self: *Kernel, id: ID) void {
        for (self.cores) |*core| {
            core.lock();
            defer core.unlock();
            while (core.shared.sched.sliceOf(id)) |ts| {
                core.shared.sched.unset(ts, id) catch break;
            }
        }
    }

    /// lookup returns the environment named by `id`, or null. Environments are
    /// removed by `destroy`, so a pointer is only valid while the caller's
    /// operation holds the environment lock and the identity has not been
    /// destroyed.
    fn lookup(self: *Kernel, id: ID) ?*align(Space.PAGE_BYTES) VMEnv {
        self.envs_mu.lock();
        defer self.envs_mu.unlock();
        return self.envs.get(id);
    }

    /// envCount is how many environments are live.
    fn envCount(self: *Kernel) usize {
        self.envs_mu.lock();
        defer self.envs_mu.unlock();
        return self.envs.count();
    }

    /// await handles an AWAIT. The watch set lives in guest memory; the kernel
    /// records it as the waiting status, registers it in the lock index, and
    /// then re-checks it. A word that changed before the registration would
    /// have missed its notify, so the env is woken for it. Either way the guest
    /// resumes on its next scheduling, with `wake` having wired the changed
    /// index into a0.
    pub fn await(self: *Kernel, caller: ID, len: u64, ptr: u64) void {
        const env = self.lookup(caller) orelse return;
        const space = &env.vm.space;
        const n: u64 = @min(len, self.config.await_max);

        // 1. Record the watch set, aliasing the guest's own bytes.
        const watch_phys = space.resolve(ptr) catch return;
        const watching = @as([*]const faayn.WatchAny, @ptrFromInt(watch_phys))[0..@intCast(n)];
        env.setStatus(.{ .waiting = watching });

        // 2. Register every watch in the lock index.
        var i: u64 = 0;
        while (i < n) : (i += 1) {
            const watch = readWatch(space, ptr, i) catch continue;
            const phys = space.resolve(watch.address()) catch watch.address();
            self.park(caller, phys) catch {};
            // Parking on a bound interrupt word re-arms its line, so the driver
            // only has to acknowledge the device and sleep.
            self.unmaskRouted(phys);
        }

        // 3. Re-check: a change that happened before we registered would have
        // missed its notify, so wake on it now.
        i = 0;
        while (i < n) : (i += 1) {
            const watch = readWatch(space, ptr, i) catch continue;
            const cur = space.loadW(@intCast(watch.address())) catch continue;
            if (watch.changed(cur)) {
                // The env was never actually parked on the word (its change
                // predates the registration), so drop every entry step 2 added
                // before waking it. A stale entry would wake the env again on a
                // later notify at an address it no longer watches.
                self.locks.drop(self.a, caller);
                env.wake();
                break;
            }
        }

        // The environment is parked; return to the scheduler so another one
        // can run. Do not busy-wait here: a blocked caller has already given
        // up its slice, and spinning out `round_cycles` in the kernel is pure
        // overhead (ruinous under QEMU's TCG, where PAUSE is very slow).
    }

    /// exit records that `caller` stopped with `status`.
    pub fn exit(self: *Kernel, caller: ID, status: u64) void {
        const env = self.lookup(caller) orelse return;
        env.finish(status);
        const ev_end: cap.Stop = .{ .kind = .exited, .code = status };
        // The creator is the one that calls `waitFor`, and its server holds the
        // pending request. Answer it directly. A waiter that is not the parent
        // is not supported; it sees `Destroyed` if the identity is gone and
        // must wait before destroying.
        if (self.lookup(env.parent)) |parent| {
            if (parent.cap) |*server| {
                if (server.halted(caller, ev_end)) {
                    self.wake(self.resolveKernel(@intFromPtr(server.pipe.lane(cap.ask_base + 1).head)), std.math.maxInt(u32));
                }
            }
        }
        // The root environment (parent 0) exiting ends the run.
        if (env.parent == 0) self.requestShutdown(caller);
    }

    /// stop parks `caller` on a fault and answers any `waitFor` the parent is
    /// holding for it.
    pub fn stop(self: *Kernel, caller: ID, s: cap.Stop) void {
        const env = self.lookup(caller) orelse return;
        // A fault is resumable only when a parent can handle it. With no parent
        // (the root), or a parent without a capability server, end the
        // environment with the trap cause as its status, as before.
        const parent = self.lookup(env.parent) orelse {
            self.exit(caller, s.code);
            return;
        };
        const server = if (parent.cap) |*c| c else {
            self.exit(caller, s.code);
            return;
        };
        env.stop(s);
        if (server.halted(caller, s)) {
            self.wake(self.resolveKernel(@intFromPtr(server.pipe.lane(cap.ask_base + 1).head)), std.math.maxInt(u32));
        }
    }

    /// notify wakes at most `num_waiter` waiters at the guest address `addr`.
    pub fn notify(self: *Kernel, caller: ID, addr: u64, num_waiter: u32) void {
        const env = self.lookup(caller) orelse return;
        const va = addr & ~@as(u64, 3);
        const phys = env.vm.space.resolve(va) catch va;
        self.wake(phys, num_waiter);
    }

    /// park records that `id` is waiting on the word at `addr`. The lock index
    /// is by physical address, so a later wake reaches it without scanning. The
    /// belief is not taken: it is read back from the guest's own watch set when
    /// the env is woken, which is also what lets a 64-bit watch park without
    /// narrowing its value.
    fn park(self: *Kernel, id: ID, addr: HWAddr) !void {
        try self.locks.add(self.a, id, addr);
    }

    /// currentOf returns the identity `core_id` is running, or 0 when it is
    /// idle. It is how an ecall re-enters the kernel as the right caller.
    pub fn currentOf(self: *Kernel, core_id: u32) ID {
        if (core_id >= self.cores.len) return 0;
        return self.cores[core_id].local.ctx.identity;
    }

    /// Advance is what one scheduling slot for an environment accomplished:
    /// the cycles it used and whether anything moved.
    const Advance = struct { used: u64 = 0, progress: bool = false };

    /// advance spends up to `budget` cycles of `core_id`'s slot working for
    /// `id`'s environment. A runnable environment is run; an environment
    /// blocked on a forwarded ecall gets its queue serviced, and if the parent
    /// that owes it an answer must run, the parent is run too -- recursively,
    /// because the parent may itself be blocked on its own parent. The current
    /// environment is the priority; when the budget is gone the caller moves on
    /// to the next slot.
    fn advance(self: *Kernel, core_id: u32, core: *Core, runner: Env.Runner, id: ID, env: *VMEnv, budget: u64) Advance {
        if (budget == 0) return .{};
        if (!env.isEcall()) {
            if (self.runGuest(core_id, core, runner, id, env, budget)) |used| {
                return .{ .used = used, .progress = true };
            }
            return .{};
        }

        // Blocked on a forwarded ecall: put its request on the lane or take
        // its reply.
        var result = Advance{ .progress = self.serviceEcall(env) != .blocked };
        // If that unblocked it, run it with what is left of the slot.
        if (self.runGuest(core_id, core, runner, id, env, budget)) |used| {
            result.used += used;
            result.progress = true;
            return result;
        }
        // Otherwise run the parent that owes it an answer, on this slot.
        const handler_id = env.ecallHandler() orelse return result;
        const handler = self.lookup(handler_id) orelse return result;
        if (handler.isDone()) return result;
        const sub = self.advance(core_id, core, runner, handler_id, handler, budget - @min(budget, result.used));
        result.used += sub.used;
        result.progress = result.progress or sub.progress;
        // The parent may have answered while it ran. This must run even when
        // `result.progress` is already true, so it is not folded into the `or`.
        const after = self.serviceEcall(env);
        result.progress = result.progress or after != .blocked;
        const rest = budget - @min(budget, result.used);
        if (self.runGuest(core_id, core, runner, id, env, rest)) |used| {
            result.used += used;
            result.progress = true;
        }
        return result;
    }

    /// runGuest runs `id`'s environment for up to `budget` cycles, or returns
    /// null when it is not runnable. It is the one place a guest is entered.
    fn runGuest(self: *Kernel, core_id: u32, core: *Core, runner: Env.Runner, id: ID, env: *VMEnv, budget: u64) ?u64 {
        _ = self;
        // A zero budget would arm the slice timer for "now", so it could fire
        // while the kernel is still entering the guest -- before `mscratch`
        // holds a kernel sp -- and fault the trap entry. Skip it; the
        // environment keeps its status and runs on its next slot.
        if (budget == 0) return null;
        if (!env.isRunnable()) return null;
        if (!env.claim(core_id)) return null;
        core.local.ctx = .{ .identity = id, .core = core_id };
        const used = runner(core.local.ctx, &env.vm, budget);
        env.cycles += used;
        env.release(core_id, .{ .preempted = .{} });
        return used;
    }

    /// serviceEcall advances `env`'s side of its forwarded-ecall queue and, when
    /// it just put a request on the lane, wakes the parent parked on the lane.
    /// The produce advanced the cursor but does not itself wake a parked guest.
    fn serviceEcall(self: *Kernel, env: *VMEnv) VMEnv.ECallProgress {
        const progress = env.serviceEcall();
        if (progress == .submitted) {
            if (env.ecallRequestHead()) |head| self.wake(self.resolveKernel(@intFromPtr(head)), std.math.maxInt(u32));
        }
        return progress;
    }

    /// hasEcallHandler reports whether `id` forwards its ecalls to a parent
    /// instead of handling them as faayn calls.
    pub fn hasEcallHandler(self: *Kernel, id: ID) bool {
        const env = self.lookup(id) orelse return false;
        return env.hasEcall();
    }

    /// captureEcall records the ecall `id` just trapped on so the scheduler can
    /// put it on the queue. It does not advance the guest; the reply does.
    pub fn captureEcall(self: *Kernel, id: ID) void {
        const env = self.lookup(id) orelse return;
        env.captureEcall();
    }

    /// trap decodes a trap from user mode and either advances the guest or ends
    /// it. The boot installs a thin forwarder around it, so the trap policy
    /// lives here:
    ///   - `cause == 8` is an environment call. A child whose ecalls are
    ///     forwarded has the whole call captured for its parent to answer;
    ///     otherwise the faayn futex ABI decodes it (x17 is the signed count).
    ///   - a user counter read (`rdtime`, `rdcycle`, `rdinstret`) traps when
    ///     the machine does not expose the user counters, so it is emulated
    ///     rather than ending the guest; a runtime reads `time` at startup.
    ///   - anything else ends the guest with the trap cause as its status.
    pub fn trap(self: *Kernel, core_id: u32, thread: *Thread, cause: u64, tval: u64) void {
        if (mach.isInterrupt(cause)) {
            _ = self.pollInterrupts(core_id);
            return;
        }
        const caller = self.currentOf(core_id);
        if (cause != mach.ecall_cause) {
            if (cause == mach.counter_cause and mach.emulateCounter(thread, tval)) return;
            self.stop(caller, .{ .kind = .faulted, .code = cause, .addr = tval, .pc = thread.getPC() });
            return;
        }
        if (self.hasEcallHandler(caller)) {
            self.captureEcall(caller);
            return;
        }
        const raw = thread.ecallNo();
        if (raw == 0) {
            self.exit(caller, thread.arg(0));
        } else if (raw < 0) {
            self.notify(caller, thread.arg(0), @intCast(-raw));
            thread.incrPC();
        } else {
            self.await(caller, @intCast(raw), thread.arg(0));
        }
    }

    /// isWaiting reports whether `id` is parked on any address.
    pub fn isWaiting(self: *Kernel, id: ID) bool {
        return self.locks.containsIden(id);
    }

    /// pollInterrupts services every pending device interrupt on `core`: claim
    /// it, wake the futex word it routes to, mask it so a level-triggered line
    /// cannot storm before the driver acknowledges, and complete it. The trap
    /// path calls it for a machine external interrupt; a boot also calls it
    /// from its idle loop, because the kernel runs with interrupts disabled and
    /// a controller latches a pending line until it is claimed.
    pub fn pollInterrupts(self: *Kernel, core_id: u32) u32 {
        var n: u32 = 0;
        while (n < 64) {
            const irq = mach.interruptClaim(core_id) orelse break;
            if (self.irq_routes.get(irq)) |route| self.wake(route.addr, std.math.maxInt(u32));
            mach.interruptMask(core_id, irq, true);
            mach.interruptComplete(core_id, irq);
            n += 1;
        }
        return n;
    }

    /// bindIrq routes machine interrupt `irq` to the physical word behind
    /// `word`, an address in `caller`'s space. A later interrupt on the line
    /// wakes every environment parked on that word, which is how a userspace
    /// driver receives a completion while sleeping on a futex and never
    /// handling the interrupt.
    pub fn bindIrq(self: *Kernel, caller: ID, irq: u32, word: u64) !void {
        const env = self.lookup(caller) orelse return error.EnvNotFound;
        const phys = env.vm.space.resolve(word & ~@as(u64, 3)) catch return error.NotMapped;
        self.irq_routes.put(self.a, irq, .{ .addr = phys, .owner = caller }) catch
            return error.OutOfMemory;
        var core: u32 = 0;
        while (core < self.cores.len) : (core += 1) mach.interruptMask(core, irq, false);
    }

    /// unmaskRouted unmasks any IRQ whose wake word is `phys`. An environment
    /// about to park on a bound word calls it, so a driver that has just
    /// acknowledged its device lets the line fire again.
    fn unmaskRouted(self: *Kernel, phys: HWAddr) void {
        var it = self.irq_routes.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.addr != phys) continue;
            var core: u32 = 0;
            while (core < self.cores.len) : (core += 1) mach.interruptMask(core, e.key_ptr.*, false);
        }
    }

    /// isHalted reports whether `id` has exited. A missing identity is not
    /// halted: there is no environment that could have stopped.
    pub fn isHalted(self: *Kernel, id: ID) bool {
        const env = self.lookup(id) orelse return false;
        return env.isDone();
    }

    /// resolveKernel turns a kernel address into the hardware address used as
    /// a lock key. A machine that addresses physical memory directly makes it
    /// the identity; one that does not translates it. The guest side uses
    /// `Space.resolve`, so the two keys meet at the same physical word.
    fn resolveKernel(self: *Kernel, ptr: u64) HWAddr {
        return self.env.resolve(null, ptr) catch ptr;
    }

    /// wake resumes at most `at_most` environments parked on `addr`. The lock
    /// index is ordered by `(addr, id)`, so the waiters at `addr` are found
    /// without walking every `Env`. The address is physical, so a wake that
    /// names a shared page reaches a guest that parked on its virtual alias.
    fn wake(self: *Kernel, addr: HWAddr, at_most: u32) void {
        self.envs_mu.lock();
        self.wakeLocked(addr, at_most);
        self.envs_mu.unlock();
        // The woken environments may be parked on a sleeping core.
        self.wakeAll();
    }

    /// wakeLocked is `wake` with the envs lock already held.
    fn wakeLocked(self: *Kernel, addr: HWAddr, at_most: u32) void {
        var remaining = at_most;
        while (remaining > 0) : (remaining -= 1) {
            const waiter = self.locks.popAt(addr) orelse break;
            if (self.envs.get(waiter)) |env| env.wake();
        }
    }

    /// wakeCore interrupts `core_id`; a boot with no IPI makes it a no-op.
    fn wakeCore(self: *Kernel, core_id: u32) void {
        self.env.wake_core(core_id);
    }

    /// wakeAll interrupts every core. A waiter woken here may be scheduled on
    /// any core, so without a reverse index the safe move is to kick them all.
    fn wakeAll(self: *Kernel) void {
        var core_id: u32 = 0;
        while (core_id < self.cores.len) : (core_id += 1) self.env.wake_core(core_id);
    }

    /// attachCapServer creates the capability service for `id`, maps its pipe
    /// into `id`'s space at `addr`, and keeps it with the environment. The
    /// service is a singleton: an environment has at most one, though the pipe
    /// may be mounted wherever it likes. The pipe's own pages are mapped, not
    /// copied, because both ends write it.
    pub fn attachCapServer(self: *Kernel, id: ID, addr: u64) !void {
        const env = self.lookup(id) orelse return error.EnvNotFound;
        if (env.cap != null) return;
        const size = CapServer.pipe_config.size();
        const page: usize = @intCast(Space.PAGE_BYTES);
        const buf = try self.a.alignedAlloc(u8, .fromByteUnits(page), roundUp(size, page));
        errdefer self.a.free(buf);
        @memset(buf, 0);
        // The refcount keys are hardware pages, so hand `env.mount` the pool
        // page's physical address rather than its kernel pointer.
        const buf_hw = self.env.resolve(null, @intFromPtr(buf.ptr)) catch @intFromPtr(buf.ptr);
        env.mount(&self.refcounts, addr, buf_hw, buf.len) catch |e| {
            // An external-root space names its own tables and the kernel will
            // not build a path into it. When the child has no path for the pipe
            // it runs without a cap server; its syscalls still arrive over the
            // ecall queue. A kernel-managed space always gets one.
            if (env.vm.space.external) {
                self.a.free(buf);
                return;
            }
            return e;
        };
        const server = try CapServer.init(self.secret, id, buf[0..size], CapHandler.service(self));
        env.cap = server;
        env.cap_buf = buf;
        env.cap_addr = addr;
    }

    /// attachEcall builds the kernel's client view of the queue `config` names
    /// in `caller`'s space. The queue lengths must be usable, `addr` must be
    /// page-aligned, and the whole `ecall.pipeSize(...)` region must be mapped
    /// in the caller and physically contiguous, so the kernel can address it as
    /// one pipe. The caller runs the matching `serverLanes` over the same
    /// memory. Any failure here fails the `create` that asked for it.
    fn attachEcall(self: *Kernel, caller: ID, config: ECallConfig) !VMEnv.ECallState {
        if (caller == 0) return error.NotMapped;
        if (config.addr == 0) return error.NotMapped;
        if (config.req_queue_len == 0 or config.resp_queue_len == 0) return error.NotMapped;
        if (!std.mem.isAligned(config.addr, Space.PAGE_BYTES)) return error.NotMapped;
        const lanes = ecall.clientLanes(config.req_queue_len, config.resp_queue_len);
        const size = dev.Pipe.size(&lanes);
        const parent = self.lookup(caller) orelse return error.NotMapped;
        const space = &parent.vm.space;
        const page_bytes: u64 = Space.PAGE_BYTES;
        const head = space.resolve(config.addr) catch return error.NotMapped;
        var off: u64 = page_bytes;
        while (off < size) : (off += page_bytes) {
            const hw = space.resolve(config.addr + off) catch return error.NotMapped;
            if (hw != head + off) return error.NotMapped;
        }
        const phys: [*]u8 = @ptrFromInt(try self.env.mount(null, head, size));
        return .{ .handler = caller, .base = phys, .lanes = lanes };
    }

    /// capAddr returns where `id`'s capability pipe is mapped, or null when it
    /// has none.
    pub fn capAddr(self: *Kernel, id: ID) ?u64 {
        const env = self.lookup(id) orelse return null;
        return env.cap_addr;
    }

    /// capServer returns the capability service attached to `id`, or null.
    pub fn capServer(self: *Kernel, id: ID) ?*CapServer {
        const env = self.lookup(id) orelse return null;
        if (env.cap) |*server| return server;
        return null;
    }

    /// mint seals `cap` for `id`: a token that identity's key opens. The key is
    /// derived from the kernel secret, so any identity can be minted for,
    /// whether or not it has a capability server attached.
    pub fn mint(self: *Kernel, c: cap.Cap, id: ID) cap.Cap.Token {
        return c.encrypt(&cap.deriveKey(self.secret, id));
    }
};

const Schedule = @import("sched.zig").Schedule;

const CoreID = u32;

/// Core is per-core state.
const Core = struct {
    shared: struct {
        /// mu guards the whole shared state.
        mu: Spin,
        sched: Schedule,
    } align(CACHE_LINE_BYTES),

    /// local is private core state.
    /// It should only ever be read or written by the core itself.
    local: struct {
        /// pos is private core state.
        pos: Schedule.TimeSlot = 0,
        /// ctx is the context of the environment this core put in user mode,
        /// used to reenter the kernel during ecalls as the correct caller.
        ctx: Ctx = .{ .identity = 0, .core = 0 },
    },

    /// nextSlot returns the next scheduled span after `last` together with its
    /// entry, under the core lock so a concurrent `set`/`unset` cannot race the
    /// read. It returns null when the schedule is empty.
    pub const Slot = struct { slot: Schedule.TimeSlot, ent: Schedule.Entry };

    pub fn nextSlot(self: *Core, last: ?Schedule.TimeSlot) ?Slot {
        self.lock();
        defer self.unlock();
        const slot = self.shared.sched.next(last) catch return null;
        const ent = self.shared.sched.get(slot) orelse return null;
        return .{ .slot = slot, .ent = ent };
    }

    fn lock(self: *Core) void {
        self.shared.mu.lock();
    }

    fn unlock(self: *Core) void {
        self.shared.mu.unlock();
    }

    /// set schedules `id` over `ts`.
    pub fn set(self: *Core, ts: ThreadSlice, id: ID) !void {
        self.lock();
        defer self.unlock();
        return self.shared.sched.set(ts, id);
    }

    /// unset removes `id` from every span of `ts` it holds.
    pub fn unset(self: *Core, ts: ThreadSlice, id: ID) !void {
        self.lock();
        defer self.unlock();
        return self.shared.sched.unset(ts, id);
    }

    /// firstIn returns the first identity scheduled in `ts`, or null.
    pub fn firstIn(self: *Core, ts: ThreadSlice) ?ID {
        self.lock();
        defer self.unlock();
        return self.shared.sched.firstIn(ts);
    }
};

const WatchAny = @import("dnu/faayn").WatchAny;

/// VMEnv is one running environment: a guest and the bookkeeping around it.
const VMEnv = struct {
    // The control block is a single page by construction; the kernel stores
    // the whole environment in it, so it must fit.
    comptime {
        if (@sizeOf(@This()) > Space.PAGE_BYTES) @compileError("VMEnv must fit in a control block page");
    }

    parent: ID,
    mu: Spin = .{},
    vm: VM,
    /// ptnode_root is the caller-provided root the environment was created
    /// over, or null for a kernel-owned space. Its reference is released on
    /// destroy.
    ptnode_root: ?cap.PttNode = null,
    /// cycles is how much compute the environment has used.
    cycles: u64 = 0,
    status: Status = .{ .preempted = .{} },
    /// cap is the environment's single capability service. It is a singleton:
    /// an environment gets at most one, though the pipe may be mounted wherever
    /// the environment likes.
    cap: ?CapServer = null,
    /// cap_buf is the pipe memory behind `cap`, freed with the environment.
    cap_buf: ?[]align(4096) u8 = null,
    /// cap_addr is where `cap`'s pipe is mapped.
    cap_addr: ?u64 = null,
    /// ecall is the environment's forwarded-ecall transport, or null when its
    /// ecalls are handled as faayn calls instead of by a parent.
    ecall: ?ECallState = null,

    /// ECallState is the kernel's client side of one environment's forwarded
    /// ecalls: `handler` is the parent that serves the queue, `base`/`lanes`
    /// are the client view of the queue the parent mounted, and `next_id`
    /// numbers the requests. Only one request is ever outstanding, so no table
    /// is needed.
    const ECallState = struct {
        handler: ID,
        base: [*]u8,
        lanes: [2]dev.Pipe.LaneSpec,
        next_id: u64 = 0,

        /// lane views one of the two lanes over the parent's shared memory.
        fn lane(self: *const ECallState, i: usize) dev.Pipe.Lane {
            return dev.Pipe.laneAt(self.base, &self.lanes, i);
        }
    };

    /// ECallProgress is what one non-blocking pass over the queue did.
    pub const ECallProgress = enum {
        /// Nothing could move: the request lane is full or the reply is not
        /// there yet.
        blocked,
        /// The request is on the lane; the reply is still owed.
        submitted,
        /// The reply arrived and the guest was resumed.
        answered,
    };

    /// ECallPending is a captured ecall waiting for room on the request lane:
    /// the operation and the argument registers the trap carried.
    const ECallPending = struct {
        op: u64,
        args: [ecall.max_args]u64,
    };

    pub const Status = union(enum) {
        /// running means the guest is running on a particular core.
        running: CoreID,
        /// preempted means the guest is not blocked on an await ecall
        /// and was preempted, or has not yet started.
        preempted: struct {},
        done: struct {},
        stopped: cap.Stop,

        /// waiting is kernel visible memory that the guest has blocked on.
        /// this memory is mounted in the guest.
        waiting: []const WatchAny,
        waiting_notified: []const WatchAny,

        /// ecall_request is a captured forwarded ecall that is not on the
        /// request lane yet, because the lane can be full.
        ecall_request: ECallPending,
        /// ecall_resp is a submitted forwarded ecall waiting for its reply; the
        /// id is the one the reply must carry.
        ecall_resp: u64,
    };

    fn lock(self: *VMEnv) void {
        self.mu.lock();
    }

    fn unlock(self: *VMEnv) void {
        self.mu.unlock();
    }

    /// parent is the identity that called create.
    /// 0 is the kernel, considered the parent of the root.
    pub fn init(a: std.mem.Allocator, parent: ID) !VMEnv {
        _ = a;
        return .{
            .parent = parent,
        };
    }

    // claim is called by a Core to claim the env for running.
    pub fn claim(self: *VMEnv, core: CoreID) bool {
        self.lock();
        defer self.unlock();
        switch (self.status) {
            .running => return false,
            else => {
                self.status = .{ .running = core };
                return true;
            },
        }
    }

    /// release is called by the core that claimed the env, to put it back in
    /// the schedule. A status the guest set while it ran (exit, await) is left
    /// alone; only a still-running env is marked preempted.
    pub fn release(self: *VMEnv, core: CoreID, fallback: Status) void {
        self.lock();
        defer self.unlock();
        switch (self.status) {
            .running => |held| if (held == core) {
                self.status = fallback;
            },
            else => {},
        }
    }

    /// setStatus overwrites the status. It is how an ecall records what the
    /// guest did while it held the core.
    pub fn setStatus(self: *VMEnv, status: Status) void {
        self.lock();
        defer self.unlock();
        self.status = status;
    }

    pub fn isRunnable(self: *VMEnv) bool {
        self.lock();
        defer self.unlock();
        return switch (self.status) {
            .waiting, .done, .stopped, .running, .ecall_request, .ecall_resp => false,
            .preempted, .waiting_notified => true,
        };
    }

    pub fn isDone(self: *VMEnv) bool {
        self.lock();
        defer self.unlock();
        return self.isDoneLocked();
    }

    /// isDoneLocked reports whether the environment has halted. The caller must
    /// hold the environment lock.
    fn isDoneLocked(self: *VMEnv) bool {
        return switch (self.status) {
            .done => true,
            else => false,
        };
    }

    /// finish marks the environment halted and leaves `status` in a0. The two
    /// happen under one lock so a concurrent `waitFor` sees a consistent state.
    pub fn finish(self: *VMEnv, status: u64) void {
        self.lock();
        defer self.unlock();
        self.status = .{ .done = .{} };
        self.vm.thread.setRet(status);
    }

    /// waitFor reports the stop event if the environment has stopped, or null
    /// while it is still running. The creator is the one that waits, so its
    /// server is answered directly by `exit` or `stop`; a missing environment
    /// is the caller's `Destroyed`.
    pub fn waitFor(self: *VMEnv) ?cap.Stop {
        self.lock();
        defer self.unlock();
        return switch (self.status) {
            .done => .{ .kind = .exited, .code = self.vm.thread.ret() },
            .stopped => |s| s,
            else => null,
        };
    }

    /// exitStatus is what the boot reports for an environment: its exit status
    /// once done, or the trap cause while parked on a fault. The thread state
    /// is left intact, so a fault can still be resumed.
    pub fn exitStatus(self: *VMEnv) u64 {
        self.lock();
        defer self.unlock();
        return switch (self.status) {
            .done => self.vm.thread.ret(),
            .stopped => |s| s.code,
            else => self.vm.thread.ret(),
        };
    }

    /// stop parks the environment on a fault. The waiter decides whether to fix
    /// the mapping and resume it, or to destroy it.
    pub fn stop(self: *VMEnv, s: cap.Stop) void {
        self.lock();
        defer self.unlock();
        self.status = .{ .stopped = s };
    }

    /// hasEcall reports whether this environment forwards its ecalls.
    pub fn hasEcall(self: *VMEnv) bool {
        self.lock();
        defer self.unlock();
        return self.ecall != null;
    }

    /// isEcall reports whether the environment is parked on a forwarded ecall,
    /// either not yet on the lane or waiting for its reply.
    pub fn isEcall(self: *VMEnv) bool {
        self.lock();
        defer self.unlock();
        return switch (self.status) {
            .ecall_request, .ecall_resp => true,
            else => false,
        };
    }

    /// captureEcall records the ecall the guest just trapped on. The call
    /// number and arguments come from the machine's ecall ABI; the guest is
    /// left on the ecall so the reply can advance it.
    pub fn captureEcall(self: *VMEnv) void {
        self.lock();
        defer self.unlock();
        if (self.ecall == null) return;
        const thread = &self.vm.thread;
        self.status = .{ .ecall_request = .{
            .op = @bitCast(thread.ecallNo()),
            .args = .{ thread.arg(0), thread.arg(1), thread.arg(2), thread.arg(3), thread.arg(4), thread.arg(5) },
        } };
    }

    /// serviceEcall makes what progress it can on the forwarded ecall without
    /// blocking: it submits a captured request, or takes a waiting reply and
    /// resumes the guest. A full request lane or an empty reply lane leaves the
    /// status where it was.
    pub fn serviceEcall(self: *VMEnv) ECallProgress {
        self.lock();
        defer self.unlock();
        const st = if (self.ecall) |*s| s else return .blocked;
        switch (self.status) {
            .ecall_request => |pending| {
                const req_id = st.next_id +% 1;
                var request = ecall.Request(ecall.max_args){
                    .req_id = req_id,
                    .call = .{ .op = pending.op, .args = pending.args },
                };
                if (!st.lane(ecall.request_lane).tryProduce(std.mem.asBytes(&request)))
                    return .blocked;
                st.next_id = req_id;
                self.status = .{ .ecall_resp = req_id };
                return .submitted;
            },
            .ecall_resp => |req_id| {
                var response: ecall.Response = undefined;
                if (st.lane(ecall.response_index).tryConsume(std.mem.asBytes(&response)) == null)
                    return .blocked;
                if (response.req_id != req_id) return .blocked;
                const vals = response.body.slice();
                for (vals, 0..) |v, i| {
                    if (i >= ecall.max_args) break;
                    // The first value is the trap's result (`a0`/`rax`); the
                    // rest are the following argument registers.
                    if (i == 0) self.vm.thread.setRet(v) else self.vm.thread.setArg(i, v);
                }
                self.vm.thread.incrPC();
                self.status = .{ .preempted = .{} };
                return .answered;
            },
            else => return .blocked,
        }
    }

    /// ecallHandler is the parent that serves this environment's ecalls, or
    /// null when it has none.
    pub fn ecallHandler(self: *VMEnv) ?ID {
        self.lock();
        defer self.unlock();
        return if (self.ecall) |st| st.handler else null;
    }

    /// ecallRequestHead is the physical request-lane cursor, the word a parent
    /// parks on to be woken when a request is posted, or null when the
    /// environment has no handler.
    pub fn ecallRequestHead(self: *VMEnv) ?*const u64 {
        self.lock();
        defer self.unlock();
        return if (self.ecall) |*st| st.lane(ecall.request_lane).head else null;
    }

    pub fn wake(self: *VMEnv) void {
        self.lock();
        defer self.unlock();
        const watching = switch (self.status) {
            .waiting => |w| w,
            .waiting_notified => |w| w,
            else => return,
        };
        for (watching, 0..) |watch, i| {
            const cur = self.vm.space.loadW(@intCast(watch.address())) catch continue;
            if (watch.changed(cur)) {
                self.vm.thread.setRet(@intCast(i));
                self.vm.thread.incrPC();
                break;
            }
        }
        self.status = .{ .preempted = .{} };
    }

    /// notify tells the VMEnv that a hardware address has changed.
    /// the VMEnv marks itself notified so that the scheduler visits it.
    pub fn notify(self: *VMEnv, addr: HWAddr) void {
        self.lock();
        defer self.unlock();
        _ = addr;
        switch (self.status) {
            .waiting => |watching| self.status = .{ .waiting_notified = watching },
            else => {},
        }
    }

    /// setState installs the hart's register file, resuming an environment that
    /// was parked on a fault.
    pub fn setState(self: *VMEnv, state: Thread) void {
        self.lock();
        defer self.unlock();
        self.vm.thread = state;
        switch (self.status) {
            .stopped => self.status = .{ .preempted = .{} },
            else => {},
        }
    }

    /// getState returns the hart's register file.
    pub fn getState(self: *VMEnv) Thread {
        self.lock();
        defer self.unlock();
        return self.vm.thread;
    }

    /// mount maps `bytes` of hardware starting at `hw` at `at`, reusing the
    /// pages rather than copying them. It holds the environment lock while its
    /// address space changes, and refuses while the environment is in user
    /// mode: a running guest has already loaded the page table, so a mapping
    /// change would neither take effect nor be safe. Every mapped page takes a
    /// reference in `refs`.
    pub fn mount(self: *VMEnv, refs: *Refcounts, at: u64, hw: HWAddr, bytes: u64) !void {
        self.lock();
        defer self.unlock();
        if (self.isRunningLocked()) return error.Busy;
        const count = bytes >> Space.PAGE_LOG_BYTES;
        var acquired: u64 = 0;
        errdefer {
            while (acquired > 0) {
                acquired -= 1;
                refs.release(hw + acquired * Space.PAGE_BYTES);
            }
        }
        while (acquired < count) : (acquired += 1) {
            try refs.acquire(hw + acquired * Space.PAGE_BYTES);
        }
        try self.vm.space.mount(at, hw, bytes);
    }

    /// unmount drops the mappings for `[at, at + len)`. It holds the
    /// environment lock while its address space changes, and refuses while the
    /// environment is in user mode for the same reason as `mount`. Each page it
    /// releases drops one reference in `refs`.
    pub fn unmount(self: *VMEnv, refs: *Refcounts, at: u64, len: u64) !void {
        self.lock();
        defer self.unlock();
        if (self.isRunningLocked()) return error.Busy;
        const count = len >> Space.PAGE_LOG_BYTES;
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            const hw = self.vm.space.resolve(at + i * Space.PAGE_BYTES) catch continue;
            refs.release(hw);
        }
        try self.vm.space.unmount(at, len);
    }

    /// unmapAll drops every mapping in the address space, or refuses while the
    /// environment is in user mode. It walks the page table the Space already
    /// holds and releases every reference the environment had, so a destroyed
    /// environment leaves the refcounts clean without a parallel mount list.
    pub fn unmapAll(self: *VMEnv, refs: *Refcounts) !void {
        self.lock();
        defer self.unlock();
        if (self.isRunningLocked()) return error.Busy;
        self.vm.space.forEachPage(refs, releaseRef);
        self.vm.space.unmapAll();
    }

    /// isRunningLocked reports whether the environment is in user mode. The
    /// caller must hold the environment lock.
    fn isRunningLocked(self: *VMEnv) bool {
        return switch (self.status) {
            .running => true,
            else => false,
        };
    }
};

pub const VM = struct { thread: Thread, space: Space };

/// Refcounts counts the references to each hardware page. The key is the
/// page's `MemPrefix`: a start address and a page-sized span, so any two
/// references to the same page share an entry no matter which capability or
/// index named it.
///
/// The sign says which side owns the page. A positive count is the number of
/// userspace mappings (a data frame); a negative count is the number of kernel
/// references (a page-table node pointed at by index entries, or a VMEnv
/// control page). A page is never both: the move operations refuse a page whose
/// count is non-zero, so a page cannot cross between userspace and the kernel
/// while it is still in use. An absent page is free.
const Refcounts = struct {
    /// mu guards the whole count table.
    mu: Spin = .{},
    /// counts maps each referenced hardware page to its signed reference count.
    counts: Tree,

    const Tree = ordered.BTreeMap(cap.MemPrefix, i64, prefixLess, 8);

    /// init returns an empty count table backed by `a`.
    pub fn init(a: std.mem.Allocator) Refcounts {
        return .{ .counts = Tree.init(a) };
    }

    /// prefixLess orders prefixes by their packed word, which orders by start
    /// address first and span second.
    fn prefixLess(a: cap.MemPrefix, b: cap.MemPrefix) std.math.Order {
        return std.math.order(@as(u64, @bitCast(a)), @as(u64, @bitCast(b)));
    }

    /// blockBytes is the size a block entry at `level` maps.
    fn blockBytes(level: u4) u64 {
        return @as(u64, 1) << @intCast(12 + 9 * @as(u6, level));
    }

    /// runPrefix names the `level`-sized run whose base is `hw`.
    fn runPrefix(hw: HWAddr, level: u4) cap.MemPrefix {
        return .{ .start = @intCast(hw), .log_size = @intCast(12 + 9 * @as(u6, level)) };
    }

    /// acquireBlock takes one userspace reference on the block at `level` whose
    /// base is `hw`, which must be aligned to the block's size.
    pub fn acquireBlock(self: *Refcounts, hw: HWAddr, level: u4) !void {
        self.mu.lock();
        defer self.mu.unlock();
        const key = runPrefix(hw, level);
        if (self.counts.getPtr(key)) |count| {
            if (count.* < 0) return error.NotMapped;
            count.* +%= 1;
            return;
        }
        try self.counts.put(key, 1);
    }

    /// releaseBlock drops one userspace reference on a block at `level`.
    pub fn releaseBlock(self: *Refcounts, hw: HWAddr, level: u4) void {
        self.mu.lock();
        defer self.mu.unlock();
        const key = runPrefix(hw, level);
        const count = self.counts.getPtr(key) orelse return;
        if (count.* <= 0) return;
        if (count.* > 1) {
            count.* -= 1;
        } else {
            _ = self.counts.remove(key);
        }
    }

    /// coveringLocked sums the references covering the page at `hw`: the
    /// per-page entry plus any aligned block entry that spans it. The caller
    /// must hold the lock.
    fn coveringLocked(self: *Refcounts, hw: HWAddr) i64 {
        var total: i64 = 0;
        var level: u4 = 0;
        while (level <= 3) : (level += 1) {
            const key = runPrefix(std.mem.alignBackward(u64, hw, blockBytes(level)), level);
            if (self.counts.get(key)) |count| total += count.*;
        }
        return total;
    }

    /// coveringCount reports every reference covering the page at `hw`, block
    /// entries included.
    pub fn coveringCount(self: *Refcounts, hw: HWAddr) i64 {
        self.mu.lock();
        defer self.mu.unlock();
        return self.coveringLocked(hw);
    }

    /// acquire takes one userspace reference on `hw`. A page the kernel owns
    /// cannot also be a data frame, so it is refused.
    pub fn acquire(self: *Refcounts, hw: HWAddr) !void {
        self.mu.lock();
        defer self.mu.unlock();
        const key = pagePrefix(hw);
        if (self.counts.getPtr(key)) |count| {
            if (count.* < 0) return error.NotMapped;
            count.* +%= 1;
            return;
        }
        try self.counts.put(key, 1);
    }

    /// release drops one userspace reference on `hw`, forgetting the page once
    /// no userspace reference is left. A kernel-owned page is left alone.
    pub fn release(self: *Refcounts, hw: HWAddr) void {
        self.mu.lock();
        defer self.mu.unlock();
        const key = pagePrefix(hw);
        const count = self.counts.getPtr(key) orelse return;
        if (count.* <= 0) return;
        if (count.* > 1) {
            count.* -= 1;
        } else {
            _ = self.counts.remove(key);
        }
    }

    /// takeKernel claims a free page for the kernel. The page must be
    /// unreferenced (count 0). A page already the kernel's is left as it is, so
    /// a caller that reserved it first still succeeds.
    pub fn takeKernel(self: *Refcounts, hw: HWAddr) !void {
        self.mu.lock();
        defer self.mu.unlock();
        const key = pagePrefix(hw);
        const covered = self.coveringLocked(hw);
        if (covered == 0) {
            try self.counts.put(key, -1);
            return;
        }
        // Already the kernel's: a caller that reserved it first still succeeds.
        if (covered == -1 and self.counts.getPtr(key) != null) return;
        return error.NotEmpty;
    }

    /// cancelKernel undoes a failed `takeKernel`, returning the page to free.
    pub fn cancelKernel(self: *Refcounts, hw: HWAddr) void {
        self.mu.lock();
        defer self.mu.unlock();
        const key = pagePrefix(hw);
        const count = self.counts.getPtr(key) orelse return;
        if (count.* == -1) _ = self.counts.remove(key);
    }

    /// releaseKernel returns a kernel page with no extra references to free,
    /// failing while any index entry still points at it.
    pub fn releaseKernel(self: *Refcounts, hw: HWAddr) !void {
        self.mu.lock();
        defer self.mu.unlock();
        const key = pagePrefix(hw);
        const count = self.counts.getPtr(key) orelse return error.NotMapped;
        if (count.* != -1) return error.NotEmpty;
        _ = self.counts.remove(key);
    }

    /// refKernel adds one kernel reference to `hw` (an index entry points at
    /// it).
    pub fn refKernel(self: *Refcounts, hw: HWAddr) !void {
        self.mu.lock();
        defer self.mu.unlock();
        const key = pagePrefix(hw);
        const count = self.counts.getPtr(key) orelse return error.NotMapped;
        if (count.* >= 0) return error.NotMapped;
        count.* -= 1;
    }

    /// unrefKernel drops one kernel reference from `hw`.
    pub fn unrefKernel(self: *Refcounts, hw: HWAddr) void {
        self.mu.lock();
        defer self.mu.unlock();
        const key = pagePrefix(hw);
        const count = self.counts.getPtr(key) orelse return;
        if (count.* < -1) count.* += 1;
    }

    /// countOf reports the raw signed count of the hardware page at `hw`. A
    /// positive value is userspace mappings, a negative value kernel
    /// references, and 0 a free page.
    pub fn countOf(self: *Refcounts, hw: HWAddr) i64 {
        self.mu.lock();
        defer self.mu.unlock();
        return self.coveringLocked(hw);
    }

    pub fn deinit(self: *Refcounts) void {
        self.counts.deinit();
    }
};

/// pagePrefix names the single hardware page at `hw` as a `MemPrefix`.
fn pagePrefix(hw: HWAddr) cap.MemPrefix {
    return .{ .start = @intCast(hw), .log_size = Space.PAGE_LOG_BYTES };
}

/// releaseRef is the `forEachPage` visitor that drops one page's reference. It
/// is how `unmapAll` releases the references an environment held without a
/// separate mount list.
fn releaseRef(refs: *Refcounts, _: u64, hw: u64) void {
    refs.release(hw);
}

const Locks = struct {
    /// mu guards the whole park index.
    mu: Spin = .{},
    /// locked holds every parked `(addr, id)`. The belief is not stored: it is
    /// read back from the guest's own watch set when the env is woken.
    locked: Tree,

    const Tree = ordered.BTreeMap(Key, void, lockLess, 8);

    pub fn init(a: std.mem.Allocator) Locks {
        return .{
            .locked = .init(a),
        };
    }

    /// add parks `id` on the word at `addr`.
    pub fn add(self: *Locks, a: std.mem.Allocator, id: ID, addr: HWAddr) !void {
        _ = a;
        self.mu.lock();
        defer self.mu.unlock();
        try self.locked.put(.{ .addr = addr, .id = id }, {});
    }

    /// Locks indexes parked environments by the physical address they watch, so a
    /// wake finds its waiters directly instead of scanning every `Env`.
    /// LockKey names one parked waiter: the physical word it watches and the
    /// environment parked on it. Ordering by `(addr, id)` makes the waiters on one
    /// word a contiguous run, so a wake can stop as soon as the address changes.
    const Key = extern struct {
        addr: HWAddr align(4),
        id: ID align(4),
    };

    fn lockLess(a: Key, b: Key) std.math.Order {
        if (a.addr != b.addr) return if (a.addr < b.addr) .lt else .gt;
        if (a.id != b.id) return if (a.id < b.id) .lt else .gt;
        return .eq;
    }

    /// drop removes `id` from every address it is parked on.
    pub fn drop(self: *Locks, a: std.mem.Allocator, id: ID) void {
        self.mu.lock();
        defer self.mu.unlock();
        var doomed: std.ArrayListUnmanaged(Key) = .empty;
        defer doomed.deinit(a);
        var it = self.locked.iterator() catch return;
        defer it.deinit();
        while (true) {
            const entry = (it.next() catch break) orelse break;
            if (entry.key.id == id) doomed.append(a, entry.key) catch {};
        }
        for (doomed.items) |key| _ = self.locked.remove(key);
    }

    /// popAt removes and returns one waiter parked at `addr`, or null when none
    /// is. The tree is ordered by address, so the scan stops at the first
    /// address past `addr`.
    pub fn popAt(self: *Locks, addr: HWAddr) ?ID {
        self.mu.lock();
        defer self.mu.unlock();
        var found: ?Key = null;
        var it = self.locked.iterator() catch return null;
        defer it.deinit();
        while (true) {
            const entry = (it.next() catch break) orelse break;
            if (entry.key.addr == addr) {
                found = entry.key;
                break;
            }
            if (entry.key.addr > addr) break;
        }
        if (found) |key| {
            _ = self.locked.remove(key);
            return key.id;
        }
        return null;
    }

    /// containsIden reports whether `id` is parked anywhere.
    pub fn containsIden(self: *Locks, id: ID) bool {
        self.mu.lock();
        defer self.mu.unlock();
        var it = self.locked.iterator() catch return false;
        defer it.deinit();
        while (true) {
            const entry = (it.next() catch break) orelse break;
            if (entry.key.id == id) return true;
        }
        return false;
    }

    pub fn deinit(self: *Locks) void {
        self.locked.deinit();
    }
};

/// readWatch decodes watch `i` of the set at guest address `ptr`. The watch
/// layout is fixed and mirrors `faayn.WatchAny`: a tagged address then the
/// belief, so the kernel never needs the whole set in its own memory.
fn readWatch(space: *Space, ptr: u64, i: u64) !faayn.WatchAny {
    const base = ptr + i * @sizeOf(faayn.WatchAny);
    const wire_addr = try space.loadW(base);
    const wire_belief = try space.loadW(base + 8);
    return faayn.WatchAny.fromWire(@intCast(wire_addr), wire_belief);
}

/// roundUp rounds `n` up to a whole `page`.
fn roundUp(n: usize, page: usize) usize {
    return (n + page - 1) / page * page;
}
