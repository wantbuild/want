const std = @import("std");
const builtin = @import("builtin");
const dev = @import("dnu/dev");
const faayn = @import("dnu/faayn");
const mach = @import("dnu/mach");
const Map = @import("map.zig").Map;
const RadixTable = @import("radix.zig").RadixTable;
const pubsub = @import("pubsub.zig");
const PubSub = pubsub.PubSub(pubsub.default_bucket_count, pubsub.default_ring_len);

const svc = @import("dnu/svc");
const cap = svc.cap;
const pagetable = svc.pagetable;
const ecall = svc.ecall;
const ECallConfig = svc.kernel.ECallConfig;
const kernel_service = @import("service.zig");
const KernelServer = svc.kernel.Server;
const ComputeSlice = cap.ComputeSlice;
const ThreadSlice = cap.ThreadSlice;

/// ID identifies an environment.
pub const ID = cap.Identity;

/// HWAddr is a physical device address.
pub const HWAddr = u64;

/// DeviceRegion is a hardware memory range backed by an external device.
/// `to_device` is asserted when a guest notify resolves inside the range;
/// `from_device` advances the region's wake epoch when the host asserts it.
pub const DeviceRegion = struct {
    start: HWAddr,
    len: u64,
    to_device: u32 = 0,
    from_device: u32 = 0,
};

/// LineOps are the machine hooks behind DeviceRegion lines.
pub const LineOps = struct {
    ctx: ?*anyopaque = null,
    /// notify asserts an outgoing guest -> device line.
    notify: *const fn (ctx: ?*anyopaque, line: u32) void,
    /// poll consumes/reports a pending incoming device -> guest line event.
    poll: *const fn (ctx: ?*anyopaque, line: u32) bool,
};

/// Route is one bound device interrupt: the physical futex word an interrupt on
/// the line wakes, and the environment that bound it.
const Route = struct {
    addr: HWAddr,
    owner: ID,
};

const Thread = @import("root.zig").Thread;
const Space = @import("root.zig").Space;
const CACHE_LINE_BYTES = 64;
const EnvTable = RadixTable(u32, *align(Space.PAGE_BYTES) VMEnv);
/// ROOT_LEVEL is the top radix level of every supported machine page table.
const ROOT_LEVEL: u4 = 3;
const max_watchers: usize = 64;
const AWAIT_TOO_MANY: u32 = faayn.await_too_many;

/// active_kernel lets contended spinlocks, via the mach TLB service hook,
/// acknowledge an in-flight TLB shootdown on the core they are spinning on.
var active_kernel: ?*Kernel = null;
fn tlbServiceHook() void {
    if (active_kernel) |k| k.serviceTlbShootdown(mach.currentCore());
}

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
    /// device_regions are the trusted external-device memory ranges. The boot
    /// supplies them out of band; userspace never names or edits this list.
    device_regions: []const DeviceRegion = &.{},
    /// line_ops drive DeviceRegion to_device/from_device lines when present.
    line_ops: ?LineOps = null,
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
        while (!self.mu.tryLock()) {
            mach.serviceTlbShootdown();
            std.atomic.spinLoopHint();
        }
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
    /// envs maps every live identity to its environment. It is a sparse radix
    /// table keyed by the dense u32 identities, so lookup is O(1) worst-case
    /// and the kernel never pays for a hash collision or a full-table scan.
    envs: EnvTable,
    /// wake_pubsub logs notified hardware addresses for user futex/event waits.
    wake_pubsub: *PubSub,
    /// ecall_pubsub logs progress on handler VMEnvs for forwarded-ecall waits.
    ecall_pubsub: *PubSub,
    /// irq_routes maps a machine IRQ number to the physical futex word a bound
    /// driver parks on. An interrupt on a routed line wakes that word; the
    /// driver never handles the interrupt itself.
    irq_routes: IrqRoutes,
    /// device_epoch advances whenever any incoming device line is polled.
    /// Awaiters snapshot it at registration and recheck their words whenever
    /// it changes; unchanged words stay parked.
    device_epoch: u64 = 0,
    /// refcounts counts the live mounts of each hardware page. Every `mount`
    /// takes a page reference and every `unmount` drops one, so `unmapAll` and
    /// `destroy` release exactly what an environment held. The kernel needs the
    /// count to know when a hardware page has no user left before it hands a
    /// control block back or frees it.
    refcounts: Refcounts,
    /// cores is one scheduler per core.
    cores: []Core,
    /// service_mu serializes draining an environment's kernel capability
    /// server. Cause-walking can bring several cores to the same blocked
    /// environment at once; the pipe is single-consumer and handlers are not
    /// reentrant.
    service_mu: Spin = .{},
    /// tlb_mu serializes cross-core TLB shootdowns.
    tlb_mu: std.atomic.Mutex = .unlocked,
    /// tlb_epoch is incremented for each shootdown and published to all cores.
    tlb_epoch: std.atomic.Value(u64) = .init(0),
    /// tlb_addr and tlb_len describe the range of the current shootdown.
    tlb_addr: u64 = 0,
    tlb_len: u64 = 0,
    /// tlb_acked records the last shootdown epoch each core has flushed.
    tlb_acked: []std.atomic.Value(u64) = &.{},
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
        for (env.device_regions, 0..) |r, i| {
            if (r.len == 0 or r.start > std.math.maxInt(u64) - r.len) return error.InvalidDeviceRegion;
            for (env.device_regions[0..i]) |prev| {
                if (r.start < prev.start + prev.len and prev.start < r.start + r.len)
                    return error.InvalidDeviceRegion;
            }
        }
        mach.setTlbServiceHook(&tlbServiceHook);
        const a = env.allocator;
        const secret = try a.create([32]u8);
        errdefer a.destroy(secret);
        try env.random(secret);
        const wake_pubsub = try a.create(PubSub);
        errdefer a.destroy(wake_pubsub);
        wake_pubsub.init();
        const ecall_pubsub = try a.create(PubSub);
        errdefer a.destroy(ecall_pubsub);
        ecall_pubsub.init();
        const cores = try a.alloc(Core, num_cores);
        for (cores) |*core| {
            core.* = .{
                .shared = .{ .mu = .{}, .sched = Schedule.init(a) },
                .local = .{ .pos = 0 },
            };
        }
        const tlb_acked = try a.alloc(std.atomic.Value(u64), num_cores);
        for (tlb_acked) |*slot| slot.* = .init(0);
        return .{
            .env = env,
            .a = a,
            .secret = secret,
            .config = config,
            .cores = cores,
            .tlb_acked = tlb_acked,
            .envs = EnvTable.init(a),
            .wake_pubsub = wake_pubsub,
            .ecall_pubsub = ecall_pubsub,
            .refcounts = try Refcounts.init(a),
            .irq_routes = IrqRoutes.init(a),
        };
    }

    pub fn deinit(self: *Kernel) void {
        const Cleanup = struct {
            fn run(k: *Kernel, env: *VMEnv) void {
                if (env.kernel) |srv| {
                    srv.async.deinitPending();
                    k.a.destroy(srv);
                }
                if (env.kernel_buf) |buf| k.a.free(buf);
                env.vm.space.deinit();
            }
        };
        self.envs.forEach(self, Cleanup.run);
        self.refcounts.deinit();
        self.irq_routes.deinit();
        self.envs.deinit();
        self.a.destroy(self.wake_pubsub);
        self.a.destroy(self.ecall_pubsub);
        for (self.cores) |*core| core.shared.sched.deinit();
        self.a.free(self.cores);
        self.a.free(self.tlb_acked);
        std.crypto.secureZero(u8, self.secret);
        self.a.destroy(self.secret);
        self.* = undefined;
    }

    /// flushLocal invalidates `[addr, addr + len)` on the calling core.
    fn flushLocal(addr: u64, len: u64) void {
        if (len == 0) return;
        if (len >= 64 * Space.PAGE_BYTES) {
            mach.flushTlb();
        } else {
            mach.invalidateRange(addr, len);
        }
    }

    /// serviceTlbShootdown flushes the current shootdown on `core_id` and
    /// records that this core has observed it.
    fn serviceTlbShootdown(self: *Kernel, core_id: u32) void {
        if (core_id >= self.tlb_acked.len) return;
        const epoch = self.tlb_epoch.load(.acquire);
        if (epoch == 0) return;
        if (self.tlb_acked[core_id].load(.acquire) == epoch) return;
        const addr = self.tlb_addr;
        const len = self.tlb_len;
        flushLocal(addr, len);
        self.tlb_acked[core_id].store(epoch, .release);
    }

    /// shootdownTlb invalidates `[addr, addr + len)` on every core. It sends an
    /// IPI to guest-running cores and wakes idle run loops so each core notices
    /// the pending epoch and acknowledges it before the caller returns.
    pub fn shootdownTlb(self: *Kernel, addr: u64, len: u64) void {
        if (len == 0) return;
        active_kernel = self;
        if (builtin.os.tag != .freestanding or self.cores.len <= 1) {
            flushLocal(addr, len);
            return;
        }
        const self_core = mach.currentCore();
        while (!self.tlb_mu.tryLock()) {
            self.serviceTlbShootdown(self_core);
            std.atomic.spinLoopHint();
        }
        defer self.tlb_mu.unlock();
        const epoch = self.tlb_epoch.load(.monotonic) +% 1;
        self.tlb_addr = addr;
        self.tlb_len = len;
        flushLocal(addr, len);
        self.tlb_epoch.store(epoch, .release);
        self.wakeAll();
        mach.sendTlbIpi();
        var core_id: u32 = 0;
        while (core_id < self.cores.len) : (core_id += 1) {
            if (core_id == self_core) continue;
            while (self.tlb_acked[core_id].load(.acquire) != epoch) {
                std.atomic.spinLoopHint();
            }
        }
    }

    /// run drives the round-robin schedule on `core_id` until the kernel shuts
    /// down. When there is no runnable work it idles the core; another core
    /// that makes work for it is responsible for waking it.
    pub fn run(self: *Kernel, core_id: u32) !void {
        if (core_id >= self.cores.len) return error.CoreNotFound;
        active_kernel = self;
        const core = &self.cores[core_id];
        while (!self.shutdown.load(.acquire)) {
            core.wake_pending.store(false, .release);
            self.serviceTlbShootdown(core_id);
            // The kernel runs with interrupts disabled, so a device line is
            // serviced by polling the controller on every pass. This is what
            // wakes a driver parked on a bound futex.
            _ = self.pollDeviceLines();
            _ = self.pollInterrupts(core_id);
            const slots = core.slotCount();
            if (slots == 0) {
                self.env.idle(core_id);
                continue;
            }
            var progressed = false;
            var remaining = slots;
            while (remaining > 0) : (remaining -= 1) {
                const next = core.nextSlot(core.local.pos) orelse break;
                const slot = next.slot;
                const ent = next.ent;
                core.local.pos = slot;
                const env = self.lookup(ent.iden) orelse continue;
                // A done environment leaves the schedule, so `run` ends when
                // the last one does.
                if (env.isDone()) {
                    core.unset(.{ .phase = slot, .len = ent.len }, ent.iden) catch {};
                    continue;
                }
                // The slot belongs to this environment: run it, or spend it on
                // whatever blocks it. When the budget is gone the core moves on.
                const budget = self.config.round_cycles * @as(u64, ent.len) / Schedule.round_units;
                var worked = self.advance(core_id, core, self.env.runner, ent.iden, env, budget).progress;
                if (self.serviceCap(ent.iden)) worked = true;
                if (worked) progressed = true;
            }
            // A full pass with no progress means every remaining environment is
            // parked. Sleep until another core wakes us; do not spin.
            if (!progressed) {
                _ = self.pollInterrupts(core_id);
                if (!core.wake_pending.swap(false, .acquire)) {
                    self.env.idle(core_id);
                }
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
        // claimControl accepts a free page or one the boot explicitly
        // reserved, and rejects a page already serving as a control block or
        // page-table node. That makes a repeated create with the same page a
        // clean failure instead of overwriting a live environment.
        try self.refcounts.claimControl(block);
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
        try self.refcounts.reserveKernel(block);
    }

    /// initEnv fills in `env` in place and records it under a fresh identity.
    fn initEnv(self: *Kernel, caller: ID, env: *align(Space.PAGE_BYTES) VMEnv, root: ?cap.PttNode, config: ?ECallConfig) !ID {
        const id = self.nextID();
        if (root) |r| {
            // Caller-built tree: take a reference on the root and never
            // allocate a table for this environment. The root must be a live
            // page-table node run at the top radix level.
            if (r.level != ROOT_LEVEL or r.count == 0) return error.NotMapped;
            self.ensureNodeZeroed(r.base, @intCast(r.level)) catch return error.NotMapped;
            self.refcounts.refKernel(r.base) catch return error.NotMapped;
            errdefer self.refcounts.unrefKernel(r.base);
            const root_kva = self.env.mount(null, r.base, Space.PAGE_BYTES) catch return error.NotMapped;
            env.* = .{
                .id = id,
                .parent = caller,
                .ptnode_root = r,
                .vm = .{ .thread = .{}, .space = Space.initRoot(root_kva, self.a) },
            };
        } else {
            env.* = .{
                .id = id,
                .parent = caller,
                .vm = .{ .thread = .{}, .space = Space.init(self.a) },
            };
        }
        errdefer env.vm.space.deinit();
        // An external root can carry kernel-owned tables the machine added
        // when it adopted the root (arm64's identity block), so register them
        // before any ptnode operation descends through them.
        if (env.vm.space.external) self.registerSpaceTables(env);
        if (config) |cfg| env.ecall = try self.attachEcall(caller, cfg);
        self.envs_mu.lock();
        defer self.envs_mu.unlock();
        try self.envs.put(id, env);
        return id;
    }

    fn nextID(self: *Kernel) ID {
        while (true) {
            const id = self.last_id.fetchAdd(1, .seq_cst) +% 1;
            // Identity 0 is the kernel; skip it if the counter ever wraps.
            if (id != 0) return id;
        }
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

    /// computeIn returns an owned span of `id`'s schedule on `core` that lies
    /// inside `[offset, offset + length)`, or `NoComputeFound`. The returned
    /// slice is always a subset of a span the identity currently owns, never a
    /// bare window, so a caller cannot reach compute that is not `id`'s. To
    /// enumerate everything `id` owns, advance `offset` to the returned slice's
    /// end and call again.
    pub fn computeIn(self: *Kernel, id: ID, core: u32, offset: u32, length: u32) !ComputeSlice {
        if (core >= self.cores.len or length == 0) return error.NoComputeFound;
        if (offset > std.math.maxInt(u8)) return error.NoComputeFound;
        const c = &self.cores[core];
        c.lock();
        const owned = c.shared.sched.ownedSlice(id, @intCast(offset));
        c.unlock();
        const s = owned orelse return error.NoComputeFound;
        const win_hi = @min(@as(u64, offset) + length, Schedule.round_units);
        const lo = @max(@as(u64, s.phase), @as(u64, offset));
        const hi = @min(@as(u64, s.phase) + s.len, win_hi);
        if (lo >= hi) return error.NoComputeFound;
        return .{ .core = core, .slice = .{ .phase = @intCast(lo), .len = @intCast(hi - lo) } };
    }

    /// mount maps the hardware pages named by `hw` at `at` in `id`'s address
    /// space. It goes through the `Space` abstraction and never touches the
    /// root pointer itself. The environment is locked while its space changes,
    /// and every page it maps takes a reference in the kernel's refcounts.
    pub fn mount(self: *Kernel, id: ID, at: u64, hw: HWAddr, bytes: u64) !void {
        const env = self.lookup(id) orelse return error.EnvNotFound;
        try env.mount(&self.refcounts, at, hw, bytes);
        if (env.vm.space.external) self.registerSpaceTables(env);
    }

    fn registerSpaceTables(self: *Kernel, env: *VMEnv) void {
        const TableCtx = struct {
            refs: *Refcounts,
            fn visit(ctx: *@This(), hw: u64, level: u4) void {
                ctx.refs.registerSpaceNode(hw, level) catch {};
            }
        };
        var ctx = TableCtx{ .refs = &self.refcounts };
        env.vm.space.forEachTable(&ctx, TableCtx.visit);
    }

    fn forgetSpaceTables(self: *Kernel, env: *VMEnv) void {
        const TableCtx = struct {
            refs: *Refcounts,
            fn visit(ctx: *@This(), hw: u64, level: u4) void {
                _ = level;
                ctx.refs.forgetSpaceNode(hw);
            }
        };
        var ctx = TableCtx{ .refs = &self.refcounts };
        env.vm.space.forEachTable(&ctx, TableCtx.visit);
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
        env.lock();
        defer env.unlock();

        const page_bytes: u64 = Space.PAGE_BYTES;
        const first = std.mem.alignBackward(u64, addr, page_bytes);
        const end = std.math.add(u64, addr, len) catch return error.NotMapped;
        if (end > std.math.maxInt(u64) - (page_bytes - 1)) return error.NotMapped;
        const last = std.mem.alignForward(u64, end, page_bytes);
        if (last <= first) return error.NotMapped;
        const count = (last - first) >> Space.PAGE_LOG_BYTES;
        const bytes = std.math.mul(u64, count, page_bytes) catch return error.NotMapped;

        const head = self.resolveEnvAddr(env, first) catch return error.NotMapped;
        var i: u64 = 1;
        while (i < count) : (i += 1) {
            const hw = self.resolveEnvAddr(env, first + i * page_bytes) catch return error.NotMapped;
            // A capability names one run, so the pages must be next to each
            // other in hardware, not merely next to each other here.
            if (hw != head + i * page_bytes) return error.NotContiguous;
        }

        if (bytes & (bytes - 1) != 0) return error.NotContiguous;
        return .{
            .start = @intCast(head),
            .log_size = @intCast(std.math.log2_int(u64, bytes)),
        };
    }

    /// spanFrom names the contiguous hardware run behind `[addr, addr+len)` in
    /// the page table rooted at `node`. It is the page-table twin of
    /// `mintSpace`: it walks the entries instead of the `Space`, so it works
    /// for a caller that names the tree rather than the environment.
    pub fn spanFrom(self: *Kernel, node: cap.PttNode, addr: u64, len: u64) cap.Error!cap.MemPrefix {
        if (len == 0) return error.CapDecryptFailed;
        const page_bytes: u64 = Space.PAGE_BYTES;
        const first = std.mem.alignBackward(u64, addr, page_bytes);
        const end = std.math.add(u64, addr, len) catch return error.NotMapped;
        const last = std.mem.alignForward(u64, end, page_bytes);
        const count = (last - first) >> Space.PAGE_LOG_BYTES;
        if (count == 0) return error.NotMapped;
        var head: u64 = 0;
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            const hw = try self.frameAt(node, first + i * page_bytes);
            if (i == 0) head = hw else if (hw != head + i * page_bytes) return error.NotContiguous;
        }
        const bytes = count * page_bytes;
        if (bytes & (bytes - 1) != 0) return error.NotContiguous;
        return .{
            .start = @intCast(head),
            .log_size = @intCast(std.math.log2_int(u64, bytes)),
        };
    }

    /// frameAt reads the hardware frame the page table rooted at `node` maps
    /// `va` to, descending index nodes and blocks to a leaf.
    fn frameAt(self: *Kernel, node: cap.PttNode, va: u64) cap.Error!u64 {
        var cur = node;
        var l: u5 = 3;
        while (l > 0) : (l -= 1) {
            const entry = try self.ptnodeGet(0, cur, 0, pagetable.vpn(va, l));
            switch (entry.kind) {
                .node => cur = .{
                    .base = @intCast(entry.phys),
                    .count = entry.count,
                    .level = @intCast(entry.level),
                },
                .frame => {
                    const block_bytes = @as(u64, 1) << @intCast(12 + 9 * @as(u6, l));
                    const base = va & ~(block_bytes - 1);
                    return @as(u64, entry.phys) + (va - base);
                },
                else => return error.NotMapped,
            }
        }
        const leaf = try self.ptnodeGet(0, cur, 0, pagetable.vpn(va, 0));
        if (leaf.kind != .frame) return error.NotMapped;
        return leaf.phys + (va & (Space.PAGE_BYTES - 1));
    }

    /// resolveEnvAddr maps a virtual word in `env` to its hardware address,
    /// walking the caller-provided page-table tree when there is one. The
    /// machine `Space` cannot decode block entries or external roots.
    fn resolveEnvAddr(self: *Kernel, env: *VMEnv, va: u64) !u64 {
        if (env.ptnode_root) |root| return self.frameAt(root, va);
        return env.vm.space.resolve(va);
    }

    /// readEnvWord reads a little-endian guest word through the environment's
    /// page tables, so block mappings and external roots are decoded the same
    /// way for watch and futex registration.
    fn readEnvWord(self: *Kernel, env: *VMEnv, addr: u64) !u64 {
        if (addr > std.math.maxInt(u64) - 8) return error.OutOfBounds;
        var v: u64 = 0;
        var i: u64 = 0;
        while (i < 8) : (i += 1) {
            const phys = try self.resolveEnvAddr(env, addr + i);
            const page_bytes = Space.PAGE_BYTES;
            const page_hw = std.mem.alignBackward(u64, phys, page_bytes);
            const kva = try self.env.mount(null, page_hw, page_bytes);
            const page: [*]const u8 = @ptrFromInt(kva);
            const b = page[@intCast(phys & (page_bytes - 1))];
            v |= @as(u64, b) << @intCast(8 * i);
        }
        return v;
    }

    /// readEnvWatch decodes watch `i` of the set at guest address `ptr`.
    fn readEnvWatch(self: *Kernel, env: *VMEnv, ptr: u64, i: u64) !faayn.WatchAny {
        const off = std.math.mul(u64, i, @sizeOf(faayn.WatchAny)) catch return error.OutOfBounds;
        const base = std.math.add(u64, ptr, off) catch return error.OutOfBounds;
        const wire_addr = try self.readEnvWord(env, base);
        const wire_belief = try self.readEnvWord(env, base + 8);
        return faayn.WatchAny.fromWire(@intCast(wire_addr), wire_belief);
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
    pub fn waitFor(self: *Kernel, caller: ID, target: ID) cap.Error!?svc.kernel.Stop {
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
        // Claim the environment for teardown under its lock. This refuses a
        // running environment even when its space is caller-built (where the
        // page-table walk below is skipped), and makes concurrent destroys
        // agree on one winner instead of double-freeing the control block.
        env.lock();
        switch (env.status) {
            .running, .destroying => {
                env.unlock();
                return error.NotMapped;
            },
            else => {
                self.clearWatchersLocked(env);
                self.clearEcallWaitLocked(env);
                env.status = .{ .destroying = .{} };
            },
        }
        env.unlock();

        // A kernel-owned space releases its mounts by walking; a caller-built
        // space is the caller's to unwind, and walking it is not the kernel's
        // job. Leaked references are safe: a referenced page is never reused.
        if (!env.vm.space.external) {
            env.unmapAll(&self.refcounts) catch return error.NotMapped;
        }
        self.unschedule(target);
        // Remove from the identity table before tearing down the control
        // block, so no new lookup can observe it mid-destroy.
        self.envs_mu.lock();
        _ = self.envs.remove(target);
        self.envs_mu.unlock();
        if (env.kernel) |srv| {
            srv.async.deinitPending();
            self.a.destroy(srv);
        }
        if (env.kernel_buf) |buf| self.a.free(buf);
        var last_root = true;
        if (env.ptnode_root) |r| last_root = self.refcounts.unrefKernelLast(r.base);
        if (env.vm.space.external and last_root) self.forgetSpaceTables(env);
        env.vm.space.deinit();
        // The environment lives in its control block; translate its kernel
        // address back to the hardware page the capability names.
        const hw = self.env.resolve(null, @intFromPtr(env)) catch @intFromPtr(env);
        // Zero the control page while the kernel still owns it, then hand the
        // page back. Clearing it before releasing avoids racing a concurrent
        // claim of the same free page.
        const page: [*]u8 = @ptrFromInt(@intFromPtr(env));
        @memset(page[0..@intCast(Space.PAGE_BYTES)], 0);
        self.refcounts.releaseKernel(hw) catch return error.NotEmpty;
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
    pub fn getRoot(self: *Kernel, target: ID) cap.Error!pagetable.NodeInfo {
        const env = self.lookup(target) orelse return error.NotMapped;
        const r = env.ptnode_root orelse return error.NotMounted;
        return .{ .base = r.base, .count = r.count, .level = r.level };
    }

    /// setRoot installs `root` as `target`'s caller-provided page-table root.
    pub fn setRoot(self: *Kernel, target: ID, root: cap.PttNode) cap.Error!void {
        const env = self.lookup(target) orelse return error.NotMapped;
        if (root.level != ROOT_LEVEL or root.count == 0) return error.BadIndex;
        env.lock();
        defer env.unlock();
        if (env.isRunningLocked()) return error.NotMapped;
        self.ensureNodeZeroed(root.base, @intCast(root.level)) catch return error.NotMapped;
        self.refcounts.refKernel(root.base) catch return error.NotMapped;
        errdefer self.refcounts.unrefKernel(root.base);
        const root_kva = self.env.mount(null, root.base, Space.PAGE_BYTES) catch return error.NotMapped;
        if (env.ptnode_root) |old| self.refcounts.unrefKernel(old.base);
        env.vm.space.deinit();
        env.ptnode_root = root;
        env.vm.space = Space.initRoot(root_kva, self.a);
    }

    /// ptnodeCreate turns a run of frames named by `mem` into page-table nodes
    /// at `level`, refusing any page that is still referenced.
    pub fn ptnodeCreate(self: *Kernel, caller: ID, mem: cap.MemPrefix, count: u16, level: u8) cap.Error!pagetable.NodeInfo {
        _ = caller;
        if (level > 3) return error.BadIndex;
        if (count == 0 or !std.math.isPowerOfTwo(count)) return error.BadIndex;
        if (mem.log_size < Space.PAGE_LOG_BYTES) return error.BadIndex;
        const page_bytes: u64 = Space.PAGE_BYTES;
        if ((@as(u64, mem.start) & (page_bytes - 1)) != 0) return error.BadIndex;
        if (mem.bytes() != @as(u64, count) * page_bytes) return error.BadIndex;
        const hw: u64 = mem.start;
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            self.refcounts.claimNode(hw + i * page_bytes, @intCast(level)) catch {
                self.releaseClaimedNodes(hw, i);
                return error.NotEmpty;
            };
        }
        // Node pages are zeroed lazily, before the page can be read, written,
        // installed as a root, or linked into a parent. That keeps the kernel
        // sanitization mandatory while not faulting unused pool pages.
        return .{ .base = hw, .count = count, .level = level };
    }

    fn releaseClaimedNodes(self: *Kernel, hw: u64, count: u64) void {
        const page_bytes: u64 = Space.PAGE_BYTES;
        var i: u64 = 0;
        while (i < count) : (i += 1) self.refcounts.cancelKernel(hw + i * page_bytes);
    }

    /// ptnodeDestroy turns a node run back into the frame prefix it was made
    /// from, failing while any node is still referenced.
    pub fn ptnodeDestroy(self: *Kernel, caller: ID, node: cap.PttNode) cap.Error!cap.MemPrefix {
        _ = caller;
        const page_bytes: u64 = Space.PAGE_BYTES;
        if (node.count == 0 or !std.math.isPowerOfTwo(node.count)) return error.BadIndex;
        if ((@as(u64, node.base) & (page_bytes - 1)) != 0) return error.BadIndex;
        const hw: u64 = node.base;
        self.refcounts.destroyNodes(hw, node.count, node.level) catch |err| switch (err) {
            error.NotEmpty => return error.NotEmpty,
            else => return error.NotMapped,
        };
        return .{ .start = @intCast(hw), .log_size = @intCast(std.math.log2_int(u64, @as(u64, node.count) * page_bytes)) };
    }

    /// ensureNodeZeroed validates a node page and clears it once before any
    /// page-table entry can observe it. The refcount lock is held across the
    /// clear so two cores cannot expose a half-zeroed node.
    fn ensureNodeZeroed(self: *Kernel, page_hw: u64, level: u4) cap.Error!void {
        self.refcounts.mu.lock();
        defer self.refcounts.mu.unlock();
        const kp = self.refcounts.kernel.getPtr(page_hw) orelse return error.NotMapped;
        if ((kp.owner != .node and kp.owner != .space_node) or kp.level != level) return error.NotMapped;
        if (kp.zeroed) return;
        const kva = self.env.mount(null, page_hw, Space.PAGE_BYTES) catch return error.NotMapped;
        const t: [*]Space.Entry = @ptrFromInt(kva);
        @memset(t[0..512], 0);
        kp.zeroed = true;
    }

    /// nodePage validates that `node`'s `index`-th page is still a live node
    /// page at `node.level`, zeroes it on first use, and returns its entries.
    fn nodePage(self: *Kernel, node: cap.PttNode, index: u16) cap.Error![*]Space.Entry {
        if (index >= node.count) return error.BadIndex;
        const page_bytes: u64 = Space.PAGE_BYTES;
        const page_hw = @as(u64, node.base) + @as(u64, index) * page_bytes;
        try self.ensureNodeZeroed(page_hw, node.level);
        const kva = self.env.mount(null, page_hw, page_bytes) catch return error.NotMapped;
        return @ptrFromInt(kva);
    }

    /// frameHw validates a page range inside a frame capability and returns
    /// the hardware address of its first page.
    fn frameHw(frame: cap.MemPrefix, frame_off: u32, pages: u64) cap.Error!u64 {
        const page_bytes: u64 = Space.PAGE_BYTES;
        if (frame.log_size < Space.PAGE_LOG_BYTES) return error.BadIndex;
        if ((@as(u64, frame.start) & (page_bytes - 1)) != 0) return error.BadIndex;
        const total_pages = frame.bytes() >> Space.PAGE_LOG_BYTES;
        const end_off = @as(u64, frame_off) + pages;
        if (end_off < frame_off or end_off > total_pages) return error.BadIndex;
        return @as(u64, frame.start) + @as(u64, frame_off) * page_bytes;
    }

    fn releaseEntry(self: *Kernel, level: u4, e: Space.Entry) void {
        if (!Space.entryPresent(e)) return;
        const phys = Space.entryPaddr(e);
        if (level == 0) {
            self.refcounts.release(phys);
        } else if (Space.entryIsBlock(e, level)) {
            self.refcounts.releaseBlock(phys, level);
        } else {
            self.refcounts.unrefKernel(phys);
        }
    }

    /// ptnodePutEntry installs a leaf mapping in `node`, entry `slot`, backed
    /// by `frame`.
    pub fn ptnodePutEntry(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, prot: pagetable.Prot) cap.Error!void {
        _ = caller;
        if (slot >= 512) return error.BadIndex;
        if (node.level != 0) return error.BadIndex;
        const frame_hw = try frameHw(frame, frame_off, 1);
        const t = try self.nodePage(node, index);
        self.refcounts.acquire(frame_hw) catch return error.NotEmpty;
        const old = t[slot];
        t[slot] = Space.encodeLeaf(frame_hw, .{ .read = prot.read, .write = prot.write, .execute = prot.execute });
        self.releaseEntry(node.level, old);
    }

    /// ptnodePutRange installs `count` consecutive leaf mappings in `node`,
    /// starting at `slot`, backed by `count` pages of `frame` from page
    /// `frame_off`. The kernel loops, but `count` is bounded by one table.
    pub fn ptnodePutRange(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, count: u16, prot: pagetable.Prot) cap.Error!void {
        _ = caller;
        if (count == 0) return;
        if (@as(u32, slot) + @as(u32, count) > 512) return error.BadIndex;
        if (node.level != 0) return error.BadIndex;
        const first_hw = try frameHw(frame, frame_off, count);
        const t = try self.nodePage(node, index);
        const page_bytes: u64 = Space.PAGE_BYTES;
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            self.refcounts.acquire(first_hw + i * page_bytes) catch {
                var j: u64 = 0;
                while (j < i) : (j += 1) self.refcounts.release(first_hw + j * page_bytes);
                return error.NotEmpty;
            };
        }
        const enc = Space.encodeLeaf(first_hw, .{ .read = prot.read, .write = prot.write, .execute = prot.execute });
        i = 0;
        while (i < count) : (i += 1) {
            const dst: usize = @as(usize, slot) + @as(usize, @intCast(i));
            const old = t[dst];
            t[dst] = if (i == 0) enc else Space.encodeLeaf(first_hw + i * page_bytes, .{ .read = prot.read, .write = prot.write, .execute = prot.execute });
            self.releaseEntry(node.level, old);
        }
    }

    /// ptnodePutBlock installs a block mapping at `node`'s entry `slot`,
    /// spanning `2^(9*level)` pages of `frame` from page `frame_off`. The frame
    /// must be aligned to the block's size.
    pub fn ptnodePutBlock(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, level: u4, prot: pagetable.Prot) cap.Error!void {
        _ = caller;
        if (level == 0 or level > Space.max_block_level) return error.BadIndex;
        if (slot >= 512) return error.BadIndex;
        if (node.level != level) return error.BadIndex;
        const size = @as(u64, 1) << @intCast(12 + 9 * @as(u6, level));
        const block_pages = size >> Space.PAGE_LOG_BYTES;
        const frame_hw = try frameHw(frame, frame_off, block_pages);
        if (frame_hw & (size - 1) != 0) return error.BadIndex;
        const t = try self.nodePage(node, index);
        self.refcounts.acquireBlock(frame_hw, level) catch return error.NotEmpty;
        const old = t[slot];
        t[slot] = Space.encodeBlock(frame_hw, level, .{ .read = prot.read, .write = prot.write, .execute = prot.execute });
        self.releaseEntry(node.level, old);
    }

    /// ptnodePutIndex installs an index entry in `node`, entry `slot`, pointing
    /// at `child`.
    pub fn ptnodePutIndex(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16, child: cap.PttNode, child_index: u16) cap.Error!void {
        _ = caller;
        if (slot >= 512) return error.BadIndex;
        if (child.count == 0 or child_index >= child.count) return error.BadIndex;
        if (node.level == 0 or @as(u8, node.level) != @as(u8, child.level) + 1) return error.BadIndex;
        const page_bytes: u64 = Space.PAGE_BYTES;
        const child_page = @as(u64, child.base) + @as(u64, child_index) * page_bytes;
        const t = try self.nodePage(node, index);
        try self.ensureNodeZeroed(child_page, child.level);
        self.refcounts.refKernel(child_page) catch return error.NotMapped;
        const old = t[slot];
        t[slot] = Space.encodeIndex(child_page);
        self.releaseEntry(node.level, old);
    }

    /// ptnodeGet reads `node`, entry `slot` and describes the capability it
    /// names.
    pub fn ptnodeGet(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16) cap.Error!pagetable.EntryInfo {
        _ = caller;
        if (slot >= 512) return error.BadIndex;
        const t = try self.nodePage(node, index);
        const e: Space.Entry = t[slot];
        if (!Space.entryPresent(e)) return error.NotMounted;
        const phys = Space.entryPaddr(e);
        if (node.level == 0 or Space.entryIsBlock(e, node.level)) {
            const prot = Space.entryProt(e);
            // `level` carries the block level for a frame, so a `ptnode_get`
            // of a block entry seals a capability for the whole block rather
            // than one page of it.
            return .{ .kind = .frame, .phys = phys, .level = @intCast(node.level), .read = prot.read, .write = prot.write, .execute = prot.execute };
        }
        return .{ .kind = .node, .phys = phys, .count = 1, .level = @intCast(node.level - 1) };
    }

    /// ptnodeList reads `count` raw entries from `node`, starting at `offset`.
    pub fn ptnodeList(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, offset: u16, count: u16) cap.Error!pagetable.ListResult {
        _ = caller;
        if (count > pagetable.list_count) return error.BadIndex;
        if (@as(u32, offset) + @as(u32, count) > 512) return error.BadIndex;
        const t = try self.nodePage(node, index);
        var result: pagetable.ListResult = .{ .len = count };
        var i: u16 = 0;
        while (i < count) : (i += 1) result.entries[i] = t[offset + i];
        return result;
    }

    /// ptnodeDelete clears `node`, entry `slot`.
    pub fn ptnodeDelete(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16) cap.Error!void {
        _ = caller;
        if (slot >= 512) return error.BadIndex;
        const t = try self.nodePage(node, index);
        const e: Space.Entry = t[slot];
        if (Space.entryPresent(e)) self.releaseEntry(node.level, e);
        t[slot] = 0;
    }

    /// ptnodeDeleteRange clears `count` consecutive entries of `node` in one
    /// call, releasing each present mapping's frame reference once.
    pub fn ptnodeDeleteRange(self: *Kernel, caller: ID, node: cap.PttNode, index: u16, slot: u16, count: u16) cap.Error!void {
        _ = caller;
        if (count == 0) return;
        if (@as(u32, slot) + @as(u32, count) > 512) return error.BadIndex;
        const t = try self.nodePage(node, index);
        var i: u16 = 0;
        while (i < count) : (i += 1) {
            const at: usize = @as(usize, slot) + @as(usize, i);
            const e: Space.Entry = t[at];
            if (Space.entryPresent(e)) self.releaseEntry(node.level, e);
            t[at] = 0;
        }
    }

    /// unschedule removes `id` from every core's schedule, so a removed
    /// environment is never looked up by a run loop again.
    fn unschedule(self: *Kernel, id: ID) void {
        for (self.cores) |*core| {
            core.lock();
            defer core.unlock();
            _ = core.shared.sched.removeAll(id);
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

    /// await handles an AWAIT. The watch array stays in guest memory only for
    /// the duration of registration; resolved watcher slots live in the fixed
    /// array in VMEnv, so a wait never allocates.
    pub fn await(self: *Kernel, caller: ID, len: u64, ptr: u64) void {
        const env = self.lookup(caller) orelse return;
        const core = env.runningCore() orelse 0;
        self.awaitOn(caller, len, ptr, core);
    }

    /// awaitOn registers watches on `core`, which is the core the trapping
    /// caller is running on. The trap path passes its core directly instead of
    /// re-deriving it from the environment status.
    fn awaitOn(self: *Kernel, caller: ID, len: u64, ptr: u64, core: u32) void {
        const env = self.lookup(caller) orelse return;
        if (len == 0 or len > max_watchers) {
            env.setStatus(.{ .preempted = .{} });
            return;
        }
        const n: usize = @intCast(len);
        const wait_mask = self.serviceMask(caller, core);
        env.lock();
        defer env.unlock();
        self.clearWatchersLocked(env);
        env.wait_mask = wait_mask;
        env.wait_cause = 0;
        env.watch_len = 0;
        env.has_device_watch = false;
        env.watch_device_epoch = self.device_epoch;
        env.status = .{ .waiting = .{ .ptr = ptr, .len = @intCast(n) } };

        // 1. Copy and resolve each watch into the fixed slots.
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const watch = self.readEnvWatch(env, ptr, i) catch {
                env.status = .{ .preempted = .{} };
                return;
            };
            const phys = self.resolveEnvAddr(env, watch.address()) catch {
                env.status = .{ .preempted = .{} };
                return;
            };
            env.watchers[i].addr = phys;
            if (self.findDeviceRegion(phys) != null) env.has_device_watch = true;
            const src = self.wake_pubsub.lastSource(phys);
            if (src != 0) env.wait_cause = src;
            self.unmaskRouted(phys);
        }

        // 2. Subscribe the owning core in each bucket and snapshot cursors.
        i = 0;
        while (i < n) : (i += 1) {
            const addr = env.watchers[i].addr;
            env.watch_seq[i] = self.wake_pubsub.seqOf(addr);
            self.wake_pubsub.subscribe(&env.watchers[i], addr, env.wait_mask);
        }
        env.watch_len = @intCast(n);

        // 3. Re-check: a change before registration must wake immediately.
        i = 0;
        while (i < n) : (i += 1) {
            if (self.watchChangedLocked(env, i, ptr)) {
                self.clearWatchersLocked(env);
                env.vm.thread.setRet(@intCast(i));
                env.vm.thread.incrPC();
                env.status = .{ .preempted = .{} };
                return;
            }
        }
    }

    fn watchChangedLocked(self: *Kernel, env: *VMEnv, i: usize, ptr: u64) bool {
        const watch = self.readEnvWatch(env, ptr, i) catch return true;
        const cur = self.readEnvWord(env, watch.address()) catch return true;
        return watch.changed(cur);
    }

    /// clearWatchersLocked removes every active watcher subscription. The
    /// caller must hold env.mu.
    fn clearWatchersLocked(self: *Kernel, env: *VMEnv) void {
        var i: usize = 0;
        while (i < env.watch_len) : (i += 1) {
            self.wake_pubsub.unsubscribe(&env.watchers[i]);
        }
        env.watch_len = 0;
        env.wait_cause = 0;
        env.has_device_watch = false;
    }

    /// clearEcallWaitLocked removes the handler dependency subscription. The
    /// caller must hold env.mu.
    fn clearEcallWaitLocked(self: *Kernel, env: *VMEnv) void {
        if (!env.ecall_wait_active) return;
        self.ecall_pubsub.unsubscribe(&env.ecall_waiter);
        env.ecall_wait_active = false;
    }

    /// exit records that `caller` stopped with `status`.
    pub fn exit(self: *Kernel, caller: ID, status: u64) void {
        const env = self.lookup(caller) orelse return;
        env.finish(status);
        self.publishEcallProgress(env);
        const ev_end: svc.kernel.Stop = .{ .kind = .exited, .code = status };
        // The creator is the one that calls `waitFor`, and its server holds the
        // pending request. Answer it directly. A waiter that is not the parent
        // is not supported; it sees `Destroyed` if the identity is gone and
        // must wait before destroying.
        if (self.lookup(env.parent)) |parent| {
            if (parent.kernel) |server| {
                const async = &server.async;
                if (async.halted(caller, ev_end)) {
                    self.publishWake(self.wake_pubsub, self.resolveKernel(@intFromPtr(async.pipe.lane(async.asker.base + 1).head)), std.math.maxInt(u32), caller);
                }
            }
        }
        // The root environment (parent 0) exiting ends the run.
        if (env.parent == 0) self.requestShutdown(caller);
    }

    /// stop parks `caller` on a fault and answers any `waitFor` the parent is
    /// holding for it.
    pub fn stop(self: *Kernel, caller: ID, s: svc.kernel.Stop) void {
        const env = self.lookup(caller) orelse return;
        // A fault is resumable only when a parent can handle it. With no parent
        // (the root), or a parent without a capability server, end the
        // environment with the trap cause as its status, as before.
        const parent = self.lookup(env.parent) orelse {
            self.exit(caller, s.code);
            return;
        };
        const server = if (parent.kernel) |c| c else {
            self.exit(caller, s.code);
            return;
        };
        const async = &server.async;
        env.stop(s);
        self.publishEcallProgress(env);
        if (async.halted(caller, s)) {
            self.publishWake(self.wake_pubsub, self.resolveKernel(@intFromPtr(async.pipe.lane(async.asker.base + 1).head)), std.math.maxInt(u32), caller);
        }
    }

    fn findDeviceRegion(self: *const Kernel, phys: u64) ?usize {
        for (self.env.device_regions, 0..) |r, i| {
            if (phys >= r.start and phys - r.start < r.len) return i;
        }
        return null;
    }

    /// notify publishes a hardware-address event for at most `num_waiter`
    /// wakeups. Publishing does not schedule or context switch the caller.
    pub fn notify(self: *Kernel, caller: ID, addr: u64, num_waiter: u32) void {
        const env = self.lookup(caller) orelse return;
        const va = addr & ~@as(u64, 3);
        const phys = self.resolveEnvAddr(env, va) catch {
            // An unmapped notify is the "kick every core" convention used by
            // the emulator to wake cores after it posts a reply into shared
            // memory.
            self.wakeAll();
            return;
        };
        if (self.findDeviceRegion(phys)) |ri| {
            if (self.env.line_ops) |ops| {
                ops.notify(ops.ctx, self.env.device_regions[ri].to_device);
            }
        }
        self.publishWake(self.wake_pubsub, phys, num_waiter, caller);
    }

    /// currentOf returns the identity `core_id` is running, or 0 when it is
    /// idle. It is how an ecall re-enters the kernel as the right caller.
    pub fn currentOf(self: *Kernel, core_id: u32) ID {
        if (core_id >= self.cores.len) return 0;
        return self.cores[core_id].local.ctx.identity;
    }

    /// serviceCap drains the capability server attached to `id` and wakes the
    /// reply-lane waiters whenever a response advances the lane. Nested
    /// scheduling runs cause VMs outside their own slot, so their capability
    /// servers must be driven here too, not only for the slot's owner.
    fn serviceCap(self: *Kernel, id: ID) bool {
        self.service_mu.lock();
        defer self.service_mu.unlock();
        const server = self.kernelServer(id) orelse return false;
        // Each sub-service has its own request/reply pair; wake a pair's
        // producers and consumers when its cursors advance.
        const bases = [_]usize{
            server.cap.asker.base,
            server.page_table.asker.base,
            server.devio.asker.base,
            server.async.asker.base,
        };
        var before_tails: [bases.len]u64 = undefined;
        var before_heads: [bases.len]u64 = undefined;
        for (bases, 0..) |base, i| {
            before_tails[i] = server.pipe.lane(base).tail.*;
            before_heads[i] = server.pipe.lane(base + 1).head.*;
        }
        var worked = false;
        while (server.serveOneNB()) worked = true;
        for (bases, 0..) |base, i| {
            const request_tail = server.pipe.lane(base).tail;
            const reply_head = server.pipe.lane(base + 1).head;
            if (request_tail.* != before_tails[i]) {
                self.publishWake(self.wake_pubsub, self.resolveKernel(@intFromPtr(request_tail)), std.math.maxInt(u32), id);
            }
            if (reply_head.* != before_heads[i]) {
                self.publishWake(self.wake_pubsub, self.resolveKernel(@intFromPtr(reply_head)), std.math.maxInt(u32), id);
            }
        }
        return worked;
    }

    /// Advance is what one scheduling slot for an environment accomplished:
    /// the cycles it used and whether anything moved.
    const Advance = struct { used: u64 = 0, progress: bool = false };

    /// MaxVisited bounds the cause chain explored in one slot. A slot's
    /// recursive cause walk never needs to visit the same identity twice, and
    /// bounding it guarantees termination even if two blocked VMs reference
    /// each other (for example a parent waiting on a child that forwards its
    /// ecall back to the parent).
    const MaxVisited = 32;

    const Visited = struct {
        ids: [MaxVisited]ID = @splat(0),
        len: usize = 0,

        fn contains(self: *const Visited, id: ID) bool {
            var i: usize = 0;
            while (i < self.len) : (i += 1) {
                if (self.ids[i] == id) return true;
            }
            return false;
        }

        fn add(self: *Visited, id: ID) bool {
            if (id == 0 or self.len >= MaxVisited or self.contains(id)) return false;
            self.ids[self.len] = id;
            self.len += 1;
            return true;
        }
    };

    /// CausePicker picks the next candidate after `cursor` in identity order,
    /// wrapping to the smallest candidate. It needs no temporary allocation and
    /// gives every cause a bounded turn instead of probabilistic fairness.
    const CausePicker = struct {
        first: ID = 0,
        next: ID = 0,
        cursor: ID,
        skip: ID,
        visited: *const Visited,

        fn offer(self: *CausePicker, cand: ID) void {
            if (cand == 0 or cand == self.skip or self.visited.contains(cand)) return;
            if (self.first == 0 or cand < self.first) self.first = cand;
            if (cand > self.cursor and (self.next == 0 or cand < self.next)) self.next = cand;
        }

        fn result(self: *const CausePicker) ?ID {
            if (self.next != 0) return self.next;
            if (self.first != 0) return self.first;
            return null;
        }
    };

    /// advance spends up to `budget` cycles of `core_id`'s slot working for
    /// `id`'s environment. A runnable environment is run. A blocked one is
    /// serviced at its ecall queue and, if it still cannot run, the slot is
    /// handed to one of the VMs that can unblock it, chosen at random, for the
    /// rest of the slice. That walk recurses until the budget is spent or no
    /// unvisited cause can make progress.
    fn advance(self: *Kernel, core_id: u32, core: *Core, runner: Env.Runner, id: ID, env: *VMEnv, budget: u64) Advance {
        var visited = Visited{};
        _ = visited.add(id);
        return self.advanceRec(core_id, core, runner, id, env, budget, &visited);
    }

    fn advanceRec(self: *Kernel, core_id: u32, core: *Core, runner: Env.Runner, id: ID, env: *VMEnv, budget: u64, visited: *Visited) Advance {
        if (budget == 0 or id == 0) return .{};
        if (self.lookup(id) == null) return .{};
        if (env.isDone()) return .{};

        var result = Advance{};

        // A nested cause VM runs outside its own slot, so drive its capability
        // server (notify/requests) as part of its slice.
        if (self.serviceCap(id)) result.progress = true;
        if (self.lookup(id) == null) return result;
        // An environment already running on another core is making progress
        // there; walking its causes from this core only burns cycles chasing
        // the handler that is already executing.
        if (env.isRunning()) return result;

        // A blocked environment checks its own watches against the PubSub when
        // its slot is serviced. Notify itself never walks environments.
        if (self.serviceWait(env)) result.progress = true;
        if (self.lookup(id) == null) return result;

        // Blocked on a forwarded ecall: put its request on the lane or take
        // its reply before deciding whether it can run.
        if (env.isEcall()) {
            if (self.serviceEcall(env) != .blocked) result.progress = true;
        }

        if (self.runGuest(core_id, core, runner, id, env, budget)) |used| {
            result.used += used;
            result.progress = true;
            if (self.serviceCap(id)) result.progress = true;
            if (self.lookup(id) == null) return result;
            if (env.isDone()) return result;
            if (result.used >= budget) return result;
            // A guest that returned while still runnable yielded its slot;
            // do not spin in the kernel. If it blocked instead (await, fault,
            // forwarded ecall), spend the rest of the slot on its causes.
            if (env.isRunnable()) return result;
        }

        // The environment is blocked. Walk the VMs that can unblock it,
        // carrying the remaining budget recursively. `visited` makes the walk
        // terminating even when the cause graph has a cycle.
        while (result.used < budget) {
            if (self.lookup(id) == null) return result;
            const cause_id = self.pickCause(core, id, env, visited) orelse break;
            if (!visited.add(cause_id)) break;
            const cause_env = self.lookup(cause_id) orelse continue;
            if (cause_env.isDone()) continue;

            const remaining = budget - result.used;
            const sub = self.advanceRec(core_id, core, runner, cause_id, cause_env, remaining, visited);
            result.used += sub.used;
            result.progress = result.progress or sub.progress;
            if (result.used >= budget) break;
            if (self.lookup(id) == null) return result;

            // The cause may have answered an ecall or notified a watched word.
            // Claim any update, service the ecall again, then run this env
            // with what is left of the slice.
            if (self.serviceWait(env)) result.progress = true;
            if (self.lookup(id) == null) return result;
            if (env.isEcall()) {
                if (self.serviceEcall(env) != .blocked) result.progress = true;
            }
            if (self.lookup(id) == null) return result;
            const rest = budget - result.used;
            if (self.runGuest(core_id, core, runner, id, env, rest)) |used| {
                result.used += used;
                result.progress = true;
                if (result.used >= budget) break;
                if (self.lookup(id) == null) return result;
                if (env.isRunnable()) break;
            }
        }
        return result;
    }

    fn pickCause(self: *Kernel, core: *Core, id: ID, env: *VMEnv, visited: *const Visited) ?ID {
        var picker = CausePicker{
            .cursor = core.local.cause_cursor,
            .skip = id,
            .visited = visited,
        };

        if (env.isEcall()) {
            // The handler (creator) is the VM that owes the ecall a reply.
            if (env.ecallHandler()) |handler| {
                if (handler != 0 and handler != id and !visited.contains(handler)) {
                    core.local.cause_cursor = handler;
                    return handler;
                }
            }
            return null;
        }

        // A futex-blocked VM is waiting on I/O supplied through shared memory.
        // Prefer the last publisher of a watched address when PubSub knows one,
        // then fall back to parent, held waitFor targets, and children.
        const source = env.waitingCause();
        if (source != 0) picker.offer(source);
        if (env.parent != 0) picker.offer(env.parent);

        // If this environment owns a capability server, its held waitFor
        // targets are the precise causes of a wait on the reply lane. Only an
        // environment without one falls back to scanning its children.
        if (env.kernel) |server| {
            const async = &server.async;
            while (!async.mu.tryLock()) {
                mach.serviceTlbShootdown();
                std.atomic.spinLoopHint();
            }
            defer async.mu.unlock();
            var i: usize = 0;
            while (i < async.pending_wait_len) : (i += 1) {
                picker.offer(async.pending_wait[i].target);
            }
        } else {
            const Scan = struct {
                picker: *CausePicker,
                parent: ID,
                fn visit(ctx: *@This(), child: *align(Space.PAGE_BYTES) VMEnv) void {
                    if (child.parent == ctx.parent) ctx.picker.offer(child.id);
                }
            };
            var scan = Scan{ .picker = &picker, .parent = id };
            self.envs_mu.lock();
            self.envs.forEach(&scan, Scan.visit);
            self.envs_mu.unlock();
        }

        const chosen = picker.result();
        if (chosen) |c| core.local.cause_cursor = c;
        return chosen;
    }

    /// runGuest runs `id`'s environment for up to `budget` cycles, or returns
    /// null when it is not runnable. It is the one place a guest is entered.
    fn runGuest(self: *Kernel, core_id: u32, core: *Core, runner: Env.Runner, id: ID, env: *VMEnv, budget: u64) ?u64 {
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
        // A handler running may have answered or advanced an ecall dependency.
        self.publishEcallProgress(env);
        return used;
    }

    fn publishEcallProgress(self: *Kernel, env: *VMEnv) void {
        const key = self.resolveKernel(@intFromPtr(env));
        self.publishWake(self.ecall_pubsub, key, std.math.maxInt(u32), env.id);
    }

    /// serviceEcall advances `env`'s side of its forwarded-ecall queue and, when
    /// it just put a request on the lane, wakes the parent parked on the lane.
    /// The produce advanced the cursor but does not itself wake a parked guest.
    fn serviceEcall(self: *Kernel, env: *VMEnv) VMEnv.ECallProgress {
        const progress = env.serviceEcall();
        if (progress == .submitted) {
            if (env.ecallRequestHead()) |head| {
                self.publishWake(self.wake_pubsub, self.resolveKernel(@intFromPtr(head)), std.math.maxInt(u32), env.id);
            }
        }
        if (progress == .answered) {
            env.lock();
            self.clearEcallWaitLocked(env);
            env.unlock();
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
        const handler_id = env.ecallHandler() orelse {
            env.captureEcall();
            return;
        };
        const core = env.runningCore() orelse 0;
        env.captureEcall();
        const handler_env = self.lookup(handler_id) orelse return;
        const key = self.resolveKernel(@intFromPtr(handler_env));
        const seq = self.ecall_pubsub.seqOf(key);
        const wait_mask = self.serviceMask(id, core);
        env.lock();
        self.clearEcallWaitLocked(env);
        env.ecall_wait_active = true;
        env.ecall_wait_mask = wait_mask;
        env.ecall_wait_key = key;
        env.ecall_wait_seq = seq;
        self.ecall_pubsub.subscribe(&env.ecall_waiter, key, env.ecall_wait_mask);
        env.unlock();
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
        if (mach.isTlbIpi(cause)) {
            self.serviceTlbShootdown(core_id);
            return;
        }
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
            // Clamp the magnitude to u32 before casting: the most negative
            // i64 has no positive i64 negation, and a guest-supplied count
            // must never be able to trap the kernel.
            const mag: u64 = if (raw == std.math.minInt(i64))
                @as(u64, 1) << 63
            else
                @intCast(-raw);
            const waiters: u32 = @intCast(@min(mag, std.math.maxInt(u32)));
            self.notify(caller, thread.arg(0), waiters);
            thread.incrPC();
        } else {
            const len: u64 = @intCast(raw);
            if (len > max_watchers) {
                // Invalid wait size: report an out-of-range watch index and
                // advance past the ecall without parking the environment.
                thread.setRet(AWAIT_TOO_MANY);
                thread.incrPC();
            } else {
                self.awaitOn(caller, len, thread.arg(0), core_id);
            }
        }
    }

    /// isWaiting reports whether `id` has active watcher slots.
    pub fn isWaiting(self: *Kernel, id: ID) bool {
        const env = self.lookup(id) orelse return false;
        env.lock();
        defer env.unlock();
        return env.watch_len != 0;
    }

    /// hasDeviceRegions reports whether the boot configured external-device
    /// shared-memory regions with line hooks.
    pub fn hasDeviceRegions(self: *const Kernel) bool {
        return self.env.device_regions.len != 0;
    }

    /// pollDeviceLines checks each configured incoming line once and advances
    /// the epochs of every region controlled by a line that changed. It never
    /// sleeps; callers run it from the scheduler and idle loops.
    pub fn pollDeviceLines(self: *Kernel) bool {
        const ops = self.env.line_ops orelse return false;
        var any = false;
        for (self.env.device_regions, 0..) |r, i| {
            var seen = false;
            for (self.env.device_regions[0..i]) |prev| {
                if (prev.from_device == r.from_device) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            if (!ops.poll(ops.ctx, r.from_device)) continue;
            any = true;
        }
        if (any) self.device_epoch +%= 1;
        return any;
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
            if (self.irq_routes.get(irq)) |route| {
                self.publishWake(self.wake_pubsub, route.addr, std.math.maxInt(u32), route.owner);
            }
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
        const phys = self.resolveEnvAddr(env, word & ~@as(u64, 3)) catch return error.NotMapped;
        self.irq_routes.put(irq, .{ .addr = phys, .owner = caller }) catch
            return error.OutOfMemory;
        var core: u32 = 0;
        while (core < self.cores.len) : (core += 1) mach.interruptMask(core, irq, false);
    }

    /// unbindIrq removes `caller`'s route for `irq` and masks the line.
    pub fn unbindIrq(self: *Kernel, caller: ID, irq: u32) !void {
        const route = self.irq_routes.get(irq) orelse return error.NotMapped;
        if (route.owner != caller) return error.PermissionDenied;
        _ = self.irq_routes.remove(irq);
        var core: u32 = 0;
        while (core < self.cores.len) : (core += 1) mach.interruptMask(core, irq, true);
    }

    /// notifyLine asserts a guest -> device doorbell line through the machine's
    /// line transport. Returns NotAvailable when the machine has no line ops.
    pub fn notifyLine(self: *Kernel, caller: ID, line: u32) !void {
        _ = self.lookup(caller) orelse return error.EnvNotFound;
        const ops = self.env.line_ops orelse return error.NotAvailable;
        ops.notify(ops.ctx, line);
    }

    /// unmaskRouted unmasks any IRQ whose wake word is `phys`. An environment
    /// about to park on a bound word calls it, so a driver that has just
    /// acknowledged its device lets the line fire again.
    fn unmaskRouted(self: *Kernel, phys: HWAddr) void {
        var node = self.irq_routes.firstNode();
        while (node) |n| : (node = IrqRoutes.nextNode(n)) {
            if (n.value.addr != phys) continue;
            var core: u32 = 0;
            while (core < self.cores.len) : (core += 1) mach.interruptMask(core, n.key, false);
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

    /// publishWake records an event and interrupts the exact cores that have a
    /// waiter on `addr`. It never walks environments or claims wakeups: a
    /// blocked environment claims updates when the scheduler services it.
    fn publishWake(self: *Kernel, ps: *PubSub, addr: HWAddr, max_wake: u32, source: ID) void {
        const res = ps.publish(addr, max_wake, source);
        var mask = res.wake_mask;
        while (mask != 0) {
            const bit: u6 = @intCast(@ctz(mask));
            mask &= mask - 1;
            const core: u32 = bit;
            if (core < self.cores.len) self.wakeCore(core);
        }
    }

    /// serviceWait checks a blocked environment's fixed watcher slots and its
    /// forwarded-ecall dependency against their PubSubs. When a watched value
    /// changed it claims one wakeup from the event, records the publisher as a
    /// donation cause, and wakes the environment. Returns whether it woke.
    fn serviceWait(self: *Kernel, env: *VMEnv) bool {
        var wake_index: ?usize = null;
        env.lock();
        var wait_ptr: u64 = 0;
        const waiting = switch (env.status) {
            .waiting, .waiting_notified => |ws| blk: {
                wait_ptr = ws.ptr;
                break :blk true;
            },
            else => false,
        };
        if (waiting and env.watch_len != 0) {
            var overflow = false;
            var device_recheck = false;
            if (env.has_device_watch and env.watch_device_epoch != self.device_epoch) {
                env.watch_device_epoch = self.device_epoch;
                device_recheck = true;
            }
            var i: usize = 0;
            while (i < env.watch_len) : (i += 1) {
                var source: u32 = 0;
                var recheck = device_recheck;
                switch (self.wake_pubsub.claimNode(&env.watchers[i], &env.watch_seq[i], &source)) {
                    .none => {},
                    .hit => {
                        if (source != 0) env.wait_cause = source;
                        recheck = true;
                    },
                    .overflow => {
                        overflow = true;
                        break;
                    },
                }
                if (recheck) {
                    if (self.watchChangedLocked(env, i, wait_ptr)) {
                        wake_index = i;
                        break;
                    }
                    // A stale level interrupt can wake the word after the
                    // driver already consumed the used entry and acknowledged
                    // the device. The word did not move, so re-arm the routed
                    // line; otherwise the next real completion stays masked.
                    self.unmaskRouted(env.watchers[i].addr);
                }
            }
            if (overflow) {
                // Retrack every cursor, then recheck the actual values.
                i = 0;
                while (i < env.watch_len) : (i += 1) {
                    self.wake_pubsub.syncCursor(env.watchers[i].addr, &env.watch_seq[i]);
                }
                i = 0;
                while (i < env.watch_len) : (i += 1) {
                    if (self.watchChangedLocked(env, i, wait_ptr)) {
                        const src = self.wake_pubsub.lastSource(env.watchers[i].addr);
                        if (src != 0) env.wait_cause = src;
                        wake_index = i;
                        break;
                    }
                }
            }
            if (wake_index) |idx| {
                self.clearWatchersLocked(env);
                env.vm.thread.setRet(@intCast(idx));
                env.vm.thread.incrPC();
                env.status = .{ .preempted = .{} };
            }
        }
        // Claim any handler-progress event on an ecall dependency. The ecall
        // queue itself is driven by advanceRec's serviceEcall pass.
        if (env.ecall_wait_active) {
            var source: u32 = 0;
            switch (self.ecall_pubsub.claimNode(&env.ecall_waiter, &env.ecall_wait_seq, &source)) {
                .none, .hit, .overflow => {},
            }
        }
        env.unlock();
        return wake_index != null;
    }

    /// serviceMask returns the cores that can service `id`: every core with a
    /// schedule slot for it, plus the core it is currently running on. A
    /// waiting environment can have been parked while running as a cause on a
    /// core other than its scheduled one, so both must be woken.
    fn serviceMask(self: *Kernel, id: ID, current_core: u32) u16 {
        var scheduled: u16 = 0;
        for (self.cores, 0..) |*c, i| {
            if (i >= pubsub.max_cores) break;
            c.lock();
            const has = c.shared.sched.sliceOf(id) != null;
            c.unlock();
            if (has) scheduled |= @as(u16, 1) << @intCast(i);
        }
        if (scheduled != 0) return scheduled;
        if (current_core < pubsub.max_cores) return @as(u16, 1) << @intCast(current_core);
        return 0;
    }

    /// wakeCore interrupts `core_id`; a boot with no IPI makes it a no-op.
    fn wakeCore(self: *Kernel, core_id: u32) void {
        if (core_id < self.cores.len) {
            self.cores[core_id].wake_pending.store(true, .release);
            self.env.wake_core(core_id);
        }
    }

    /// wakeAll interrupts every core. A waiter woken here may be scheduled on
    /// any core, so without a reverse index the safe move is to kick them all.
    fn wakeAll(self: *Kernel) void {
        var core_id: u32 = 0;
        while (core_id < self.cores.len) : (core_id += 1) self.env.wake_core(core_id);
    }

    /// attachKernelServer creates the capability service for `id`, maps its pipe
    /// into `id`'s space at `addr`, and keeps it with the environment. The
    /// service is a singleton: an environment has at most one, though the pipe
    /// may be mounted wherever it likes. The pipe's own pages are mapped, not
    /// copied, because both ends write it.
    pub fn attachKernelServer(self: *Kernel, id: ID, addr: u64) !void {
        const env = self.lookup(id) orelse return error.EnvNotFound;
        if (env.kernel != null) return;
        const size = KernelServer.pipe_config.size();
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
        if (env.vm.space.external) self.registerSpaceTables(env);
        const server = try self.a.create(KernelServer);
        errdefer self.a.destroy(server);
        server.* = try KernelServer.initWithAllocator(self.secret, id, buf[0..size], kernel_service.service(self), self.a);
        env.kernel = server;
        env.kernel_buf = buf;
        env.kernel_addr = addr;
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
        const page_bytes: u64 = Space.PAGE_BYTES;
        const head = self.resolveEnvAddr(parent, config.addr) catch return error.NotMapped;
        var off: u64 = page_bytes;
        while (off < size) : (off += page_bytes) {
            const va = std.math.add(u64, config.addr, off) catch return error.NotMapped;
            const hw = self.resolveEnvAddr(parent, va) catch return error.NotMapped;
            if (hw != head + off) return error.NotMapped;
        }
        const phys: [*]u8 = @ptrFromInt(try self.env.mount(null, head, size));
        return .{ .handler = caller, .base = phys, .lanes = lanes };
    }

    /// serviceAddr returns where `id`'s capability pipe is mapped, or null when it
    /// has none.
    pub fn serviceAddr(self: *Kernel, id: ID) ?u64 {
        const env = self.lookup(id) orelse return null;
        return env.kernel_addr;
    }

    /// kernelServer returns the capability service attached to `id`, or null.
    pub fn kernelServer(self: *Kernel, id: ID) ?*KernelServer {
        const env = self.lookup(id) orelse return null;
        return env.kernel;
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
    /// wake_pending is set by any core that makes work for this core. It closes
    /// the race between finishing a no-progress pass and entering idle sleep.
    wake_pending: std.atomic.Value(bool) = .init(false),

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
        /// cause_cursor is the last donation cause chosen, for round-robin.
        cause_cursor: ID = 0,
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

    /// slotCount returns how many schedule segments the core currently holds.
    pub fn slotCount(self: *Core) usize {
        self.lock();
        defer self.unlock();
        return self.shared.sched.len();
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

/// VMEnv is one running environment: a guest and the bookkeeping around it.
const VMEnv = struct {
    // The control block is a single page by construction; the kernel stores
    // the whole environment in it, so it must fit.
    comptime {
        if (@sizeOf(@This()) > Space.PAGE_BYTES) @compileError("VMEnv must fit in a control block page");
        // max_watchers is the largest power of two that fits: doubling it adds
        // another 32 bytes per watcher and must not fit in the remaining page.
        if (@sizeOf(@This()) + 4 * max_watchers * @sizeOf(u64) <= Space.PAGE_BYTES)
            @compileError("max_watchers is smaller than the control page allows");
    }

    id: ID = 0,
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
    kernel: ?*KernelServer = null,
    /// kernel_buf is the pipe memory behind `cap`, freed with the environment.
    kernel_buf: ?[]align(4096) u8 = null,
    /// kernel_addr is where `cap`'s pipe is mapped.
    kernel_addr: ?u64 = null,
    /// ecall is the environment's forwarded-ecall transport, or null when its
    /// ecalls are handled as faayn calls instead of by a parent.
    ecall: ?ECallState = null,
    /// wait_mask names the cores that can service this parked environment:
    /// the core holding its schedule slot(s) and the core it parked on.
    wait_mask: u16 = 0,
    /// watch_len is how many entries of the fixed watcher arrays are active.
    watch_len: u16 = 0,
    /// wait_cause is the last identity known to have published one of the
    /// watched addresses. The scheduler prefers it when donating a slot.
    wait_cause: ID = 0,
    /// ecall_wait_* tracks the forwarded-ecall handler this environment is
    /// blocked on, keyed by the handler VMEnv's hardware address.
    ecall_wait_active: bool = false,
    ecall_wait_mask: u16 = 0,
    ecall_wait_key: HWAddr = 0,
    ecall_wait_seq: u64 = 0,
    ecall_waiter: PubSub.Waiter = .{},
    /// Fixed watcher storage: each slot carries its intrusive PubSub waiter
    /// node, placed at the tail of the control page. The guest watch descriptor
    /// is re-read from the wait array when a claimed event is resolved.
    watchers: [max_watchers]PubSub.Waiter = @splat(.{}),
    watch_seq: [max_watchers]u64 = @splat(0),
    /// has_device_watch names whether any watch resolved into a DeviceRegion;
    /// watch_device_epoch is the device epoch snapshot for this wait.
    has_device_watch: bool = false,
    watch_device_epoch: u64 = 0,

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

    /// WaitSet names a guest watch array by address and length. The kernel
    /// never stores a slice pointer into guest memory; it reads each watch
    /// through the environment's Space when it needs it.
    pub const WaitSet = struct {
        ptr: u64,
        len: u32,
    };

    pub const Status = union(enum) {
        /// running means the guest is running on a particular core.
        running: CoreID,
        /// preempted means the guest is not blocked on an await ecall
        /// and was preempted, or has not yet started.
        preempted: struct {},
        /// destroying means destroy has claimed the environment and is tearing
        /// it down; no core may claim it for user mode.
        destroying: struct {},
        done: struct {},
        stopped: svc.kernel.Stop,

        /// waiting is kernel visible memory that the guest has blocked on.
        /// this memory is mounted in the guest.
        waiting: WaitSet,
        waiting_notified: WaitSet,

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

    /// runningCore reports the core currently running this environment, or
    /// null when it is not in user mode.
    fn runningCore(self: *VMEnv) ?CoreID {
        self.lock();
        defer self.unlock();
        return switch (self.status) {
            .running => |core| core,
            else => null,
        };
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
            .preempted, .waiting_notified => {
                self.status = .{ .running = core };
                return true;
            },
            else => return false,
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
            .preempted, .waiting_notified => true,
            else => false,
        };
    }

    pub fn isDone(self: *VMEnv) bool {
        self.lock();
        defer self.unlock();
        return self.isDoneLocked();
    }

    /// isRunning reports whether the environment is executing in user mode on
    /// some core. Callers on other cores must not run it or walk its causes.
    pub fn isRunning(self: *VMEnv) bool {
        self.lock();
        defer self.unlock();
        return switch (self.status) {
            .running => true,
            else => false,
        };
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
        switch (self.status) {
            .destroying => return,
            else => {},
        }
        self.status = .{ .done = .{} };
        self.vm.thread.setRet(status);
    }

    /// waitFor reports the stop event if the environment has stopped, or null
    /// while it is still running. The creator is the one that waits, so its
    /// server is answered directly by `exit` or `stop`; a missing environment
    /// is the caller's `Destroyed`.
    pub fn waitFor(self: *VMEnv) ?svc.kernel.Stop {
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
    pub fn stop(self: *VMEnv, s: svc.kernel.Stop) void {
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

    /// waitingCause returns the recorded donation cause when the environment
    /// is parked on an await, or zero otherwise.
    fn waitingCause(self: *VMEnv) ID {
        self.lock();
        defer self.unlock();
        return switch (self.status) {
            .waiting, .waiting_notified => self.wait_cause,
            else => 0,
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
                // The reply is written by another guest through shared memory,
                // so its length is untrusted. Reject an out-of-range body
                // instead of letting slice() index past vals.
                if (response.body.len > ecall.max_returns) return .blocked;
                const vals = response.body.vals[0..@intCast(response.body.len)];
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
        if (bytes == 0 or (bytes & (Space.PAGE_BYTES - 1)) != 0) return error.NotMapped;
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
        if (len == 0) return;
        if ((len & (Space.PAGE_BYTES - 1)) != 0) return error.NotMapped;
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

/// EnvTable is a sparse 4-level radix table keyed by the u32 environment ID.
/// Lookup and deletion are bounded by four array accesses, and memory grows
/// only along the live IDs' path, never with hash buckets or tombstones.
/// Refcounts counts the references to each hardware page.
///
/// Userspace references are positive and live in `users`, keyed by a
/// `MemPrefix` so a page mapping or a huge-page block mapping each have an
/// entry. Kernel ownership is negative and lives in `kernel`, keyed by the
/// page's hardware address and recording its role (reserved, control block, or
/// page-table node). Keeping the two sets separate makes every operation
/// O(log n): a block mapping can reject a kernel-owned page anywhere in its
/// span with one lowerBound, and page/control/node claims are exact lookups.
/// A page is never both userspace-referenced and kernel-owned.
const Refcounts = struct {
    /// mu guards both tables and the dense page table.
    mu: Spin = .{},
    /// users maps each referenced block run (and sparse high page) to its
    /// positive mount count.
    users: UserTree,
    alloc: std.mem.Allocator,
    /// pages is a chunked per-page userspace refcount table for hardware
    /// pages below max_flat_phys. Chunks are allocated and zeroed on first
    /// touch, so a tiny guest does not fault in a dense table for all 6 GiB.
    chunks: []?[*]i32 = &.{},
    /// kernel maps each kernel-owned page to its owner role and reference
    /// count (always <= -1: -1 for the owner's reference, one more per index
    /// entry pointing at it).
    kernel: KernelTree,

    const UserTree = Map(cap.MemPrefix, i64, prefixLess);
    const KernelTree = Map(HWAddr, KernelPage, addrLess);
    const max_flat_phys: u64 = 6 << 30;
    const max_flat_pages: usize = @intCast(max_flat_phys / Space.PAGE_BYTES);
    const chunk_shift = 10; // 1024 i32 entries = one 4 KiB page
    const chunk_pages: usize = 1 << chunk_shift;
    const max_chunks: usize = max_flat_pages >> chunk_shift;

    fn flatIndex(hw: HWAddr) ?usize {
        if (hw >= max_flat_phys or hw & (Space.PAGE_BYTES - 1) != 0) return null;
        return @intCast(hw >> Space.PAGE_LOG_BYTES);
    }

    fn chunkGetLocked(self: *Refcounts, idx: usize) ?*i32 {
        const chunk = self.chunks[idx >> chunk_shift] orelse return null;
        return &chunk[idx & (chunk_pages - 1)];
    }

    fn chunkEnsureLocked(self: *Refcounts, idx: usize) !*i32 {
        const ci = idx >> chunk_shift;
        if (self.chunks[ci]) |chunk| return &chunk[idx & (chunk_pages - 1)];
        const mem = try self.alloc.alloc(i32, chunk_pages);
        @memset(mem, 0);
        self.chunks[ci] = mem.ptr;
        return &mem[idx & (chunk_pages - 1)];
    }

    const Owner = enum(u8) { reserved, control, node, space_node };

    const KernelPage = struct {
        refs: i64 = -1,
        owner: Owner,
        level: u4 = 0,
        /// zeroed is false for a freshly claimed node page until the kernel
        /// clears it before first use.
        zeroed: bool = true,
    };

    /// init returns an empty count table backed by `a`.
    pub fn init(a: std.mem.Allocator) !Refcounts {
        const chunks = try a.alloc(?[*]i32, max_chunks);
        for (chunks) |*chunk| chunk.* = null;
        return .{
            .users = UserTree.init(a),
            .alloc = a,
            .chunks = chunks,
            .kernel = KernelTree.init(a),
        };
    }

    /// prefixLess orders prefixes by their packed word, which orders by start
    /// address first and span second.
    fn prefixLess(a: cap.MemPrefix, b: cap.MemPrefix) std.math.Order {
        return std.math.order(@as(u64, @bitCast(a)), @as(u64, @bitCast(b)));
    }

    fn addrLess(a: HWAddr, b: HWAddr) std.math.Order {
        return std.math.order(a, b);
    }

    /// blockBytes is the size a block entry at `level` maps.
    fn blockBytes(level: u4) u64 {
        return @as(u64, 1) << @intCast(12 + 9 * @as(u6, level));
    }

    /// runPrefix names the `level`-sized run whose base is `hw`.
    fn runPrefix(hw: HWAddr, level: u4) cap.MemPrefix {
        return .{ .start = @intCast(hw), .log_size = @intCast(12 + 9 * @as(u6, level)) };
    }

    /// coveringUsersLocked sums the userspace references covering the page at
    /// `hw`: the per-page entry plus any aligned block entry that spans it.
    /// The caller must hold the lock.
    fn coveringUsersLocked(self: *Refcounts, hw: HWAddr) i64 {
        var total: i64 = 0;
        const page = std.mem.alignBackward(u64, hw, Space.PAGE_BYTES);
        if (flatIndex(page)) |idx| {
            if (self.chunkGetLocked(idx)) |count| total += count.*;
        }
        var level: u4 = 0;
        while (level <= Space.max_block_level) : (level += 1) {
            const key = runPrefix(std.mem.alignBackward(u64, hw, blockBytes(level)), level);
            if (self.users.get(key)) |count| total += count.*;
        }
        return total;
    }

    /// coveringLocked is coveringUsersLocked plus the kernel reference count,
    /// if any, on the page. The caller must hold the lock.
    fn coveringLocked(self: *Refcounts, hw: HWAddr) i64 {
        const page = std.mem.alignBackward(u64, hw, Space.PAGE_BYTES);
        var total = self.coveringUsersLocked(page);
        if (self.kernel.get(page)) |kp| total += kp.refs;
        return total;
    }

    /// coveringCount reports every reference covering the page at `hw`, block
    /// entries included.
    pub fn coveringCount(self: *Refcounts, hw: HWAddr) i64 {
        self.mu.lock();
        defer self.mu.unlock();
        return self.coveringLocked(hw);
    }

    /// acquireBlock takes one userspace reference on the block at `level` whose
    /// base is `hw`, which must be aligned to the block's size. No page in the
    /// run may be kernel-owned.
    pub fn acquireBlock(self: *Refcounts, hw: HWAddr, level: u4) !void {
        const size = blockBytes(level);
        if (hw & (size - 1) != 0) return error.NotMapped;
        const end = std.math.add(u64, hw, size) catch return error.NotMapped;
        self.mu.lock();
        defer self.mu.unlock();
        // Kernel-owned pages are sparse, so one ordered range probe proves
        // none of the pages in the block is kernel-owned.
        if (self.kernel.lowerBound(hw)) |first| {
            if (first.key < end) return error.NotMapped;
        }
        const key = runPrefix(hw, level);
        if (self.users.getPtr(key)) |count| {
            count.* +%= 1;
            return;
        }
        try self.users.put(key, 1);
    }

    /// releaseBlock drops one userspace reference on a block at `level`.
    pub fn releaseBlock(self: *Refcounts, hw: HWAddr, level: u4) void {
        self.mu.lock();
        defer self.mu.unlock();
        const key = runPrefix(hw, level);
        const count = self.users.getPtr(key) orelse return;
        if (count.* <= 0) return;
        if (count.* > 1) {
            count.* -= 1;
        } else {
            _ = self.users.remove(key);
        }
    }

    /// acquire takes one userspace reference on `hw`. A page the kernel owns
    /// cannot also be a data frame, so it is refused.
    pub fn acquire(self: *Refcounts, hw: HWAddr) !void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.kernel.contains(hw)) return error.NotMapped;
        if (flatIndex(hw)) |idx| {
            const count = try self.chunkEnsureLocked(idx);
            count.* += 1;
            return;
        }
        const key = pagePrefix(hw);
        if (self.users.getPtr(key)) |count| {
            count.* +%= 1;
            return;
        }
        try self.users.put(key, 1);
    }

    /// release drops one userspace reference on `hw`, forgetting the page once
    /// no userspace reference is left. A kernel-owned page is left alone.
    pub fn release(self: *Refcounts, hw: HWAddr) void {
        self.mu.lock();
        defer self.mu.unlock();
        if (flatIndex(hw)) |idx| {
            if (self.chunkGetLocked(idx)) |count| {
                if (count.* > 0) count.* -= 1;
            }
            return;
        }
        const key = pagePrefix(hw);
        const count = self.users.getPtr(key) orelse return;
        if (count.* <= 0) return;
        if (count.* > 1) {
            count.* -= 1;
        } else {
            _ = self.users.remove(key);
        }
    }

    /// reserveKernel reserves a free page for the kernel before `create`.
    pub fn reserveKernel(self: *Refcounts, hw: HWAddr) !void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.kernel.getPtr(hw)) |kp| {
            if (kp.owner == .reserved and kp.refs == -1) return;
            return error.NotEmpty;
        }
        if (self.coveringUsersLocked(hw) != 0) return error.NotEmpty;
        try self.kernel.put(hw, .{ .owner = .reserved });
    }

    /// claimControl claims `hw` as an environment control block. It accepts a
    /// free page or one explicitly reserved by the boot, and refuses any page
    /// already owned or mapped.
    pub fn claimControl(self: *Refcounts, hw: HWAddr) !void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.kernel.getPtr(hw)) |kp| {
            if (kp.owner == .reserved and kp.refs == -1) {
                kp.owner = .control;
                return;
            }
            return error.NotEmpty;
        }
        if (self.coveringUsersLocked(hw) != 0) return error.NotEmpty;
        try self.kernel.put(hw, .{ .owner = .control });
    }

    /// claimNode claims a free page as a page-table node at `level`.
    pub fn claimNode(self: *Refcounts, hw: HWAddr, level: u4) !void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.kernel.contains(hw)) return error.NotEmpty;
        if (self.coveringUsersLocked(hw) != 0) return error.NotEmpty;
        try self.kernel.put(hw, .{ .owner = .node, .level = level, .zeroed = false });
    }

    /// takeKernel claims a free page for the kernel. Kept as the strict
    /// free-page primitive used by the kernel tests.
    pub fn takeKernel(self: *Refcounts, hw: HWAddr) !void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.kernel.contains(hw)) return error.NotEmpty;
        if (self.coveringUsersLocked(hw) != 0) return error.NotEmpty;
        try self.kernel.put(hw, .{ .owner = .reserved });
    }

    /// cancelKernel undoes a failed claim, returning the page to free.
    pub fn cancelKernel(self: *Refcounts, hw: HWAddr) void {
        self.mu.lock();
        defer self.mu.unlock();
        const kp = self.kernel.getPtr(hw) orelse return;
        if (kp.refs == -1) _ = self.kernel.remove(hw);
    }

    /// registerSpaceNode records a page-table page the kernel allocated for
    /// an environment's external root through Space. Such a page is editable
    /// through ptnode capabilities just like one made by ptnodeCreate, but it
    /// belongs to the kernel's Space arena rather than to a ptnode capability.
    pub fn registerSpaceNode(self: *Refcounts, hw: HWAddr, level: u4) !void {
        self.mu.lock();
        defer self.mu.unlock();
        if ((hw & (Space.PAGE_BYTES - 1)) != 0) return error.NotMapped;
        if (self.kernel.getPtr(hw)) |kp| {
            if (kp.owner == .node or kp.owner == .space_node) return;
            return error.NotEmpty;
        }
        if (self.coveringUsersLocked(hw) != 0) return error.NotEmpty;
        try self.kernel.put(hw, .{ .owner = .space_node, .level = level });
    }

    /// forgetSpaceNode removes a kernel Space table page from the count table
    /// when it has no extra references. It is used when an external-root
    /// environment is destroyed and its Space arena is released.
    pub fn forgetSpaceNode(self: *Refcounts, hw: HWAddr) void {
        self.mu.lock();
        defer self.mu.unlock();
        const kp = self.kernel.getPtr(hw) orelse return;
        if (kp.owner == .space_node and kp.refs == -1) _ = self.kernel.remove(hw);
    }

    /// checkNode validates that `hw` is a live page-table node at `level`.
    pub fn checkNode(self: *Refcounts, hw: HWAddr, level: u4) !void {
        self.mu.lock();
        defer self.mu.unlock();
        const kp = self.kernel.get(hw) orelse return error.NotMapped;
        if ((kp.owner != .node and kp.owner != .space_node) or kp.level != level) return error.NotMapped;
    }

    /// destroyNodes atomically validates every page in a node run, then
    /// releases them all. A failure leaves every page untouched.
    pub fn destroyNodes(self: *Refcounts, hw: HWAddr, count: u16, level: u4) !void {
        const page_bytes: u64 = Space.PAGE_BYTES;
        if ((hw & (page_bytes - 1)) != 0) return error.NotMapped;
        self.mu.lock();
        defer self.mu.unlock();
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            const page = hw + i * page_bytes;
            const kp = self.kernel.get(page) orelse return error.NotMapped;
            if (kp.owner != .node or kp.level != level or kp.refs != -1) return error.NotEmpty;
        }
        i = 0;
        while (i < count) : (i += 1) {
            const page = hw + i * page_bytes;
            _ = self.kernel.remove(page);
        }
    }

    /// releaseKernel returns a kernel page with no extra references to free,
    /// failing while any index entry still points at it.
    pub fn releaseKernel(self: *Refcounts, hw: HWAddr) !void {
        self.mu.lock();
        defer self.mu.unlock();
        const kp = self.kernel.getPtr(hw) orelse return error.NotMapped;
        if (kp.refs != -1) return error.NotEmpty;
        _ = self.kernel.remove(hw);
    }

    /// refKernel adds one kernel reference to `hw` (an index entry points at
    /// it). Only a live page-table node page can be referenced this way.
    pub fn refKernel(self: *Refcounts, hw: HWAddr) !void {
        self.mu.lock();
        defer self.mu.unlock();
        const kp = self.kernel.getPtr(hw) orelse return error.NotMapped;
        if (kp.owner != .node and kp.owner != .space_node) return error.NotMapped;
        kp.refs -= 1;
    }

    /// unrefKernel drops one kernel reference from `hw`.
    pub fn unrefKernel(self: *Refcounts, hw: HWAddr) void {
        self.mu.lock();
        defer self.mu.unlock();
        const kp = self.kernel.getPtr(hw) orelse return;
        if (kp.refs < -1) kp.refs += 1;
    }

    /// unrefKernelLast drops one reference and reports whether only the
    /// owner's reference remains.
    pub fn unrefKernelLast(self: *Refcounts, hw: HWAddr) bool {
        self.mu.lock();
        defer self.mu.unlock();
        const kp = self.kernel.getPtr(hw) orelse return false;
        if (kp.refs < -1) kp.refs += 1;
        return kp.refs == -1;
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
        for (self.chunks) |chunk| {
            if (chunk) |p| self.alloc.free(p[0..chunk_pages]);
        }
        if (self.chunks.len != 0) {
            self.alloc.free(self.chunks);
            self.chunks = &.{};
        }
        self.users.deinit();
        self.kernel.deinit();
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

const IrqRoutes = Map(u32, Route, irqLess);

fn irqLess(a: u32, b: u32) std.math.Order {
    return std.math.order(a, b);
}

/// roundUp rounds `n` up to a whole `page`.
fn roundUp(n: usize, page: usize) usize {
    return (n + page - 1) / page * page;
}
