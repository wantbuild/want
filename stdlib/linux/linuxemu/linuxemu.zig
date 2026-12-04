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
const fs = svc.fs;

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
    /// fs is the filesystem service client the guest's file syscalls go to, or
    /// null when no filesystem was mounted (paths then answer `ENOENT`).
    fs: ?*fs.Client = null,
    /// config is the environment configuration the emulator was given.
    config: Config,
    /// root is the emulated process (`Process.root` is its main thread, the one
    /// the kernel starts first). It starts null and is filled in by `run`,
    /// once the `Linux` has a stable address for the process to point back at.
    root: ?Process = null,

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
        fs_client: ?*fs.Client,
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
        self.root = Process.init(self);
        self.root.?.rand = self.config.seed;
        return self.root.?.run(image, argv, env);
    }

    /// run is `runCapture` followed by exiting with the guest's status. It does
    /// not return.
    pub fn run(self: *Linux, image: []const u8, argv: []const []const u8, env: []const []const u8) noreturn {
        const status = self.runCapture(image, argv, env) catch user.exit(0xfd);
        user.exit(status);
    }
};
