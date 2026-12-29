//! io adapts the rvm user-space syscalls to `std.Io`.
//!
//! The syscalls themselves are synchronization only (AWAIT_UNIT, AWAIT_ANY,
//! AWAIT_2, AWAIT_3 and NOTIFY), so what this file can genuinely implement is
//! the futex pair, cancelation, and — when the state was built with a clock —
//! the clock. Everything else is taken from the standard library's
//! "system with no I/O" table (`std.Io.failing`): a bare hart has no
//! filesystem, network, or entropy, so those operations report the errors
//! `std.Io` defines for them.
//!
//! A guest has no clock of its own, so the time methods ask the clock service
//! in `svc/time.zig`. A wait with a deadline is a sleep request the server
//! leaves unanswered until the deadline: the guest blocks on the reply lane and
//! the answer is what wakes it. Nothing polls, and no timer device is needed.
//!
//! Nothing here is global: `IO` is the state, `initIO` fills in a caller-owned
//! one and returns the interface over it, and the interface holds a pointer to
//! that state. A program that builds two of them gets two independent clocks.
//!
//! The work is in methods on `IO`; `trampolines` is the thin skin that turns
//! `std.Io`'s untyped `userdata` back into a `*IO`.

const std = @import("std");
const builtin = @import("builtin");
const user = @import("root.zig");
const dev = @import("dnu/dev");
const bytestream = @import("dnu/svc").bytestream;
const kernel = @import("dnu/svc").kernel;
const random_svc = @import("dnu/svc").random;
const time = @import("dnu/svc").time;
const watch = @import("dnu/svc").watch;
const fs_svc = @import("fs.zig");

const WatchAny = user.WatchAny;

/// max_fibers is how many tasks an `IO` can have alive at once. Each costs a
/// stack from the caller's allocator, so it is deliberately small.
pub const max_fibers = 16;
/// max_watches is the size of the AWAIT_ANY set. A blocked task registers one
/// watch per word it waits on; a futex with a deadline registers two. Tasks
/// parked in the watch service do not consume a slot here; their registration
/// lives in memory the program lends, and the fire cursor costs one slot.
pub const max_watches = 32;

/// root_owner is the park-table owner for the root task; a fiber uses its own
/// index instead.
const root_owner: u16 = std.math.maxInt(u16);

/// WatchPark records one watch-service registration and the task parked on it.
const WatchPark = struct { addr: usize, owner: u16 };
/// fiber_stack_bytes is the stack each task runs on.
pub const fiber_stack_bytes = 16 * 1024;
/// default_futex_spin_ns is the default busy wait before a futex await ecall.
pub const default_futex_spin_ns: u64 = user.default_futex_spin_ns;

/// Start is the task body `async`/`concurrent` hand the scheduler: the caller's
/// context (a copy the scheduler owns) and where to write the result.
const Start = *const fn (context: *const anyopaque, result: *anyopaque) void;

/// ctxMake builds a saved-context value from the generic (sp, fp, pc) triple.
/// `std.Io.fiber.Context` names those registers differently per architecture
/// (`rsp`/`rbp`/`rip` on x86_64), so the scheduler works in these three names.
inline fn ctxMake(sp: u64, fp: u64, pc: u64) std.Io.fiber.Context {
    return switch (builtin.cpu.arch) {
        .riscv64, .aarch64 => .{ .sp = sp, .fp = fp, .pc = pc },
        .x86_64 => .{ .rsp = sp, .rbp = fp, .rip = pc },
        else => @compileError("no saved-context fields for " ++ @tagName(builtin.cpu.arch)),
    };
}

/// Fiber is one suspended task: its saved registers, its stack and the copies
/// of the arguments and result the scheduler owns, plus the task-local state a
/// hart would otherwise keep in `IO` (cancelation and the stderr lock depth).
const Fiber = struct {
    io: *IO = undefined,
    /// index is the fiber's slot in the scheduler's array, so a running task can
    /// name itself without pointer arithmetic.
    index: u16 = 0,
    /// ctx is the fiber's saved machine state; contextSwitch writes it on the
    /// way out and reads it to resume.
    ctx: std.Io.fiber.Context = ctxMake(0, 0, 0),
    stack_mem: []u8 = &.{},
    stack_align: std.mem.Alignment = .@"1",
    args_mem: []u8 = &.{},
    args_align: std.mem.Alignment = .@"1",
    result_mem: []u8 = &.{},
    result_align: std.mem.Alignment = .@"1",
    start: Start = undefined,
    state: State = .free,
    /// cancel is set by `Future.cancel`/`Group.cancel`; every cancelation point
    /// checks it.
    cancel: bool = false,
    cancel_protection: std.Io.CancelProtection = .unblocked,
    /// stderr_depth is this task's recursion depth on the shared stderr lock,
    /// so a task holding it can log again without the depth belonging to another.
    stderr_depth: usize = 0,
    /// awaited_by is the task parked in `Future.await` on this one.
    awaited_by: ?u16 = null,

    const State = enum { free, ready, running, blocked, done };
};

/// IO is the `userdata` for the interface: the cancel-protection bit, the clock
/// when the program has one, and the stderr sink. It is the caller's state, not
/// a global, so `io()` can be built as often as a program likes.
pub const IO = struct {
    cancel_protection: std.Io.CancelProtection = .unblocked,
    /// cancel is the root's cancelation request. A fiber keeps its own in its
    /// `Fiber`; the root has no fiber to keep it, so it lives here.
    cancel: bool = false,
    /// time is the clock service. Without one the time methods report the
    /// failures `std.Io` defines for a clock that is not there.
    time: ?*time.Client = null,
    /// console, when given, is the bytestream sink `lockStderr` writes through.
    /// Its own buffer holds the output between chunks; the writer is built on
    /// first use (`stderrFile`).
    console: ?*bytestream.Sink = null,
    /// caps, when given, is the kernel client `futexWake` notifies through, so
    /// a wake reaches waiters by way of the trusted server rather than the raw
    /// syscall. Without one the raw syscall is used.
    caps: ?*kernel.Client = null,
    /// watch, when given, is the watch service pipe waits register with, so a
    /// task's real watches live in memory the program lends rather than in the
    /// bounded syscall set. The watch service's own pipe must stay on the raw
    /// syscall path.
    watch: ?*watch.Client = null,
    /// entropy, when given, is the random service client `random` and
    /// `randomSecure` draw from. Without one `randomSecure` reports
    /// `EntropyUnavailable` and `random` fills zeros, as in `std.Io.failing`.
    entropy: ?*random_svc.Client256 = null,
    /// fs, when given, is the tag-wired virtio-fs filesystem behind the
    /// `std.Io` directory and file methods. Without one those methods keep
    /// the `std.Io.failing` behavior.
    fs: ?*fs_svc.Fs = null,
    /// entropy_lock serializes the random pipe's single consumer across tasks:
    /// a draw can block on the lane, so only one task may be in `take` at a
    /// time.
    entropy_lock: std.Io.Mutex = .init,
    /// stderr is where `lockStderr` output goes. `std.Io.LockedStderr` is
    /// defined in terms of a file writer, so the console writer sits inside one;
    /// its file handle is never used, only its interface. A program with no
    /// console gets a discarding sink here, so logging is never a trap.
    stderr: std.Io.File.Writer = undefined,
    stderr_ready: bool = false,
    /// stderr_lock serializes stderr, and stderr_depth makes that lock
    /// recursive: a panic may log while the code it interrupted already holds
    /// it. A hart has one thread, so the depth alone is the owner.
    stderr_lock: std.Io.Mutex = .init,
    stderr_depth: usize = 0,

    /// futex_spin_ns is how long a futex wait polls the word before trapping.
    futex_spin_ns: u64 = default_futex_spin_ns,
    /// alloc backs fiber stacks and the per-task copies of arguments and
    /// results. Without one there is no concurrency: `concurrent` reports
    /// `ConcurrencyUnavailable` and `async` runs its function synchronously.
    alloc: ?std.mem.Allocator = null,
    /// The fiber scheduler. The root runs the loop; `ready` is the ring of
    /// tasks waiting to run and `current` is the task running now, or null
    /// while the root itself executes. `watches` is the AWAIT_ANY set, and
    /// `watch_owner` maps each slot to the task that registered it.
    fibers: [max_fibers]Fiber = undefined,
    ready: [max_fibers]u16 = undefined,
    /// sched_ready guards the one-time initialization of the scheduler tables.
    /// They are left undefined otherwise, so a program that never spawns a task
    /// does not pay to clear them.
    sched_ready: bool = false,
    ready_head: u16 = 0,
    ready_len: u16 = 0,
    watches: [max_watches]WatchAny = undefined,
    watch_owner: [max_watches]u16 = undefined,
    watch_len: u16 = 0,
    /// watch_parks maps watch-service registrations to the task parked on each,
    /// so the root can route a fired watch back to the task that registered it.
    watch_parks: [max_fibers]WatchPark = undefined,
    watch_park_len: usize = 0,
    /// root_fired is set when a fire routed to the root's own watch-park entry.
    root_fired: bool = false,
    current: ?u16 = null,
    /// sched_ctx is where a task's yield lands: the root saves its state here
    /// when it switches into a task and the task restores it to come back.
    sched_ctx: std.Io.fiber.Context = ctxMake(0, 0, 0),

    /// Options says what the interface should be built on.
    pub const Options = struct {
        /// time, when given, is the clock behind `now`, `clockResolution`,
        /// `sleep`, and futex timeouts. Without one they report
        /// `ClockUnavailable`, sleep does nothing, and timeouts are ignored, as
        /// in `std.Io.failing`.
        time: ?*time.Client = null,
        /// console, when given, is the bytestream sink `lockStderr` writes
        /// through. Its own buffer holds the output between chunks.
        console: ?*bytestream.Sink = null,
        /// caps, when given, is the kernel client wakes go through instead of
        /// the raw syscall.
        caps: ?*kernel.Client = null,
        /// watch, when given, is the watch service pipe waits register with.
        /// Its own pipe must be built on the raw syscall path.
        watch: ?*watch.Client = null,
        /// entropy, when given, is the random service client the random
        /// methods draw from.
        entropy: ?*random_svc.Client256 = null,
        /// fs, when given, implements the `std.Io` filesystem methods over a
        /// virtio-fs service region.
        fs: ?*fs_svc.Fs = null,
        /// futex_spin_ns is how long a futex wait busy-polls its word before
        /// issuing the await ecall. Zero disables the spin.
        futex_spin_ns: u64 = default_futex_spin_ns,
    };

    /// init returns the state an interface can be built on. Build it where it
    /// will live: from here on the state points at itself in places, so a copy
    /// is only ever made before it is used.
    pub inline fn init(options: Options) IO {
        return .{
            .time = options.time,
            .console = options.console,
            .caps = options.caps,
            .watch = options.watch,
            .entropy = options.entropy,
            .fs = options.fs,
            .futex_spin_ns = options.futex_spin_ns,
        };
    }

    /// io returns the `std.Io` interface over this state. The state must
    /// outlive the interface, which only holds a pointer to it.
    pub fn io(self: *IO) std.Io {
        return .{ .userdata = self, .vtable = &vtable };
    }

    /// stderrWriter is the stderr sink as an ordinary writer, so a program can
    /// print to it directly instead of going through `lockStderr`. It is null
    /// when the program was built without a console.
    pub fn stderrWriter(self: *IO) ?std.Io.Writer {
        if (self.console == null) return null;
        return self.stderrFile().interface;
    }

    /// stderrFile is the file-writer wrapper `LockedStderr` insists on, built on
    /// first use: it has to hold the interface, and the interface has to point
    /// at this state, which is not settled until the state is where the caller
    /// put it. That is why this cannot happen in `init`.
    fn stderrFile(self: *IO) *std.Io.File.Writer {
        if (!self.stderr_ready) {
            const i = self.io();
            self.stderr = .{
                .io = i,
                // The file is never touched: everything goes through
                // `interface`, which is the console writer or the discarding
                // sink.
                .file = .{ .handle = undefined, .flags = .{ .nonblocking = false } },
                .interface = if (self.console) |sink|
                    sink.writer(i)
                else
                    .{ .vtable = &discarding_vtable, .buffer = &.{} },
            };
            self.stderr_ready = true;
        }
        return &self.stderr;
    }

    /// futexWait blocks while the word at `ptr` equals its current value.
    ///
    /// With a clock wired, a timeout is honoured: the deadline is posted as a
    /// sleep to the time service, and the wait ends on whichever comes first,
    /// the word moving or the sleep being answered. Without a clock a timeout is
    /// ignored (there is nothing to time it with) and the wait runs until the
    /// word moves.
    pub fn futexWait(self: *IO, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        // Read the word once and keep it: the watch must carry the value the
        // check compared against, not a fresh read at the wait site. A
        // fresh read would observe a change that landed between the check
        // and the wait and then park on the already-advanced value forever.
        const word = wordAt(ptr);
        if (@as(u32, @truncate(word)) != expected) return; // already changed
        if (self.spinOnFutex(ptr, expected)) return;
        // Inside a task the wait parks the task, not the hart, so the deadline
        // is another watch the task blocks on rather than something the root
        // waits out itself.
        if (self.current != null) return self.futexWaitFiber(ptr, expected, timeout);
        const clock = self.time orelse return waitUnit(ptr, word);
        const iface = self.io();

        // Where the reply will land: the sleep's answer moves this word, so it
        // is the second watch of the wait. Reading it before posting the request
        // means an answer that arrives immediately is still seen as a change.
        const reply_word = clock.wakeWord();
        const reply = reply_word.*;
        const id = switch (timeout) {
            .none => return waitUnit(ptr, word),
            .duration => |d| clock.submitSleepFor(iface, nanosToU64(d.raw.toNanoseconds())) catch
                return waitUnit(ptr, word),
            .deadline => |t| clock.submitSleepUntil(iface, nanosToU64(t.raw.toNanoseconds())) catch
                return waitUnit(ptr, word),
        };
        waitWordOrSleep(clock, iface, ptr, word, id, reply);
    }

    /// futexWaitUncancelable is `futexWait` without a cancelation point, and so
    /// without a timeout.
    pub fn futexWaitUncancelable(self: *IO, ptr: *const u32, expected: u32) void {
        const word = wordAt(ptr);
        if (@as(u32, @truncate(word)) != expected) return;
        if (self.spinOnFutex(ptr, expected)) return;
        if (self.current != null) return self.futexWaitFiberUncancelable(ptr, expected);
        waitUnit(ptr, word);
    }

    /// spinOnFutex polls the user word for up to `futex_spin_ns`, returning
    /// true when the low 32 bits move away from `expected`. It never traps, so
    /// a fast wake avoids the await ecall entirely; after the budget expires
    /// the caller falls back to the normal wait path.
    fn spinOnFutex(self: *IO, ptr: *const u32, expected: u32) bool {
        if (self.futex_spin_ns == 0) return false;
        const p: *align(1) const volatile u64 = @ptrFromInt(@intFromPtr(ptr));
        // arm64 EL0 cannot read cntvct_el0 in this guest, so use a bounded
        // yield loop there instead of trapping.
        if (builtin.cpu.arch == .aarch64) {
            var remaining: u64 = @max(self.futex_spin_ns / 10, 1);
            while (remaining > 0) : (remaining -= 1) {
                if (@as(u32, @truncate(p.*)) != expected) return true;
                std.atomic.spinLoopHint();
            }
            return @as(u32, @truncate(p.*)) != expected;
        }
        const budget = spinTicks(self.futex_spin_ns);
        if (budget == 0) return false;
        const start = archCounter();
        while (archCounter() -% start < budget) {
            if (@as(u32, @truncate(p.*)) != expected) return true;
            std.atomic.spinLoopHint();
        }
        return @as(u32, @truncate(p.*)) != expected;
    }

    /// futexWake wakes at most `max_waiters` of the waiters on `ptr`; as in
    /// `std.Io.futexWake`, zero wakes none.
    ///
    /// With a capability client wired, the wake goes to the server as a one-way
    /// notify, which carries both the address and the count. The notify never
    /// blocks: if its lane is full it reports `WouldBlock`, and the wake falls
    /// back to the raw syscall so it is not lost.
    pub fn futexWake(self: *IO, ptr: *const u32, max_waiters: u32) void {
        if (max_waiters == 0) return;
        _ = self;
        // The wake is the raw notify: the kernel publishes it through its
        // PubSub, which wakes both syscall and watch-service waiters. The old
        // capability-client routing is superseded by `svc.kernel.Client`; this
        // is repointed when the userspace clients are migrated.
        user.notify(@intFromPtr(ptr), max_waiters);
    }

    /// randomSecure fills `buffer` with entropy from the random service. Without
    /// one it reports `EntropyUnavailable`, matching `std.Io.failing`.
    pub fn randomSecure(self: *IO, buffer: []u8) std.Io.RandomSecureError!void {
        const client = self.entropy orelse return error.EntropyUnavailable;
        return self.fillEntropy(client, buffer);
    }

    /// random fills `buffer` from the random service as well; it is at least as
    /// strong as `std.Io` requires. `std.Io.random` cannot report a failure, so
    /// a missing or failing service falls back to the failing behavior: zeros.
    pub fn random(self: *IO, buffer: []u8) void {
        const client = self.entropy orelse {
            @memset(buffer, 0);
            return;
        };
        self.fillEntropy(client, buffer) catch {
            @memset(buffer, 0);
        };
    }

    /// fillEntropy copies 256-bit draws from the client into `buffer`, so a
    /// buffer that is not a multiple of the draw size still fills completely.
    /// The lock serializes the pipe's single consumer across tasks.
    fn fillEntropy(self: *IO, client: *random_svc.Client256, buffer: []u8) std.Io.RandomSecureError!void {
        const iface = self.io();
        self.entropy_lock.lockUncancelable(iface);
        defer self.entropy_lock.unlock(iface);
        var i: usize = 0;
        while (i < buffer.len) {
            const e = client.take(iface) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.EntropyUnavailable,
            };
            const n = @min(e.len, buffer.len - i);
            @memcpy(buffer[i..][0..n], e[0..n]);
            i += n;
        }
    }

    /// checkCancel reports `error.Canceled` when the running task has a
    /// cancelation request and is not shielding itself.
    /// checkCancel reports `error.Canceled` when the running task has a
    /// cancelation request and is not shielding itself. A request signals only
    /// the next cancelation point, so reporting it consumes it; `recancel` arms
    /// it again for code that wants to keep propagating.
    pub fn checkCancel(self: *IO) std.Io.Cancelable!void {
        if (self.protection() == .blocked) return;
        if (self.current) |i| {
            if (self.fibers[i].cancel) {
                self.fibers[i].cancel = false;
                return error.Canceled;
            }
        } else if (self.cancel) {
            self.cancel = false;
            return error.Canceled;
        }
    }

    /// swapCancelProtection records and returns the previous protection bit for
    /// the running task.
    pub fn swapCancelProtection(self: *IO, new: std.Io.CancelProtection) std.Io.CancelProtection {
        const old = self.protection();
        if (self.current) |i| self.fibers[i].cancel_protection = new else self.cancel_protection = new;
        return old;
    }

    /// recancel re-arms a cancelation request the running task already
    /// observed, so the next cancelation point reports it again.
    pub fn recancel(self: *IO) void {
        if (self.current) |i| self.fibers[i].cancel = true else self.cancel = true;
    }

    /// now reads the clock service's time, or reports that there is no clock.
    pub fn now(self: *IO, clock: std.Io.Clock) std.Io.Timestamp {
        _ = clock;
        const client = self.time orelse return .zero;
        const nanos = client.now(self.io()) catch return .zero;
        return .fromNanoseconds(@intCast(nanos));
    }

    /// clockResolution reports the granularity the clock service claims, or that
    /// no clock is available.
    pub fn clockResolution(self: *IO, clock: std.Io.Clock) std.Io.Clock.ResolutionError!std.Io.Duration {
        _ = clock;
        const client = self.time orelse return error.ClockUnavailable;
        const nanos = client.resolution(self.io()) catch return error.ClockUnavailable;
        return .fromNanoseconds(@intCast(nanos));
    }

    /// sleep blocks until the timeout has passed on the clock service. Without a
    /// clock there is nothing to wait on, matching `std.Io.failing`.
    pub fn sleep(self: *IO, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const client = self.time orelse return;
        const iface = self.io();
        switch (timeout) {
            .none => {},
            // The service adds the duration to its own clock, so the guest never
            // needs a reading of its own to turn a duration into a deadline.
            .duration => |d| _ = client.sleepFor(iface, nanosToU64(d.raw.toNanoseconds())) catch {},
            .deadline => |t| _ = client.sleepUntil(iface, nanosToU64(t.raw.toNanoseconds())) catch {},
        }
    }

    /// lockStderr takes the stderr lock and hands back the sink, so logging can
    /// format into it. The lock is recursive: taking it again on the same hart
    /// only bumps the depth, which is what lets a panic handler log while the
    /// code it interrupted is mid-log.
    pub fn lockStderr(self: *IO, terminal_mode: ?std.Io.Terminal.Mode) std.Io.Cancelable!std.Io.LockedStderr {
        const depth = self.stderrDepth();
        if (depth.* == 0) try self.stderr_lock.lock(self.io());
        depth.* += 1;
        return .{ .file_writer = self.stderrFile(), .terminal_mode = terminal_mode orelse .no_color };
    }

    /// tryLockStderr is `lockStderr` without waiting: it reports null instead of
    /// blocking when another holder has it.
    pub fn tryLockStderr(self: *IO, terminal_mode: ?std.Io.Terminal.Mode) std.Io.Cancelable!?std.Io.LockedStderr {
        const depth = self.stderrDepth();
        if (depth.* == 0 and !self.stderr_lock.tryLock()) return null;
        depth.* += 1;
        return .{ .file_writer = self.stderrFile(), .terminal_mode = terminal_mode orelse .no_color };
    }

    /// unlockStderr sends whatever the last holder buffered and then releases
    /// the lock, which is the point where output becomes visible.
    pub fn unlockStderr(self: *IO) void {
        const depth = self.stderrDepth();
        if (depth.* == 0) return;
        depth.* -= 1;
        if (depth.* != 0) return;
        self.stderrFile().interface.flush() catch {};
        self.stderr_lock.unlock(self.io());
    }

    // --- the fiber scheduler ------------------------------------------------

    /// stderrDepth is the running task's stderr recursion depth: the task's own
    /// when a fiber runs, the state's when the root does.
    fn stderrDepth(self: *IO) *usize {
        if (self.current) |i| return &self.fibers[i].stderr_depth;
        return &self.stderr_depth;
    }

    /// protection is the running task's cancel-protection bit.
    fn protection(self: *IO) std.Io.CancelProtection {
        if (self.current) |i| return self.fibers[i].cancel_protection;
        return self.cancel_protection;
    }

    /// futexWaitFiber parks the running task on the futex word until it changes,
    /// the deadline passes, or the task is canceled. With a clock and a deadline
    /// it watches the sleep's reply lane too, so a task that sleeps concurrently
    /// with others has its own answer routed to it by the ask client.
    fn futexWaitFiber(self: *IO, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const client = switch (timeout) {
            .none => return self.futexWaitFiberNone(ptr, expected),
            else => self.time orelse return self.futexWaitFiberNone(ptr, expected),
        };
        const iface = self.io();

        // Where the answer will land: the sleep's reply moves this word, so it
        // is the second watch. Read it before posting the request so an answer
        // that comes at once is still seen as a change.
        const reply_word = client.wakeWord();
        const reply = reply_word.*;
        const id = switch (timeout) {
            .none => unreachable,
            .duration => |d| client.submitSleepFor(iface, nanosToU64(d.raw.toNanoseconds())),
            .deadline => |t| client.submitSleepUntil(iface, nanosToU64(t.raw.toNanoseconds())),
        } catch return self.futexWaitFiberNone(ptr, expected);

        const word_watch = watchOf(ptr);
        const reply_watch = watchOf(@ptrCast(reply_word));
        while (true) {
            // A cancelation while the sleep is parked must drop it too, or its
            // answer would arrive later with no one to collect it.
            self.checkCancel() catch |err| {
                client.cancel(iface, id) catch client.forget(id);
                return err;
            };
            if (@as(u32, @truncate(wordAt(ptr))) != expected) {
                // The word moved, so the deadline no longer matters: drop the
                // parked sleep, collecting its reply if it was answered anyway.
                client.cancel(iface, id) catch client.forget(id);
                return;
            }
            if (reply_word.* != reply) {
                // The sleep was answered, which is what a timeout means. `await`
                // files replies for other sleeping tasks on the way and parks
                // again until this one's answer arrives.
                _ = client.await(iface, id) catch {};
                return;
            }
            self.blockOn(&.{ word_watch, reply_watch });
        }
    }

    /// futexWaitFiberNone parks the running task on the futex word alone.
    fn futexWaitFiberNone(self: *IO, ptr: *const u32, expected: u32) std.Io.Cancelable!void {
        while (true) {
            try self.checkCancel();
            const word = wordAt(ptr);
            if (@as(u32, @truncate(word)) != expected) return;
            self.blockOn(&.{watchFrom(ptr, word)});
        }
    }

    /// futexWaitFiberUncancelable is `futexWaitFiber` without a cancelation point.
    fn futexWaitFiberUncancelable(self: *IO, ptr: *const u32, expected: u32) void {
        while (true) {
            const word = wordAt(ptr);
            if (@as(u32, @truncate(word)) != expected) return;
            self.blockOn(&.{watchFrom(ptr, word)});
        }
    }

    /// ensureSched clears the scheduler tables on first use.
    fn ensureSched(self: *IO) void {
        if (self.sched_ready) return;
        @memset(&self.fibers, Fiber{});
        self.ready_head = 0;
        self.ready_len = 0;
        self.watch_len = 0;
        self.watch_park_len = 0;
        self.root_fired = false;
        self.sched_ready = true;
    }

    /// spawn builds a task from `start` and its context: it allocates the stack
    /// and the copies of the context and result buffer the task owns, points a
    /// fresh context at the trampoline with the task in fp, and makes it ready.
    /// It does not run it.
    fn spawn(
        self: *IO,
        result_len: usize,
        result_alignment: std.mem.Alignment,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: Start,
    ) !u16 {
        const a = self.alloc orelse return error.ConcurrencyUnavailable;
        self.ensureSched();
        var idx: u16 = 0;
        while (idx < max_fibers) : (idx += 1) {
            if (self.fibers[idx].state == .free) break;
        } else return error.ConcurrencyUnavailable;

        const stack_align = std.mem.Alignment.fromByteUnits(16);
        const stack = try allocRaw(a, fiber_stack_bytes, stack_align);
        errdefer a.rawFree(stack, stack_align, @returnAddress());
        // A zero-length context or result still needs a correctly aligned
        // pointer for `start` to cast, so allocate one byte and keep the
        // requested length only for the memset below.
        const args = try allocRaw(a, @max(context.len, 1), context_alignment);
        errdefer a.rawFree(args, context_alignment, @returnAddress());
        @memcpy(args[0..context.len], context);
        const result = try allocRaw(a, @max(result_len, 1), result_alignment);
        errdefer a.rawFree(result, result_alignment, @returnAddress());

        // The trampoline finds its task in s0: the switch restores sp/fp/pc, and
        // fp is free because a fresh task has no frame to keep. On x86-64 the
        // stack must be biased by the return address the C ABI expects at entry,
        // since the trampoline jumps rather than calls.
        const f = &self.fibers[idx];
        const top = @intFromPtr(stack.ptr) + stack.len - switch (builtin.cpu.arch) {
            .x86_64 => 8,
            else => 0,
        };
        f.* = .{
            .io = self,
            .index = idx,
            .ctx = ctxMake(top, @intFromPtr(f), @intFromPtr(&fiberTrampoline)),
            .stack_mem = stack,
            .stack_align = stack_align,
            .args_mem = args,
            .args_align = context_alignment,
            .result_mem = result,
            .result_align = result_alignment,
            .start = start,
        };
        self.makeReady(idx);
        return idx;
    }

    /// makeReady enqueues a task to run, once.
    fn makeReady(self: *IO, idx: u16) void {
        const f = &self.fibers[idx];
        if (f.state == .ready) return;
        f.state = .ready;
        self.ready[(self.ready_head + self.ready_len) % max_fibers] = idx;
        self.ready_len += 1;
    }

    fn popReady(self: *IO) ?u16 {
        if (self.ready_len == 0) return null;
        const idx = self.ready[self.ready_head];
        self.ready_head = (self.ready_head + 1) % max_fibers;
        self.ready_len -= 1;
        return idx;
    }

    /// blockOn registers the running task's watches and switches to the root.
    /// It returns when the task is resumed; `watches` may be empty to wait on
    /// something other than the watch set (a task completion).
    fn blockOn(self: *IO, ws: []const WatchAny) void {
        const idx = self.current.?;
        for (ws) |w| {
            self.watches[self.watch_len] = w;
            self.watch_owner[self.watch_len] = idx;
            self.watch_len += 1;
        }
        const f = &self.fibers[idx];
        f.state = .blocked;
        switchCtx(&f.ctx, &self.sched_ctx);
    }

    /// removeWatches drops every watch a task registered, compacting the set.
    fn removeWatches(self: *IO, idx: u16) void {
        var i: usize = 0;
        while (i < self.watch_len) {
            if (self.watch_owner[i] == idx) {
                var j = i;
                while (j + 1 < self.watch_len) : (j += 1) {
                    self.watches[j] = self.watches[j + 1];
                    self.watch_owner[j] = self.watch_owner[j + 1];
                }
                self.watch_len -= 1;
            } else i += 1;
        }
    }

    /// switchTo runs a task until it blocks or finishes, then returns.
    fn switchTo(self: *IO, idx: u16) void {
        const f = &self.fibers[idx];
        self.current = idx;
        f.state = .running;
        switchCtx(&self.sched_ctx, &f.ctx);
        self.current = null;
    }

    /// runReady drains the ready ring, running each task to its next block.
    fn runReady(self: *IO) void {
        while (self.popReady()) |idx| {
            if (self.fibers[idx].state != .ready) continue;
            self.switchTo(idx);
            if (self.fibers[idx].state == .done) self.finishFiber(&self.fibers[idx]);
        }
    }

    /// park makes the task that owns the first already-changed watch ready
    /// without trapping. Only when nothing has changed does it call AWAIT_ANY,
    /// so a wake that makes several watches ready costs one trap rather than one
    /// per watch.
    fn park(self: *IO) void {
        if (self.watch_len == 0 and self.watch_park_len == 0) return;
        if (self.firstChanged()) |owner| {
            self.removeWatches(owner);
            self.makeReady(owner);
            return;
        }
        // Route any watch-service event that already arrived; if it readied a
        // task, runReady will pick it up next.
        if (self.drainWatchFires()) return;

        // The syscall await set is the local watches plus, when any task is
        // parked in the watch service, the service's fire cursor as one extra
        // watch. However many tasks are watch-parked, that costs one slot.
        var ws: [max_watches + 1]WatchAny = undefined;
        var n: usize = 0;
        for (self.watches[0..self.watch_len]) |w| {
            ws[n] = w;
            n += 1;
        }
        var fire_index: ?usize = null;
        if (self.watch_park_len != 0) {
            if (self.watch) |client| {
                fire_index = n;
                const fire = client.fireWake();
                ws[n] = user.Watch64.init(@constCast(fire), fire.*).any();
                n += 1;
            }
        }
        if (n == 0) return;

        const idx = user.await(ws[0..n]);
        // The host refuses a set it cannot hold. It should never happen, but a
        // refused index must not become an out-of-bounds owner lookup.
        if (idx >= n) return;
        if (fire_index) |fi| {
            if (idx == fi) {
                _ = self.drainWatchFires();
                return;
            }
        }
        const owner = self.watch_owner[idx];
        self.removeWatches(owner);
        self.makeReady(owner);
    }

    /// drainWatchFires routes every already-fired watch-service event to its
    /// task without blocking, returning whether it readied anything.
    fn drainWatchFires(self: *IO) bool {
        const client = self.watch orelse return false;
        var progressed = false;
        while (client.tryAwait()) |fired| {
            if (self.routeFire(fired)) progressed = true;
        }
        return progressed;
    }

    /// routeFire readies the task parked on `w`'s address, or marks the root
    /// fired, returning whether the address had a park entry.
    fn routeFire(self: *IO, w: WatchAny) bool {
        const addr = w.address();
        var i: usize = 0;
        while (i < self.watch_park_len) {
            if (self.watch_parks[i].addr == addr) {
                const owner = self.watch_parks[i].owner;
                self.watch_park_len -= 1;
                self.watch_parks[i] = self.watch_parks[self.watch_park_len];
                if (owner == root_owner) {
                    self.root_fired = true;
                } else {
                    self.makeReady(owner);
                }
                return true;
            }
            i += 1;
        }
        return false;
    }

    fn addWatchPark(self: *IO, addr: usize, owner: u16) void {
        self.watch_parks[self.watch_park_len] = .{ .addr = addr, .owner = owner };
        self.watch_park_len += 1;
    }

    fn removeWatchPark(self: *IO, addr: usize, owner: u16) void {
        var i: usize = 0;
        while (i < self.watch_park_len) {
            if (self.watch_parks[i].addr == addr and self.watch_parks[i].owner == owner) {
                self.watch_park_len -= 1;
                self.watch_parks[i] = self.watch_parks[self.watch_park_len];
                return;
            }
            i += 1;
        }
    }

    /// waiter returns the pipe wait strategy over this state. It registers pipe
    /// waits with the watch service and parks the task; the root drives the
    /// service's fire lane.
    pub fn waiter(self: *IO) dev.Waiter {
        return .{ .ctx = self, .wait = watchWait, .wake = watchWake };
    }

    /// watchPipe installs this state's waiter on `pipe` when a watch service is
    /// wired, and returns the pipe unchanged otherwise. The kernel pipe and the
    /// watch service's own pipe must stay on the raw syscall path.
    pub fn watchPipe(self: *IO, pipe: dev.Pipe) dev.Pipe {
        var p = pipe;
        if (self.watch != null) p.waiter = self.waiter();
        return p;
    }

    /// watchWait is the `dev.Waiter.wait` function: it registers `ptr`'s word
    /// with the watch service and parks until it fires. Without a watch client
    /// it falls back to the raw futex wait.
    fn watchWait(ctx: *anyopaque, iface: std.Io, ptr: *const u32, expect: u32) std.Io.Cancelable!void {
        const self: *IO = @ptrCast(@alignCast(ctx));
        const client = self.watch orelse return iface.futexWait(u32, ptr, expect);
        const word = wordAt(ptr);
        if (@as(u32, @truncate(word)) != expect) return;
        const w = watchFrom(ptr, word);
        // A pipe wait is one-shot but may be abandoned by cancelation, so use a
        // level subscription and always drop it on the way out; a one-shot
        // `watch` abandoned before it fires would linger in the kernel store.
        client.subscribe(self.io(), w) catch return iface.futexWait(u32, ptr, expect);
        defer client.unsubscribe(self.io(), w) catch {};
        if (self.current) |idx| {
            self.addWatchPark(w.address(), idx);
            defer self.removeWatchPark(w.address(), idx);
            self.blockOn(&.{});
            try self.checkCancel();
        } else {
            try self.watchWaitRoot(client, w.address());
        }
    }

    /// watchWake is the `dev.Waiter.wake` function. The wake is the ordinary
    /// notify, which the kernel publishes to both syscall and watch waiters.
    fn watchWake(ctx: *anyopaque, iface: std.Io, ptr: *const u32, max_waiters: u32) void {
        _ = ctx;
        iface.futexWake(u32, ptr, max_waiters);
    }

    /// watchWaitRoot parks the root on the watch service's fire lane until
    /// `addr` fires, routing other tasks' events as they arrive.
    fn watchWaitRoot(self: *IO, client: *watch.Client, addr: usize) std.Io.Cancelable!void {
        self.root_fired = false;
        self.addWatchPark(addr, root_owner);
        defer self.removeWatchPark(addr, root_owner);
        while (!self.root_fired) {
            if (self.drainWatchFires()) continue;
            const fired = client.await(self.io()) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
            _ = self.routeFire(fired);
        }
        try self.checkCancel();
    }

    /// firstChanged is the owner of the first watch whose word already differs
    /// from its belief, or null when none has. It is the same scan AWAIT_ANY
    /// makes in the host, so deciding it here changes only the number of traps.
    fn firstChanged(self: *IO) ?u16 {
        var i: usize = 0;
        while (i < self.watch_len) : (i += 1) {
            const w = self.watches[i];
            if (w.changed(wordAtAddr(w.address()))) return self.watch_owner[i];
        }
        return null;
    }

    /// runUntil drives the scheduler until a task finishes. Only the root may
    /// call it; a task that awaits another parks on the completion instead.
    fn runUntil(self: *IO, idx: u16) void {
        while (self.fibers[idx].state != .done) {
            self.runReady();
            if (self.fibers[idx].state == .done) return;
            if (self.watch_len == 0 and self.watch_park_len == 0) return; // every task is waiting on a task: deadlock
            self.park();
        }
    }

    /// finishFiber wakes whatever awaited the task. The result and stack stay
    /// until `releaseFiber`, so the awaiter can copy the result out.
    fn finishFiber(self: *IO, f: *Fiber) void {
        if (f.awaited_by) |w| {
            f.awaited_by = null;
            self.makeReady(w);
        }
    }

    /// awaitFiber waits for a task to finish: the root runs the scheduler, a
    /// task parks on the completion.
    fn awaitFiber(self: *IO, idx: u16) void {
        if (self.fibers[idx].state == .done) return;
        if (self.current) |me| {
            self.fibers[idx].awaited_by = me;
            self.blockOn(&.{});
        } else {
            self.runUntil(idx);
        }
    }

    /// releaseFiber returns a finished task's memory to the allocator.
    fn releaseFiber(self: *IO, idx: u16) void {
        const a = self.alloc orelse return;
        const f = &self.fibers[idx];
        if (f.stack_mem.len != 0) a.rawFree(f.stack_mem, f.stack_align, @returnAddress());
        if (f.args_mem.len != 0) a.rawFree(f.args_mem, f.args_align, @returnAddress());
        if (f.result_mem.len != 0) a.rawFree(f.result_mem, f.result_align, @returnAddress());
        f.* = .{};
    }

    /// asyncTask spawns a task, or runs it synchronously when there is no
    /// allocator to put it on a stack. Returning null means the result was
    /// written directly and `await` is a no-op.
    fn asyncTask(
        self: *IO,
        result: []u8,
        result_alignment: std.mem.Alignment,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: Start,
    ) ?*std.Io.AnyFuture {
        return self.concurrentTask(result.len, result_alignment, context, context_alignment, start) catch {
            start(context.ptr, result.ptr);
            return null;
        };
    }

    /// concurrentTask spawns a task and returns its handle without running it.
    fn concurrentTask(
        self: *IO,
        result_len: usize,
        result_alignment: std.mem.Alignment,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: Start,
    ) std.Io.ConcurrentError!*std.Io.AnyFuture {
        const idx = self.spawn(result_len, result_alignment, context, context_alignment, start) catch
            return error.ConcurrencyUnavailable;
        return @ptrCast(&self.fibers[idx]);
    }

    /// awaitTask waits for a task, optionally requesting cancelation first,
    /// copies its result into `result`, and releases it.
    fn awaitTask(self: *IO, any_future: *std.Io.AnyFuture, result: []u8, result_alignment: std.mem.Alignment, should_cancel: bool) void {
        _ = result_alignment;
        const f: *Fiber = @ptrCast(@alignCast(any_future));
        const idx = f.index;
        if (should_cancel) {
            f.cancel = true;
            if (f.state == .blocked) {
                self.removeWatches(idx);
                self.makeReady(idx);
            }
        }
        self.awaitFiber(idx);
        // A correct program always finishes the task. If every task is waiting
        // on another, `awaitFiber` returns with this one still blocked; leave it
        // and its memory alone rather than reuse a live stack.
        if (f.state != .done) return;
        const n = @min(result.len, f.result_mem.len);
        @memcpy(result[0..n], f.result_mem[0..n]);
        self.releaseFiber(idx);
    }
};

/// initIO initializes `storage` and returns the interface over it. The entry
/// keeps `storage` for the life of the program; a program that wants its own can
/// build one anywhere it likes, since nothing is global.
pub fn initIO(storage: *IO, options: IO.Options) std.Io {
    storage.* = IO.init(options);
    return storage.io();
}

/// trampolines adapts `std.Io`'s calling convention — an untyped `userdata`
/// pointer and no `self` — to the methods on `IO`.
const trampolines = struct {
    fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        return stateOf(userdata).futexWait(ptr, expected, timeout);
    }

    fn futexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
        stateOf(userdata).futexWaitUncancelable(ptr, expected);
    }

    fn futexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
        stateOf(userdata).futexWake(ptr, max_waiters);
    }

    fn random(userdata: ?*anyopaque, buffer: []u8) void {
        stateOf(userdata).random(buffer);
    }

    fn randomSecure(userdata: ?*anyopaque, buffer: []u8) std.Io.RandomSecureError!void {
        return stateOf(userdata).randomSecure(buffer);
    }

    fn checkCancel(userdata: ?*anyopaque) std.Io.Cancelable!void {
        return stateOf(userdata).checkCancel();
    }

    fn swapCancelProtection(userdata: ?*anyopaque, new: std.Io.CancelProtection) std.Io.CancelProtection {
        return stateOf(userdata).swapCancelProtection(new);
    }

    fn recancel(userdata: ?*anyopaque) void {
        stateOf(userdata).recancel();
    }

    fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        return stateOf(userdata).now(clock);
    }

    fn clockResolution(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Clock.ResolutionError!std.Io.Duration {
        return stateOf(userdata).clockResolution(clock);
    }

    fn sleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        return stateOf(userdata).sleep(timeout);
    }

    fn lockStderr(userdata: ?*anyopaque, terminal_mode: ?std.Io.Terminal.Mode) std.Io.Cancelable!std.Io.LockedStderr {
        return stateOf(userdata).lockStderr(terminal_mode);
    }

    fn tryLockStderr(userdata: ?*anyopaque, terminal_mode: ?std.Io.Terminal.Mode) std.Io.Cancelable!?std.Io.LockedStderr {
        return stateOf(userdata).tryLockStderr(terminal_mode);
    }

    fn unlockStderr(userdata: ?*anyopaque) void {
        stateOf(userdata).unlockStderr();
    }

    fn async(
        userdata: ?*anyopaque,
        result: []u8,
        result_alignment: std.mem.Alignment,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: Start,
    ) ?*std.Io.AnyFuture {
        return stateOf(userdata).asyncTask(result, result_alignment, context, context_alignment, start);
    }

    fn concurrent(
        userdata: ?*anyopaque,
        result_len: usize,
        result_alignment: std.mem.Alignment,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: Start,
    ) std.Io.ConcurrentError!*std.Io.AnyFuture {
        return stateOf(userdata).concurrentTask(result_len, result_alignment, context, context_alignment, start);
    }

    fn await(userdata: ?*anyopaque, any_future: *std.Io.AnyFuture, result: []u8, result_alignment: std.mem.Alignment) void {
        stateOf(userdata).awaitTask(any_future, result, result_alignment, false);
    }

    fn cancel(userdata: ?*anyopaque, any_future: *std.Io.AnyFuture, result: []u8, result_alignment: std.mem.Alignment) void {
        stateOf(userdata).awaitTask(any_future, result, result_alignment, true);
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingOperate(userdata, operation);
        return switch (operation) {
            .file_read_streaming => |op| .{ .file_read_streaming = fs.readStreaming(st.io(), op.file, op.data) },
            .file_write_streaming => |op| .{ .file_write_streaming = fs.writeStreaming(st.io(), op.file, op.header, op.data, op.splat) },
            else => std.Io.failingOperate(userdata, operation),
        };
    }

    fn dirCreateDir(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, permissions: std.Io.Dir.Permissions) std.Io.Dir.CreateDirError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirCreateDir(null, dir, sub_path, permissions);
        return fs.dirCreateDir(st.io(), dir, sub_path, permissions);
    }
    fn dirCreateDirPath(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, permissions: std.Io.Dir.Permissions) std.Io.Dir.CreateDirPathError!std.Io.Dir.CreatePathStatus {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirCreateDirPath(null, dir, sub_path, permissions);
        return fs.dirCreateDirPath(st.io(), dir, sub_path, permissions);
    }
    fn dirCreateDirPathOpen(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, permissions: std.Io.Dir.Permissions, options: std.Io.Dir.OpenOptions) std.Io.Dir.CreateDirPathOpenError!std.Io.Dir {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirCreateDirPathOpen(null, dir, sub_path, permissions, options);
        return fs.dirCreateDirPathOpen(st.io(), dir, sub_path, permissions, options);
    }
    fn dirOpenDir(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, options: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirOpenDir(null, dir, sub_path, options);
        return fs.dirOpenDir(st.io(), dir, sub_path, options);
    }
    fn dirStat(userdata: ?*anyopaque, dir: std.Io.Dir) std.Io.Dir.StatError!std.Io.Dir.Stat {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirStat(null, dir);
        return fs.dirStat(st.io(), dir);
    }
    fn dirStatFile(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, options: std.Io.Dir.StatFileOptions) std.Io.Dir.StatFileError!std.Io.File.Stat {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirStatFile(null, dir, sub_path, options);
        return fs.dirStatFile(st.io(), dir, sub_path, options);
    }
    fn dirAccess(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, options: std.Io.Dir.AccessOptions) std.Io.Dir.AccessError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirAccess(null, dir, sub_path, options);
        return fs.dirAccess(st.io(), dir, sub_path, options);
    }
    fn dirCreateFile(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirCreateFile(null, dir, sub_path, options);
        return fs.dirCreateFile(st.io(), dir, sub_path, options);
    }
    fn dirOpenFile(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirOpenFile(null, dir, sub_path, options);
        return fs.dirOpenFile(st.io(), dir, sub_path, options);
    }
    fn dirClose(userdata: ?*anyopaque, dirs: []const std.Io.Dir) void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return;
        return fs.dirClose(st.io(), dirs);
    }
    fn dirRead(userdata: ?*anyopaque, r: *std.Io.Dir.Reader, buffer: []std.Io.Dir.Entry) std.Io.Dir.Reader.Error!usize {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.noDirRead(null, r, buffer);
        return fs.dirRead(st.io(), r, buffer);
    }
    fn dirRealPath(userdata: ?*anyopaque, dir: std.Io.Dir, out_buffer: []u8) std.Io.Dir.RealPathError!usize {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirRealPath(null, dir, out_buffer);
        return fs.dirRealPath(st.io(), dir, out_buffer);
    }
    fn dirRealPathFile(userdata: ?*anyopaque, dir: std.Io.Dir, path_name: []const u8, out_buffer: []u8) std.Io.Dir.RealPathFileError!usize {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirRealPathFile(null, dir, path_name, out_buffer);
        return fs.dirRealPathFile(st.io(), dir, path_name, out_buffer);
    }
    fn dirDeleteFile(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8) std.Io.Dir.DeleteFileError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirDeleteFile(null, dir, sub_path);
        return fs.dirDeleteFile(st.io(), dir, sub_path);
    }
    fn dirDeleteDir(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8) std.Io.Dir.DeleteDirError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirDeleteDir(null, dir, sub_path);
        return fs.dirDeleteDir(st.io(), dir, sub_path);
    }
    fn dirRename(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_sub_path: []const u8, new_dir: std.Io.Dir, new_sub_path: []const u8) std.Io.Dir.RenameError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirRename(null, old_dir, old_sub_path, new_dir, new_sub_path);
        return fs.dirRename(st.io(), old_dir, old_sub_path, new_dir, new_sub_path);
    }
    fn dirRenamePreserve(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_sub_path: []const u8, new_dir: std.Io.Dir, new_sub_path: []const u8) std.Io.Dir.RenamePreserveError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirRenamePreserve(null, old_dir, old_sub_path, new_dir, new_sub_path);
        return fs.dirRenamePreserve(st.io(), old_dir, old_sub_path, new_dir, new_sub_path);
    }
    fn dirSymLink(userdata: ?*anyopaque, dir: std.Io.Dir, target_path: []const u8, sym_link_path: []const u8, flags: std.Io.Dir.SymLinkFlags) std.Io.Dir.SymLinkError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirSymLink(null, dir, target_path, sym_link_path, flags);
        return fs.dirSymLink(st.io(), dir, target_path, sym_link_path, flags);
    }
    fn dirReadLink(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, buffer: []u8) std.Io.Dir.ReadLinkError!usize {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirReadLink(null, dir, sub_path, buffer);
        return fs.dirReadLink(st.io(), dir, sub_path, buffer);
    }
    fn dirSetOwner(userdata: ?*anyopaque, dir: std.Io.Dir, owner: ?std.Io.File.Uid, group: ?std.Io.File.Gid) std.Io.Dir.SetOwnerError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirSetOwner(null, dir, owner, group);
        return fs.dirSetOwner(st.io(), dir, owner, group);
    }
    fn dirSetFileOwner(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, owner: ?std.Io.File.Uid, group: ?std.Io.File.Gid, options: std.Io.Dir.SetFileOwnerOptions) std.Io.Dir.SetFileOwnerError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirSetFileOwner(null, dir, sub_path, owner, group, options);
        return fs.dirSetFileOwner(st.io(), dir, sub_path, owner, group, options);
    }
    fn dirSetPermissions(userdata: ?*anyopaque, dir: std.Io.Dir, permissions: std.Io.Dir.Permissions) std.Io.Dir.SetPermissionsError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirSetPermissions(null, dir, permissions);
        return fs.dirSetPermissions(st.io(), dir, permissions);
    }
    fn dirSetFilePermissions(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, permissions: std.Io.File.Permissions, options: std.Io.Dir.SetFilePermissionsOptions) std.Io.Dir.SetFilePermissionsError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirSetFilePermissions(null, dir, sub_path, permissions, options);
        return fs.dirSetFilePermissions(st.io(), dir, sub_path, permissions, options);
    }
    fn dirSetTimestamps(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, options: std.Io.Dir.SetTimestampsOptions) std.Io.Dir.SetTimestampsError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.noDirSetTimestamps(null, dir, sub_path, options);
        return fs.dirSetTimestamps(st.io(), dir, sub_path, options);
    }
    fn dirHardLink(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_sub_path: []const u8, new_dir: std.Io.Dir, new_sub_path: []const u8, options: std.Io.Dir.HardLinkOptions) std.Io.Dir.HardLinkError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingDirHardLink(null, old_dir, old_sub_path, new_dir, new_sub_path, options);
        return fs.dirHardLink(st.io(), old_dir, old_sub_path, new_dir, new_sub_path, options);
    }
    fn fileStat(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingFileStat(null, file);
        return fs.fileStat(st.io(), file);
    }
    fn fileLength(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.LengthError!u64 {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingFileLength(null, file);
        return fs.fileLength(st.io(), file);
    }
    fn fileClose(userdata: ?*anyopaque, files: []const std.Io.File) void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return;
        return fs.fileClose(st.io(), files);
    }
    fn fileWritePositional(userdata: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingFileWritePositional(null, file, header, data, splat, offset);
        return fs.fileWritePositional(st.io(), file, header, data, splat, offset);
    }
    fn fileReadPositional(userdata: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingFileReadPositional(null, file, data, offset);
        return fs.fileReadPositional(st.io(), file, data, offset);
    }
    fn fileSeekBy(userdata: ?*anyopaque, file: std.Io.File, relative_offset: i64) std.Io.File.SeekError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingFileSeekBy(null, file, relative_offset);
        return fs.fileSeekBy(st.io(), file, relative_offset);
    }
    fn fileSeekTo(userdata: ?*anyopaque, file: std.Io.File, absolute_offset: u64) std.Io.File.SeekError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingFileSeekTo(null, file, absolute_offset);
        return fs.fileSeekTo(st.io(), file, absolute_offset);
    }
    fn fileSync(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingFileSync(null, file);
        return fs.fileSync(st.io(), file);
    }
    fn fileSetLength(userdata: ?*anyopaque, file: std.Io.File, length: u64) std.Io.File.SetLengthError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingFileSetLength(null, file, length);
        return fs.fileSetLength(st.io(), file, length);
    }
    fn fileSetOwner(userdata: ?*anyopaque, file: std.Io.File, owner: ?std.Io.File.Uid, group: ?std.Io.File.Gid) std.Io.File.SetOwnerError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingFileSetOwner(null, file, owner, group);
        return fs.fileSetOwner(st.io(), file, owner, group);
    }
    fn fileSetPermissions(userdata: ?*anyopaque, file: std.Io.File, permissions: std.Io.File.Permissions) std.Io.File.SetPermissionsError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingFileSetPermissions(null, file, permissions);
        return fs.fileSetPermissions(st.io(), file, permissions);
    }
    fn fileSetTimestamps(userdata: ?*anyopaque, file: std.Io.File, options: std.Io.File.SetTimestampsOptions) std.Io.File.SetTimestampsError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.noFileSetTimestamps(null, file, options);
        return fs.fileSetTimestamps(st.io(), file, options);
    }
    fn fileRealPath(userdata: ?*anyopaque, file: std.Io.File, out_buffer: []u8) std.Io.File.RealPathError!usize {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingFileRealPath(null, file, out_buffer);
        return fs.fileRealPath(st.io(), file, out_buffer);
    }
    fn fileHardLink(userdata: ?*anyopaque, file: std.Io.File, new_dir: std.Io.Dir, new_sub_path: []const u8, options: std.Io.File.HardLinkOptions) std.Io.File.HardLinkError!void {
        const st = stateOf(userdata);
        const fs = st.fs orelse return std.Io.failingFileHardLink(null, file, new_dir, new_sub_path, options);
        return fs.fileHardLink(st.io(), file, new_dir, new_sub_path, options);
    }
};

const vtable: std.Io.VTable = blk: {
    // Start from `std.Io.failing` and replace the synchronization, time, and
    // stderr entry points with the methods above.
    var vt = std.Io.failing.vtable.*;
    vt.futexWait = trampolines.futexWait;
    vt.futexWaitUncancelable = trampolines.futexWaitUncancelable;
    vt.futexWake = trampolines.futexWake;
    vt.random = trampolines.random;
    vt.randomSecure = trampolines.randomSecure;
    vt.checkCancel = trampolines.checkCancel;
    vt.swapCancelProtection = trampolines.swapCancelProtection;
    vt.recancel = trampolines.recancel;
    vt.now = trampolines.now;
    vt.clockResolution = trampolines.clockResolution;
    vt.sleep = trampolines.sleep;
    vt.lockStderr = trampolines.lockStderr;
    vt.tryLockStderr = trampolines.tryLockStderr;
    vt.unlockStderr = trampolines.unlockStderr;
    // Concurrency: spawn, await, and cancel tasks over the fiber scheduler.
    // `async` falls back to running the function itself when there is no
    // allocator; `concurrent` reports that. Groups keep the std default, which
    // runs members synchronously and never sets the group token.
    vt.async = trampolines.async;
    vt.concurrent = trampolines.concurrent;
    vt.await = trampolines.await;
    vt.cancel = trampolines.cancel;
    // Filesystem: a tag-wired virtio-fs service implements the directory and
    // file operations; without one the failing table remains.
    vt.operate = trampolines.operate;
    vt.dirCreateDir = trampolines.dirCreateDir;
    vt.dirCreateDirPath = trampolines.dirCreateDirPath;
    vt.dirCreateDirPathOpen = trampolines.dirCreateDirPathOpen;
    vt.dirOpenDir = trampolines.dirOpenDir;
    vt.dirStat = trampolines.dirStat;
    vt.dirStatFile = trampolines.dirStatFile;
    vt.dirAccess = trampolines.dirAccess;
    vt.dirCreateFile = trampolines.dirCreateFile;
    vt.dirOpenFile = trampolines.dirOpenFile;
    vt.dirClose = trampolines.dirClose;
    vt.dirRead = trampolines.dirRead;
    vt.dirRealPath = trampolines.dirRealPath;
    vt.dirRealPathFile = trampolines.dirRealPathFile;
    vt.dirDeleteFile = trampolines.dirDeleteFile;
    vt.dirDeleteDir = trampolines.dirDeleteDir;
    vt.dirRename = trampolines.dirRename;
    vt.dirRenamePreserve = trampolines.dirRenamePreserve;
    vt.dirSymLink = trampolines.dirSymLink;
    vt.dirReadLink = trampolines.dirReadLink;
    vt.dirSetOwner = trampolines.dirSetOwner;
    vt.dirSetFileOwner = trampolines.dirSetFileOwner;
    vt.dirSetPermissions = trampolines.dirSetPermissions;
    vt.dirSetFilePermissions = trampolines.dirSetFilePermissions;
    vt.dirSetTimestamps = trampolines.dirSetTimestamps;
    vt.dirHardLink = trampolines.dirHardLink;
    vt.fileStat = trampolines.fileStat;
    vt.fileLength = trampolines.fileLength;
    vt.fileClose = trampolines.fileClose;
    vt.fileWritePositional = trampolines.fileWritePositional;
    vt.fileReadPositional = trampolines.fileReadPositional;
    vt.fileSeekBy = trampolines.fileSeekBy;
    vt.fileSeekTo = trampolines.fileSeekTo;
    vt.fileSync = trampolines.fileSync;
    vt.fileSetLength = trampolines.fileSetLength;
    vt.fileSetOwner = trampolines.fileSetOwner;
    vt.fileSetPermissions = trampolines.fileSetPermissions;
    vt.fileSetTimestamps = trampolines.fileSetTimestamps;
    vt.fileRealPath = trampolines.fileRealPath;
    vt.fileHardLink = trampolines.fileHardLink;
    break :blk vt;
};

fn stateOf(userdata: ?*anyopaque) *IO {
    return @ptrCast(@alignCast(userdata.?));
}

/// archCounter reads the cheapest monotonic counter available in user mode.
fn archCounter() u64 {
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile (
            \\ rdtsc
            \\ shlq $32, %%rdx
            \\ orq %%rdx, %%rax
            : [v] "={rax}" (-> u64),
            :
            : .{ .rdx = true }),
        .riscv64 => asm volatile ("rdtime %[v]"
            : [v] "=r" (-> u64),
        ),
        .aarch64 => asm volatile ("mrs %[v], cntvct_el0"
            : [v] "=r" (-> u64),
        ),
        else => @compileError("no user counter for " ++ @tagName(builtin.cpu.arch)),
    };
}

/// spinTicks converts nanoseconds into the architecture counter's ticks. The
/// rates match the clocks the QEMU benches use: 4.5 GHz TSC on native x86,
/// 10 MHz time on riscv64, and the 1 GHz virtual counter on arm64.
fn spinTicks(ns: u64) u64 {
    return switch (builtin.cpu.arch) {
        .x86_64 => blk: {
            const scaled = @as(u128, ns) * 9 / 2;
            break :blk @intCast(@min(scaled, std.math.maxInt(u64)));
        },
        .riscv64 => ns / 100,
        .aarch64 => ns,
        else => @compileError("no spin ticks for " ++ @tagName(builtin.cpu.arch)),
    };
}

/// wordAt reads the 64-bit word containing the futex `ptr`. The syscall ABI
/// compares 64-bit values, while `std.Io`'s futex word is 32 bits; devices such
/// as `dev.Pipe` keep 64-bit cursors, so the wait must carry the whole word or
/// it would never match and the caller would spin.
fn wordAt(ptr: *const u32) u64 {
    return wordAtAddr(@intFromPtr(ptr));
}

/// wordAtAddr reads the machine word at `at`.
fn wordAtAddr(at: usize) u64 {
    const p: *align(1) const u64 = @ptrFromInt(at);
    return p.*;
}

/// wideAt reports whether the word at `ptr` is a whole machine word. The
/// `std.Io` futex interface only hands over a `*const u32`, so the width is
/// inferred from alignment: a pipe cursor is 8-byte aligned and 64-bit wide,
/// while a 32-bit futex word is only 4-byte aligned.
fn wideAt(ptr: *const u32) bool {
    return @intFromPtr(ptr) % 8 == 0;
}

/// switchCtx suspends the current context into `old` and resumes `new`. It
/// takes the two pointers directly rather than `std.Io.fiber.contextSwitch`'s
/// `Switch` struct: the compiler aliased that struct's address with a context
/// pointer, so the switch read `sched_ctx.sp` (zero) as the save address.
/// Saving only sp/fp and returning through the trailing label is the standard
/// coroutine switch. Every register the switch does not save must be named in
/// the clobber list, or the compiler keeps a live value in one across the
/// switch and it is silently replaced by the other task's. s1 is the easy one
/// to forget: it is callee-saved, so the ABI would have it preserved anyway.
inline fn switchCtx(old: *std.Io.fiber.Context, new: *const std.Io.fiber.Context) void {
    switch (builtin.cpu.arch) {
        .riscv64 => asm volatile (
            \\ lla t0, 0f
            \\ sd t0, 16(a0)
            \\ sd sp, 0(a0)
            \\ sd s0, 8(a0)
            \\ ld sp, 0(a1)
            \\ ld s0, 8(a1)
            \\ ld t0, 16(a1)
            \\ jr t0
            \\0:
            :
            : [old] "{a0}" (old),
              [new] "{a1}" (new),
            : .{
              .x1 = true,
              .x5 = true,
              .x6 = true,
              .x7 = true,
              .x9 = true,
              .x10 = true,
              .x11 = true,
              .x12 = true,
              .x13 = true,
              .x14 = true,
              .x15 = true,
              .x16 = true,
              .x17 = true,
              .x18 = true,
              .x19 = true,
              .x20 = true,
              .x21 = true,
              .x22 = true,
              .x23 = true,
              .x24 = true,
              .x25 = true,
              .x26 = true,
              .x27 = true,
              .x28 = true,
              .x29 = true,
              .x30 = true,
              .x31 = true,
              .memory = true,
            }),
        .x86_64 => asm volatile (
            \\ leaq 0f(%%rip), %%rdx
            \\ movq %%rsp, 0(%%rdi)
            \\ movq %%rbp, 8(%%rdi)
            \\ movq %%rdx, 16(%%rdi)
            \\ movq 0(%%rsi), %%rsp
            \\ movq 8(%%rsi), %%rbp
            \\ jmpq *16(%%rsi)
            \\0:
            :
            : [old] "{rdi}" (old),
              [new] "{rsi}" (new),
            : .{
              .rax = true,
              .rcx = true,
              .rdx = true,
              .rbx = true,
              .rsi = true,
              .rdi = true,
              .r8 = true,
              .r9 = true,
              .r10 = true,
              .r11 = true,
              .r12 = true,
              .r13 = true,
              .r14 = true,
              .r15 = true,
              .memory = true,
            }),
        // The save area is {sp, fp, pc}. x29 is the frame pointer, and the
        // switch restores the task pointer into it for the trampoline. x30
        // (the link register) is saved on the stack around the switch: LLVM
        // does not spill `lr` for an inline-asm clobber, so the compiler would
        // otherwise assume the caller's return address survives a switch into
        // another task and return to the wrong place.
        .aarch64 => asm volatile (
            \\ str x30, [sp, #-16]!
            \\ adr x9, 0f
            \\ str x9, [x0, #16]
            \\ mov x9, sp
            \\ str x9, [x0, #0]
            \\ str x29, [x0, #8]
            \\ ldr x9, [x1, #0]
            \\ mov sp, x9
            \\ ldr x29, [x1, #8]
            \\ ldr x9, [x1, #16]
            \\ br x9
            \\0:
            \\ ldr x30, [sp], #16
            :
            : [old] "{x0}" (old),
              [new] "{x1}" (new),
            : .{
              .x0 = true,
              .x1 = true,
              .x2 = true,
              .x3 = true,
              .x4 = true,
              .x5 = true,
              .x6 = true,
              .x7 = true,
              .x8 = true,
              .x9 = true,
              .x10 = true,
              .x11 = true,
              .x12 = true,
              .x13 = true,
              .x14 = true,
              .x15 = true,
              .x16 = true,
              .x17 = true,
              .x18 = true,
              .x19 = true,
              .x20 = true,
              .x21 = true,
              .x22 = true,
              .x23 = true,
              .x24 = true,
              .x25 = true,
              .x26 = true,
              .x27 = true,
              .x28 = true,
              .x29 = true,
              .memory = true,
            }),
        else => @compileError("switchCtx has no implementation for " ++ @tagName(builtin.cpu.arch)),
    }
}

/// allocRaw allocates `len` raw bytes at `alignment`, so the caller can use a
/// runtime alignment (the `Allocator.alignedAlloc` form requires a comptime one).
fn allocRaw(a: std.mem.Allocator, len: usize, alignment: std.mem.Alignment) ![]u8 {
    const p = a.rawAlloc(len, alignment, @returnAddress()) orelse return error.OutOfMemory;
    return p[0..len];
}

/// watchOf builds the wire watch for the futex word at `ptr`, tagged with its
/// width so the environment compares the right bytes.
fn watchOf(ptr: *const u32) WatchAny {
    if (wideAt(ptr)) return user.Watch64.init(@ptrFromInt(@intFromPtr(ptr)), wordAt(ptr)).any();
    return user.Watch32.init(@constCast(ptr), @truncate(wordAt(ptr))).any();
}

/// fiberTrampoline is how a new task starts: the switch restored the task
/// pointer into s0, so it moves that to the argument register and enters the
/// body. It never returns.
fn fiberTrampoline() callconv(.naked) noreturn {
    switch (builtin.cpu.arch) {
        .riscv64 => asm volatile (
            \\ mv a0, s0
            \\ j rvm_fiber_entry
        ),
        // switchCtx restores the task pointer into rbp on x86_64.
        .x86_64 => asm volatile (
            \\ movq %%rbp, %%rdi
            \\ jmp rvm_fiber_entry
        ),
        // switchCtx restores the task pointer into x29 on arm64.
        .aarch64 => asm volatile (
            \\ mov x0, x29
            \\ b rvm_fiber_entry
        ),
        else => @compileError("fiberTrampoline has no implementation for " ++ @tagName(builtin.cpu.arch)),
    }
}

comptime {
    // The trampoline names this entry from assembly, so it has to be emitted as
    // a symbol even though no Zig call reaches it.
    @export(&fiberEntry, .{ .name = "rvm_fiber_entry" });
}

/// fiberEntry runs a task's body, marks it done, wakes whoever awaited it, and
/// switches back to the root for the last time.
fn fiberEntry(raw: *anyopaque) callconv(.c) noreturn {
    const f: *Fiber = @ptrCast(@alignCast(raw));
    const self = f.io;
    f.start(f.args_mem.ptr, f.result_mem.ptr);
    f.state = .done;
    self.finishFiber(f);
    switchCtx(&f.ctx, &self.sched_ctx);
    unreachable;
}

/// waitUnit blocks until the word at `ptr` changes. `word` is the value the
/// caller's check compared against, so a change that lands before the wait is
/// still seen as a change rather than being mistaken for the starting value.
fn waitUnit(ptr: *const u32, word: u64) void {
    _ = user.awaitUnit(watchFrom(ptr, word));
}

/// watchFrom builds the width-correct watch for a word whose value was read at
/// `word`. It is the counterpart of `watchOf`: the caller captured the value
/// before checking, so the watch carries that value rather than a fresh read.
fn watchFrom(ptr: *const u32, word: u64) WatchAny {
    if (wideAt(ptr)) return user.Watch64.init(@ptrFromInt(@intFromPtr(ptr)), word).any();
    return user.Watch32.init(@constCast(ptr), @truncate(word)).any();
}

/// waitWordOrSleep waits for the futex word at `ptr` or for the reply to the
/// sleep `id`, whichever moves first, and then collects or drops the sleep.
/// `word` is the value the caller's check compared against.
///
/// Only one sleep is outstanding at a time (guest code here is sequential), so
/// a reply lane that moves is this sleep's answer.
fn waitWordOrSleep(clock: *time.Client, io: std.Io, ptr: *const u32, word: u64, id: u64, reply: u64) void {
    const reply_watch = user.Watch64.init(@constCast(clock.wakeWord()), reply).any();
    waitPair(clock, io, watchFrom(ptr, word), reply_watch, id);
}

/// waitPair waits for either of two watches and then settles the parked sleep.
fn waitPair(clock: *time.Client, io: std.Io, word_watch: user.WatchAny, reply_watch: user.WatchAny, id: u64) void {
    while (true) {
        if (word_watch.changed(wordAtAddr(word_watch.address()))) {
            // The word moved, so the deadline no longer matters: drop the parked
            // sleep. If it was answered anyway, `cancel` collects that reply.
            clock.cancel(io, id) catch clock.forget(id);
            return;
        }
        if (reply_watch.changed(wordAtAddr(reply_watch.address()))) {
            // The sleep was answered, which is what a timeout means.
            _ = clock.await(io, id) catch {};
            return;
        }
        // A spurious wakeup is expected: re-check both words and wait again.
        _ = user.await2(word_watch, reply_watch);
    }
}

/// discarding_vtable is the sink a program without a console logs into: the
/// bytes are counted and dropped.
const discarding_vtable: std.Io.Writer.VTable = .{ .drain = discardDrain, .flush = std.Io.Writer.noopFlush };

fn discardDrain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    _ = w;
    var n: usize = 0;
    for (data, 0..) |slice, i| n += slice.len * (if (i + 1 == data.len) splat else 1);
    return n;
}

/// nanosToU64 clamps a signed duration to the u64 range.
fn nanosToU64(ns: i96) u64 {
    if (ns <= 0) return 0;
    if (ns >= std.math.maxInt(u64)) return std.math.maxInt(u64);
    return @intCast(ns);
}
