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
    caps: *cap.Client,
    /// io is the dnu I/O interface the emulator runs on.
    io: std.Io,
    /// alloc backs the guest's host pages: every page the guest sees is a
    /// capability over a slice of this allocator's memory.
    alloc: std.mem.Allocator,
    /// console is where the guest's stdout and stderr go; null discards them.
    console: ?*std.Io.Writer,
    /// fs is the filesystem client the guest's file syscalls go to, or null
    /// when no filesystem was mounted (paths then answer `ENOENT`).
    fs: ?*posix.Client = null,
    /// config is the environment configuration the emulator was given.
    config: Config,
    /// next_pid numbers Linux processes across the emulator; pid 1 is the
    /// process the emulator started.
    next_pid: u64 = 0,
    /// guest_path is where the guest ELF sits in the mounted filesystem. The
    /// emulator answers `/proc/self/exe` (open and readlink) with it, so a
    /// program that looks up its own executable finds a real path.
    guest_path: []const u8 = &.{},
    /// own is the capability naming this emulator process, cached from
    /// `whoami`. It is how the emulator drops a mapping from its own space.
    own: ?cap.Cap.Token = null,
    /// own_table is the page table of the emulator's own space, built lazily
    /// from its root. Unmounting never allocates nodes, so it needs no pools:
    /// it is only used to drop the emulator's own mappings (the pages it hands
    /// the kernel, for instance).
    own_table: ?cap.PageTable = null,

    /// init builds the emulator's host state from the services a dnu program
    /// was given. The caller owns the environment: it turns the queue addresses
    /// it knows into these clients (`user.entrypoint(options)` does exactly
    /// that) and passes the result in, so the emulator itself names no
    /// environment. It does not spawn the guest: `run` fills in `root` and runs
    /// it.
    pub fn init(
        caps: *cap.Client,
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
        const root = Process.allocProcess(self) orelse return error.OutOfMemory;
        root.rand = self.config.seed;
        return root.run(image, argv, env);
    }

    /// runPath is `runCapture` for a guest ELF named by a filesystem path: the
    /// emulator reads the image through its filesystem client instead of being
    /// handed the bytes, so a multi-hundred-MiB compiler is never held twice.
    pub fn runPath(self: *Linux, path: []const u8, argv: []const []const u8, env: []const []const u8) !u64 {
        const root = Process.allocProcess(self) orelse return error.OutOfMemory;
        root.rand = self.config.seed;
        return root.runPath(path, argv, env);
    }

    /// ownTable returns the page table of the emulator's own space, building
    /// it from the root on first use.
    pub fn ownTable(self: *Linux) ?*cap.PageTable {
        if (self.own_table == null) {
            const me = self.ownIdentity() orelse return null;
            const root = self.caps.getRoot(self.io, me) catch return null;
            self.own_table = cap.PageTable.init(self.caps, self.io, root, 4);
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

    /// nextPid numbers a new process. Pid 1 is the emulator's own process.
    pub fn nextPid(self: *Linux) u64 {
        self.next_pid += 1;
        return self.next_pid;
    }

    /// servicePipes completes every parked pipe read that can now finish.
    pub fn servicePipes(self: *Linux) void {
        _ = self;
        for (&Process.process_pool) |*p| {
            if (!p.live) continue;
            _ = p.servicePipeWaiters();
        }
    }

    /// wakeWait4 replies to `parent_pid`'s parked `wait4` threads after one of
    /// its children exits.
    pub fn wakeWait4(self: *Linux, parent_pid: u64) void {
        _ = self;
        for (&Process.process_pool) |*p| {
            if (p.live and p.pid == parent_pid) {
                p.wakeWait4();
                return;
            }
        }
    }

    /// runLoop services every live process's forwarded ecalls until they have
    /// all exited, then returns the root process's status. A forked child is a
    /// second process with its own address space; the loop is what makes parent
    /// and child run together.
    pub fn runLoop(self: *Linux) !u64 {
        while (true) {
            var live: usize = 0;
            var progressed = false;
            for (&Process.process_pool) |*p| {
                if (!p.live) continue;
                for (p.threads) |tm| {
                    const t = tm orelse continue;
                    if (t.exited) continue;
                    live += 1;
                    while (t.server.serveReady(self.io) catch false) progressed = true;
                }
            }
            if (live == 0) break;
            self.servicePipes();
            if (progressed) continue;
            var watches: [Process.max_threads_total]user.WatchAny = undefined;
            var count: usize = 0;
            for (&Process.process_pool) |*p| {
                if (!p.live) continue;
                for (p.threads) |tm| {
                    const t = tm orelse continue;
                    if (t.exited) continue;
                    const head = t.server.pipe.lane(0).head;
                    watches[count] = user.Watch64.init(@ptrFromInt(@intFromPtr(head)), head.*).any();
                    count += 1;
                }
            }
            if (count == 0) break;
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
