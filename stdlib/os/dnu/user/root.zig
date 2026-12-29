//! user is the user-space side of the rvm synchronization ABI.
//!
//! The syscall set is one signed count — `0` exits, `+n` awaits n watches, and
//! `-n` wakes n waiters — and nothing else. A guest program imports this file
//! and calls the wrappers; the host imports it only for `ECall` and the watch
//! types, so the guest `ecall` wrappers below are never analyzed on the host
//! (Zig compiles declarations lazily).
const std = @import("std");
const builtin = @import("builtin");
const faayn = @import("dnu/faayn");
const svc = @import("dnu/svc");
const caps = svc.caps;
const kernel = svc.kernel;
const pagetable = svc.pagetable;
const watch_svc = svc.watch;
const devio_svc = svc.devio;
const mem = svc.mem;
const virtiofs = svc.virtiofs;
const time = svc.time;
const socket = svc.socket;
const bytestream = svc.bytestream;
const launch = @import("dnu/launch");
const fs_mod = @import("fs.zig");
/// Launcher is the userspace `svc.kernel.Service` adapter `spawn` drives.
pub const Launcher = @import("Launcher.zig");

/// ECall and the watch types are the ABI: they live in the faayn module, so
/// the guest wrappers and the host decoder share one definition.
pub const ECall = faayn.Call;
pub const Watch = faayn.Watch;
pub const Watch8 = faayn.Watch8;
pub const Watch16 = faayn.Watch16;
pub const Watch32 = faayn.Watch32;
pub const Watch64 = faayn.Watch64;
pub const WatchAny = faayn.WatchAny;
pub const WatchSize = faayn.WatchSize;

/// The guest side of the ABI: one `ecall` and the calls built on it. `faayn`
/// re-exports them from whichever architecture implements the ABI, and they are
/// guest-side only (inline assembly), so the host imports this file without
/// ever analyzing them.
pub const exit = faayn.exit;
pub const notify = faayn.notify;
pub const awaitUnit = faayn.await1;
/// await_too_many is the out-of-range index returned when await rejects a too-large watch set.
pub const await_too_many = faayn.await_too_many;
pub const await = faayn.await;
pub const await2 = faayn.await2;
pub const await3 = faayn.await3;

/// default_futex_spin_ns is how long a futex wait busy-polls its word before
/// issuing the await ecall when no explicit value is configured.
pub const default_futex_spin_ns: u64 = 1_000;

/// IO is the state a user-space `std.Io` is built on, and `initIO` fills one in
/// and returns the interface over it. Nothing is global: the entry keeps one in
/// its own frame, and a program that wants another can build its own.
pub const IO = @import("io.zig").IO;
pub const initIO = @import("io.zig").initIO;

pub const PageAllocator = @import("PageAllocator.zig");
/// sandbox is the shared runtime for a dnu guest booted as PID 1: it reads the
/// host's scenario config and wires the fs and http service queues.
pub const sandbox = @import("sandbox.zig");
/// page_size is the granularity the DynMem allocator works at.
pub const page_size = PageAllocator.page_size;

pub const dev = @import("dnu/dev");

/// mountMemory mounts a boot handoff's memory capability list at a window; see
/// `dnu/launch/handoff.zig`. It is re-exported so a guest that only imports
/// `dnu/user` can still mount its memory.
pub const mountMemory = launch.mountMemory;
pub const mountMemoryTable = launch.mountMemoryTable;
pub const MountedMemory = launch.MountedMemory;

/// Init is what the host passes to a guest's `main`.
pub const Init = struct {
    /// regs is the hart's register file at entry: x0..x31, exactly as the host
    /// set them. x0 is always zero; x2 is the initial stack pointer and x10
    /// (a0) is the value the tests use as a role.
    ///
    /// It points at the block the entry saved on the stack, which stays valid
    /// for the life of the program: nothing ever reuses that frame.
    regs: *const [32]u64,
    /// io is the user `std.Io` adapter.
    io: std.Io,
    /// alloc hands out DynMem-backed pages: a `PageAllocator` over the service
    /// queues named in `Config`, or a failing allocator when the program asked
    /// for no heap.
    alloc: std.mem.Allocator,
    /// socket is the socket service client, when `Config.socket_queue` named a
    /// pipe for it. Its buffers must be memory the program owns: it grants them
    /// to the service through the same capability client the heap uses.
    socket: ?*socket.Client = null,
    /// stderr is the console writer, when `Config.console_queue` named a pipe
    /// for it: buffered, and the same sink `io.lockStderr` logs into. It is null
    /// when the program has no console, in which case logging is discarded.
    stderr: ?std.Io.Writer = null,
    /// caps is the kernel service client the parent wired. Every dnu program
    /// has one; a root server uses it to mount memory and manage identities.
    caps: ?*kernel.Client = null,
    /// config is the `Config` a dnu parent pointed the last register at. It is
    /// null for the first process, whose handoff is `boot` instead.
    config: ?*const Config = null,
    /// boot is the `launch.Handoff` the first process's parent pointed the last
    /// register at. It carries the raw resources (`memory`, `cores`, `uarts`,
    /// `timers`) ID 1 sets userspace up from; null for a scenario.
    boot: ?*const launch.Handoff = null,
};

/// Main is a guest program's entry point. Returning normally is a clean exit;
/// returning an error exits with that error's code, so the host can tell the two
/// apart without every program spelling out its own `exit`.
pub const Main = fn (Init) anyerror!void;

/// Config is the runtime environment a dnu parent hands the programs it
/// launches: the service pipes (and the heap base) that `entrypoint` wires.
pub const Config = struct {
    /// caps_queue and mem_queue are the queue memory of the capability and
    /// DynMem service pipes, sized with the clients' `pipe_config`.
    caps_queue: ?[]const u8 = null,
    mem_queue: ?[]const u8 = null,
    /// alloc_base is where the PageAllocator starts handing out pages. It must
    /// sit above everything the program already maps.
    alloc_base: u64 = 0x4_0000_0000,
    /// time_queue is the queue memory of the clock service pipe.
    time_queue: ?[]const u8 = null,
    /// random_queue is the queue memory of the entropy service pipe.
    random_queue: ?[]const u8 = null,
    /// socket_queue is the queue memory of the socket service pipe.
    socket_queue: ?[]const u8 = null,
    /// console_queue is the queue memory of the console's bytestream lane.
    console_queue: ?[]const u8 = null,
    /// futex_spin_ns is how long a futex wait polls the user word before the
    /// await ecall. Zero disables the spin.
    futex_spin_ns: u64 = default_futex_spin_ns,
};

/// entrypoint installs `main` as the program's `_start`, which exits for it:
/// status 0 when `main` returns, the error's code when it returns an error.
///
/// It is the handoff for a scenario: the parent places a `Config` and points
/// the last register at it, and the entry wires the services it names.
///
///     comptime { user.entrypoint(&main); }
pub fn entrypoint(comptime main: *const Main) void {
    begin(main, false);
}

/// entrypointBoot is `entrypoint` for ID 1: the last register points at a
/// `launch.Handoff` (the mounts the launcher installed) instead of a `Config`.
/// The entry builds the capability client and leaves the resources reachable
/// through `Init.boot` for a sandbox root to set userspace up from.
///
///     comptime { user.entrypointBoot(&main); }
pub fn entrypointBoot(comptime main: *const Main) void {
    begin(main, true);
}

/// Services is what the entry builds for a program: the clients `Config`
/// named, the allocator over them, and the `std.Io` on which they talk. It
/// lives in the thunk's frame, and the thunk never returns, so it lasts as long
/// as the program without anything being global.
const Services = struct {
    io_state: IO = .{},
    io: std.Io = undefined,
    alloc: std.mem.Allocator = std.mem.Allocator.failing,
    sock: ?*socket.Client = null,
    fs_adapter: fs_mod.Fs = undefined,

    cap_ask: caps.proto.FixedClient(32) = undefined,
    pt_ask: pagetable.proto.FixedClient(32) = undefined,
    devio_ask: devio_svc.proto.FixedClient(32) = undefined,
    wait_ask: kernel.wait_proto.FixedClient(512) = undefined,
    watch_client: watch_svc.Client = undefined,
    caps_client: kernel.Client = undefined,
    mem_ask: mem.proto.FixedClient(8) = undefined,
    mem_client: mem.Client = undefined,
    pages: PageAllocator = undefined,

    time_ask: time.proto.FixedClient(4) = undefined,
    time_client: time.Client = undefined,

    random_pipe: dev.Pipe = undefined,
    random_client: svc.random.Client256 = undefined,

    socket_ask: socket.proto.FixedClient(4) = undefined,
    socket_client: socket.Client = undefined,

    /// console_pipe is the bytestream lane's memory, and console_sink is the
    /// writing end over it. The sink owns its own output buffer; `Init.stderr`
    /// writes through the writer it hands out.
    console_pipe: dev.Pipe = undefined,
    console_sink: bytestream.Sink = undefined,

    /// wire builds the services `config` names: the capability client, the
    /// optional DynMem/clock/console/socket pipes, and the heap over them. The
    /// capability client comes first (the socket client grants through it), and
    /// the interface comes before the allocator (which uses it).
    fn wire(self: *Services, config: Config) void {
        self.alloc = std.mem.Allocator.failing;
        self.sock = null;
        // Every slice below comes from a `pipe_config`, so a rejected one is a
        // programming error rather than a runtime condition: `catch unreachable`
        // is a bug in the parent's Config, not a failure to report.
        if (config.caps_queue) |queue_mem| {
            const pipe = dev.Pipe.init(queue_mem, &kernel.client_lanes) catch unreachable;
            self.cap_ask = caps.proto.FixedClient(32).initOn(pipe, kernel.cap_ask_base) catch unreachable;
            self.pt_ask = pagetable.proto.FixedClient(32).initOn(pipe, kernel.page_table_ask_base) catch unreachable;
            self.devio_ask = devio_svc.proto.FixedClient(32).initOn(pipe, kernel.devio_ask_base) catch unreachable;
            self.wait_ask = kernel.wait_proto.FixedClient(512).initOn(pipe, kernel.wait_pipe_base + kernel.wait_ask_base) catch unreachable;
            const watch_view = dev.PipeView{ .pipe = pipe, .lane_offset = kernel.watch_lane_offset };
            self.watch_client = watch_svc.Client.init(watch_view);
            self.caps_client = kernel.Client.init(
                self.cap_ask.service(),
                self.pt_ask.service(),
                self.devio_ask.service(),
                self.wait_ask.service(),
                pipe.lane(kernel.wait_pipe_base + kernel.wait_notify_lane),
                watch_view,
            );
        }
        if (config.mem_queue) |queue_mem| {
            self.mem_ask = mem.proto.FixedClient(8).init(queue_mem) catch unreachable;
            self.mem_client = .init(self.mem_ask.service());
        }
        if (config.time_queue) |queue_mem| {
            self.time_ask = time.proto.FixedClient(4).init(queue_mem) catch unreachable;
            self.time_client = .init(self.time_ask.service());
        }
        if (config.random_queue) |queue_mem| {
            self.random_pipe = dev.Pipe.init(queue_mem, &svc.random.client_lanes) catch unreachable;
            self.random_client = .init(.{ .pipe = self.random_pipe, .lane_offset = 0 });
        }
        if (config.console_queue) |queue_mem| {
            self.console_pipe = dev.Pipe.init(queue_mem, &bytestream.lanes) catch unreachable;
            self.console_sink = bytestream.Sink.init(.{ .pipe = self.console_pipe, .lane_offset = 0 });
        }
        self.io = initIO(&self.io_state, .{
            .time = if (config.time_queue != null) &self.time_client else null,
            .console = if (config.console_queue != null) &self.console_sink else null,
            .caps = if (config.caps_queue != null) &self.caps_client else null,
            .watch = null,
            .entropy = if (config.random_queue != null) &self.random_client else null,
            .futex_spin_ns = config.futex_spin_ns,
        });

        // Non-kernel service pipes use the watch service for their waits; the
        // kernel pipe and the watch service's own pipe stay on the syscall path.
        if (config.mem_queue != null) self.mem_ask.pipe.waiter = self.io_state.waiter();
        if (config.time_queue != null) self.time_ask.pipe.waiter = self.io_state.waiter();
        if (config.random_queue != null) self.random_pipe.waiter = self.io_state.waiter();
        if (config.console_queue != null) self.console_pipe.waiter = self.io_state.waiter();

        // Both service queues make a heap; anything less means no heap. The
        // scheduler hands each task a stack from it, so a program with no heap
        // has no concurrency either (`async` runs synchronously).
        if (config.caps_queue != null and config.mem_queue != null) {
            self.pages.init(&self.caps_client, &self.mem_client, self.io, config.alloc_base);
            self.alloc = self.pages.allocator();
            self.io_state.alloc = self.alloc;
        }

        if (config.socket_queue) |queue_mem| {
            if (config.caps_queue == null) exit(0xee);
            self.socket_ask = socket.proto.FixedClient(4).init(queue_mem) catch unreachable;
            self.socket_client = .init(self.socket_ask.service(), &self.caps_client);
            self.socket_ask.pipe.waiter = self.io_state.waiter();
            self.sock = &self.socket_client;
        }
    }

    /// wireBoot builds the capability client ID 1 gets from the tagged cap
    /// pipe mount of its handoff, and the bare interface it runs on. The raw
    /// resources stay reachable through `Init.boot` for a sandbox root to set
    /// userspace up from.
    fn wireBoot(self: *Services, config: launch.Handoff) void {
        self.alloc = std.mem.Allocator.failing;
        self.sock = null;
        const cap_mount = launch.findTag(&config, launch.TAG_SVC_CAP) orelse unreachable;
        const queue = @as([*]u8, @ptrFromInt(cap_mount.dst))[0..kernel.pipe_size];
        const pipe = dev.Pipe.init(queue, &kernel.client_lanes) catch unreachable;
        self.cap_ask = caps.proto.FixedClient(32).initOn(pipe, kernel.cap_ask_base) catch unreachable;
        self.pt_ask = pagetable.proto.FixedClient(32).initOn(pipe, kernel.page_table_ask_base) catch unreachable;
        self.devio_ask = devio_svc.proto.FixedClient(32).initOn(pipe, kernel.devio_ask_base) catch unreachable;
        self.wait_ask = kernel.wait_proto.FixedClient(512).initOn(pipe, kernel.wait_pipe_base + kernel.wait_ask_base) catch unreachable;
        const watch_view = dev.PipeView{ .pipe = pipe, .lane_offset = kernel.watch_lane_offset };
        self.watch_client = watch_svc.Client.init(watch_view);
        self.caps_client = kernel.Client.init(
            self.cap_ask.service(),
            self.pt_ask.service(),
            self.devio_ask.service(),
            self.wait_ask.service(),
            pipe.lane(kernel.wait_pipe_base + kernel.wait_notify_lane),
            watch_view,
        );
        self.io = initIO(&self.io_state, .{ .caps = &self.caps_client, .watch = &self.watch_client });
        self.wireVirtiofs(&config);
    }

    /// wireVirtiofs finds the handoff's root virtio-fs service tag and wires
    /// it both as the raw client and as `std.Io`'s filesystem. A missing,
    /// malformed, or failing region leaves the filesystem methods failing.
    fn wireVirtiofs(self: *Services, handoff: *const launch.Handoff) void {
        const region = launch.findVirtiofs(handoff) orelse return;
        const bytes = @as([*]u8, @ptrFromInt(region.dst))[0..@intCast(region.bytes)];
        fs_mod.Fs.init(&self.fs_adapter, bytes, region.phys) catch return;
        self.fs_adapter.start(self.io) catch return;
        self.io_state.fs = &self.fs_adapter;
    }
};

/// os carries the path limits `std.Io.Dir` asks the program root for on a
/// freestanding target. A guest that uses directory paths or iteration can
/// declare `pub const os = user.os;` beside its `std_options`.
pub const os = struct {
    pub const PATH_MAX: usize = 4096;
    pub const NAME_MAX: usize = 255;
};

/// cwd is the `std_options_cwd` hook a freestanding dnu guest can declare so
/// `std.Io.Dir.cwd()` works without a `std.posix.AT` table. On a target with
/// real integer handles it is the usual fd `-100`; on a freestanding target
/// both `Dir` and `File` handles are zero-sized and the adapter tracks the
/// active handle itself.
pub fn cwd() std.Io.Dir {
    if (comptime @sizeOf(std.Io.Dir.Handle) == 0) return .{ .handle = {} };
    return .{ .handle = @intCast(-100) };
}

/// virtiofsClient returns the virtio-fs client the entry tag-wired, or null
/// when no valid service tag was present. It lets a boot-root program (the
/// sandbox and linuxemu) reuse the already-initialized service instead of
/// resetting its ring with a second client.
pub fn virtiofsClient(io: std.Io) ?*virtiofs.Client {
    const userdata = io.userdata orelse return null;
    const st: *IO = @ptrCast(@alignCast(userdata));
    const attached = st.fs orelse return null;
    return &attached.vfs;
}

/// begin generates the entry and the thunk it jumps to.
///
/// The entry is naked: every register still holds the host's value, so it saves
/// the whole register file onto the stack before any compiled code can clobber
/// it, then jumps to `thunk` with the saved block as its only argument. The
/// thunk runs as ordinary code: it calls `setup` if the program has one, builds
/// `Init`, calls `main`, and exits with 0 if `main` returns.
fn begin(comptime main: *const Main, comptime is_boot: bool) void {
    const Entry = entryFor(main, is_boot);
    comptime {
        @export(&Entry.thunk, .{ .name = "user_entry_thunk" });
        @export(&Entry.entry, .{ .name = "_start" });
        @export(&Entry.nativeEntry, .{ .name = "user_native_entry" });
    }
}

/// entryFor generates the pair of functions `begin` exports. It is a type
/// function so the generated code can refer to `main` and `setup` directly:
/// container declarations cannot capture an enclosing function's parameters
/// any other way.
fn entryFor(comptime main: *const Main, comptime is_boot: bool) type {
    return struct {
        fn thunk(regs: *const [32]u64) callconv(.c) noreturn {
            // Everything the program's services need lives in this frame: the
            // thunk never returns, so it is as long-lived as a global would be.
            // It starts undefined: `wire`/`wireBoot` fill in what the config
            // asked for, and paying to clear a multi-kilobyte table the program
            // may never use would be the first thing every guest did.
            var services: Services = undefined;
            if (is_boot) {
                // ID 1: the last register points at the wire `launch.Handoff`;
                // its slice pointers are offsets from there, in the launcher's
                // address space, so rebuild them for ours.
                const raw: *const launch.Handoff = @ptrFromInt(regs[31]);
                const config = launch.Handoff.initLoad(@ptrFromInt(regs[31]), raw);
                services.wireBoot(config);
                main(.{
                    .regs = regs,
                    .boot = &config,
                    .io = services.io,
                    .alloc = services.alloc,
                    .caps = &services.caps_client,
                }) catch |err| exit(@intFromError(err));
            } else {
                // A scenario: the last register points at a `Config` its dnu
                // parent wired.
                const config: *const Config = @ptrFromInt(regs[31]);
                services.wire(config.*);
                main(.{
                    .regs = regs,
                    .config = config,
                    .io = services.io,
                    .alloc = services.alloc,
                    .socket = services.sock,
                    .stderr = services.io_state.stderrWriter(),
                    .caps = if (config.caps_queue != null) &services.caps_client else null,
                }) catch |err| exit(@intFromError(err));
            }
            exit(0);
        }

        fn entry() callconv(.naked) noreturn {
            switch (builtin.cpu.arch) {
                .riscv64 => asm volatile (
                // The save area is the 256 bytes below sp. x2 is stored before
                // the adjust so it records the *original* stack pointer; x5
                // onwards are stored through sp, which is valid at entry.
                    \\ sd x2, -240(sp)
                    \\ addi sp, sp, -256
                    \\ sd zero, 0(sp)
                    \\ sd x1, 8(sp)
                    \\ sd x3, 24(sp)
                    \\ sd x4, 32(sp)
                    \\ sd x5, 40(sp)
                    \\ sd x6, 48(sp)
                    \\ sd x7, 56(sp)
                    \\ sd x8, 64(sp)
                    \\ sd x9, 72(sp)
                    \\ sd x10, 80(sp)
                    \\ sd x11, 88(sp)
                    \\ sd x12, 96(sp)
                    \\ sd x13, 104(sp)
                    \\ sd x14, 112(sp)
                    \\ sd x15, 120(sp)
                    \\ sd x16, 128(sp)
                    \\ sd x17, 136(sp)
                    \\ sd x18, 144(sp)
                    \\ sd x19, 152(sp)
                    \\ sd x20, 160(sp)
                    \\ sd x21, 168(sp)
                    \\ sd x22, 176(sp)
                    \\ sd x23, 184(sp)
                    \\ sd x24, 192(sp)
                    \\ sd x25, 200(sp)
                    \\ sd x26, 208(sp)
                    \\ sd x27, 216(sp)
                    \\ sd x28, 224(sp)
                    \\ sd x29, 232(sp)
                    \\ sd x30, 240(sp)
                    \\ sd x31, 248(sp)
                    \\ mv a0, sp
                    \\ j user_entry_thunk
                ),
                // An ELF entry point is entered with a 16-aligned sp, but the C
                // ABI expects `sp % 16 == 8` on entry to a function. Re-align and
                // make room for a return address; the role is already in rdi.
                .x86_64 => asm volatile (
                    \\ andq $-16, %rsp
                    \\ subq $8, %rsp
                    \\ jmp user_native_entry
                ),
                .aarch64 => asm volatile ("b user_native_entry"),
                else => @compileError("user: no _start for " ++ @tagName(builtin.cpu.arch)),
            }
        }

        /// nativeEntry is the body `_start` jumps to on x86_64 and aarch64: the
        /// environment sets the handoff registers directly, so no raw register
        /// file is needed. It synthesizes the riscv-shaped block the thunk
        /// reads: `rdi` is the `Config`, `rsi` the scenario/role word (a0), and
        /// `rdx` the scenario size (a1), and the last register is the `Config`
        /// pointer too.
        fn nativeEntry(config: u64, role: u64, scenario_max: u64) callconv(.c) noreturn {
            var regs: [32]u64 = @splat(0);
            regs[10] = role;
            regs[11] = scenario_max;
            regs[31] = config;
            thunk(&regs);
        }
    };
}

/// spawn launches `img` under a new identity through the capability service,
/// using the userspace `Launcher` adapter. It returns the child's status.
pub fn spawn(io: std.Io, cc: *kernel.Client, config: launch.Config, img: launch.Image) !u64 {
    var client = try Launcher.Client.fromClient(cc, io);
    return launch.launch(client.service(), client.launchConfig(config), img);
}

test "spawn is reachable for userspace launchers" {
    // Keeping `spawn` referenced here keeps the userspace launcher path from
    // rotting: it is the only caller of `Launcher`.
    _ = &spawn;
    _ = &Launcher.Client.fromClient;
}

test "virtio-fs service tags round trip" {
    const a = std.testing.allocator;
    const tag = try launch.virtiofsTag(a, 0x1234_5000);
    defer a.free(tag);
    try std.testing.expectEqualStrings("dnu/svc/virtiofs:12345000", tag);
    try std.testing.expectEqual(@as(?u64, 0x1234_5000), launch.parseVirtiofsTag(tag));
    try std.testing.expectEqual(@as(?u64, null), launch.parseVirtiofsTag("dnu/svc/virtiofs"));
    try std.testing.expectEqual(@as(?u64, null), launch.parseVirtiofsTag("dnu/svc/virtiofs:"));
    try std.testing.expectEqual(@as(?u64, null), launch.parseVirtiofsTag("dnu/svc/virtiofs:xyz"));
}

test "fs adapter surface compiles" {
    std.testing.refAllDecls(fs_mod);
}
