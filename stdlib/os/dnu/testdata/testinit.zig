//! testinit is the first userspace process and is the payload given in the boot
//! `Config`. It expects a capability service, a slice of `Cap.Token` in a0/a1,
//! and the scenario region and scratch region the boot mapped in a2/a3/a4.
//!
//! Once in userspace it is the root: it reads the scenario descriptor the host
//! placed at the start of the scenario region, loads the scenario ELF that
//! follows it, and runs one environment per role. It also hosts the kernel's
//! peers for the scenario: today the DynMem service, whose server runs here and
//! mints straight over the scratch memory it already holds.

const std = @import("std");
const builtin = @import("builtin");
const launch = @import("dnu/launch");
const scenario_mod = @import("dnu/scenario");
const svc = @import("dnu/svc");
const cap = svc.cap;
const ecall = svc.ecall;
const mem = svc.mem;
const time = svc.time;
const random = svc.random;
const bytestream = svc.bytestream;
const dev = user.dev;
const user = @import("dnu/user");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// page_bytes is the page size the scenario segments are rounded to.
const page_bytes: u64 = 4096;
/// slot_bits is the schedule width `testinit` and its children share. The boot
/// gives `testinit` slot 0, so it schedules child `i` at slot `i + 1`; small
/// scenarios use eight slots and larger ones sixteen.
const max_envs: usize = 15;
/// max_cores bounds the cores a scenario spreads across.
const max_cores: usize = 8;
/// scenario_va is where the boot maps the host's scenario blob. It is test
/// information, so it lives here in the testinit ELF rather than in the
/// `launch.Handoff` the boot hands over.
const scenario_va: u64 = 0x6_0000_0000;
/// mem_va is where testinit maps the `memory` capability the boot granted; the
/// child stacks, service pipes, and heaps are carved from this window.
const mem_va: u64 = 0x7_0000_0000;
/// mem_pipe_va is where a scenario's DynMem pipe is mapped in each child.
const mem_pipe_va: u64 = 0x1_0002_4000;

/// server_pool backs the small maps the hosted service servers own. `testinit`
/// has no heap of its own -- it is the one that would hand one out -- so its own
/// bookkeeping comes from a fixed buffer.
var server_pool: [32 * 1024]u8 align(16) = undefined;

/// ElfHeader is the leading ELF64 file header, from the file start.
const ElfHeader = extern struct {
    ident: [16]u8,
    e_type: u16,
    e_machine: u16,
    e_version: u32,
    e_entry: u64,
    e_phoff: u64,
    e_shoff: u64,
    e_flags: u32,
    e_ehsize: u16,
    e_phentsize: u16,
    e_phnum: u16,
    e_shentsize: u16,
    e_shnum: u16,
    e_shstrndx: u16,
};

/// ProgramHeader is one ELF64 program header; `e_phentsize` is its stride.
const ProgramHeader = extern struct {
    p_type: u32,
    p_flags: u32,
    p_offset: u64,
    p_vaddr: u64,
    p_paddr: u64,
    p_filesz: u64,
    p_memsz: u64,
    p_align: u64,
};

const pt_load: u32 = 1;
const em_riscv: u16 = 243;
/// em_expected is the ELF machine the scenario must carry for this target.
const em_expected: u16 = switch (builtin.cpu.arch) {
    .riscv64 => em_riscv,
    .x86_64 => 0x3e,
    .aarch64 => 0xb7,
    else => @compileError("testinit: no ELF machine for " ++ @tagName(builtin.cpu.arch)),
};

/// MemService is the DynMem `Service` `testinit` hosts. It owns no staging
/// space: the pages it hands out are the scratch pages `testinit` already
/// mapped, so it mints over their addresses directly. The capability it mints
/// is sealed for `testinit`, so it reseals it for the client with `transfer`:
/// the client's own capability server is the one that must open it.
const MemService = struct {
    caps: *svc.kernel.Client,
    io: std.Io,
    /// child is the identity the minted capabilities are resealed for.
    child: cap.Identity,
    /// table is `testinit`'s page table, so the service drops its own mapping
    /// once the client owns the pages.
    table: *svc.pagetable.PageTable,
    /// next and limit bound the scratch run this service hands out.
    next: u64,
    limit: u64,

    fn service(self: *MemService) mem.Service {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = mem.Service.VTable{ .alloc = allocFn, .free = freeFn };

    fn allocFn(ctx: *anyopaque, io: std.Io, pages: u64) anyerror!cap.Cap.Token {
        _ = io;
        const self: *MemService = @ptrCast(@alignCast(ctx));
        if (pages == 0) return error.OutOfMemory;
        // A capability names a power-of-two run of pages, so allocate the
        // smallest such run covering the request. The caller maps only the
        // pages it asked for; the tail is padding.
        const alloc_pages = std.math.ceilPowerOfTwoAssert(u64, pages);
        const bytes = std.math.mul(u64, alloc_pages, page_bytes) catch return error.OutOfMemory;
        const at = self.next;
        if (at + bytes > self.limit) return error.OutOfMemory;
        self.next = at + bytes;
        // The client sees memory it never wrote before, so clear it.
        @memset(@as([*]u8, @ptrFromInt(at))[0..@intCast(bytes)], 0);
        const mine = try self.table.mintRun(at, bytes);
        const tok = try self.caps.cap.transfer(self.io, mine.tok, self.child);
        // The client is the page's only user now. Drop the scratch mapping so
        // a page it later hands to `create` is exclusive to its environment.
        self.table.unmapRange(at, bytes) catch {};
        return tok;
    }

    /// free has nothing to do: the scratch is a bump region, and a released
    /// capability only stops naming pages it already owned.
    fn freeFn(ctx: *anyopaque, io: std.Io, tok: cap.Cap.Token) void {
        _ = ctx;
        _ = io;
        _ = tok;
    }
};

/// pipeLen is the scratch length a service pipe needs: `size` bytes rounded up
/// to a power-of-two number of pages, because a capability names a
/// power-of-two run.
fn pipeLen(comptime size: usize) u64 {
    const pages = (size + page_bytes - 1) / page_bytes;
    var pow: u64 = 1;
    while (pow < pages) pow <<= 1;
    return pow * page_bytes;
}

const mem_pipe_len = pipeLen(mem.Client.pipe_config.size());
const time_pipe_len = pipeLen(time.Client.pipe_config.size());
const random_pipe_len = pipeLen(random.pipe_size);
const console_pipe_len = pipeLen(bytestream.pipe_config.size());
/// The exact sizes the pipe views need; the scratch mapping is rounded up to a
/// power-of-two run for the capability, but `dev.Pipe.init` wants the footprint.
const mem_pipe_size = mem.Client.pipe_config.size();
const time_pipe_size = time.Client.pipe_config.size();
const random_pipe_size = random.pipe_size;
const console_pipe_size = bytestream.pipe_config.size();
/// uart is the real serial device the boot mapped in. Only the console server
/// writes it; the kernel is not told about it. The riscv64 machine memory-maps
/// it, and the amd64 machine exposes it on the 16550 I/O ports.
const uart_addr: usize = switch (builtin.cpu.arch) {
    .riscv64 => 0x1000_0000,
    .aarch64 => 0x0900_0000,
    else => 0x3f8,
};
const uart = dev.UART.initAt(@ptrFromInt(uart_addr));

/// ecall_req_len and ecall_resp_len size the forwarded-ecall queues `testinit`
/// hosts for each child when `flag_ecall` is set.
const ecall_req_len: u32 = 8;
const ecall_resp_len: u32 = 8;
const ecall_pipe_size = ecall.pipeSize(ecall_req_len, ecall_resp_len);
const ecall_pipe_len = pipeLen(ecall_pipe_size);

/// reportStatus prints one scenario environment's exit status in the format
/// the host checks. A child that a parent destroys leaves `envs`, so the boot
/// can no longer report it; the parent prints it here instead.
fn reportStatus(status: u64) void {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "env status = 0x{x}\n", .{status}) catch return;
    uart.write(s);
}

/// EcallService is the parent's side of one child's forwarded ecalls. The
/// child does not know its ecalls are forwarded, so an `ecall` with `a7 == 0`
/// is its EXIT: the parent records the status in the child's `a0` and destroys
/// it. Every other operation is answered with `op + a0`.
const EcallService = struct {
    caps: *svc.kernel.Client,
    io: std.Io,
    child: cap.Identity = 0,
    child_cap: cap.Cap.Token = @splat(0),
    /// done is set once the child's EXIT ecall has been seen, so the parent
    /// stops waiting on it.
    done: bool = false,

    const vtable = ecall.Service.VTable{
        .ecall0 = ecall0,
        .ecall1 = ecall1,
        .ecall2 = ecall2,
        .ecall3 = ecall3,
        .ecall4 = ecall4,
        .ecall5 = ecall5,
        .ecall6 = ecall6,
    };

    fn service(self: *EcallService) ecall.Service {
        return .init(self, &vtable);
    }

    fn ecall0(ctx: ?*anyopaque, io: std.Io, req_id: u64, op: u64) ?ecall.RespBody {
        _ = ctx;
        _ = io;
        _ = req_id;
        return ecall.RespBody.init(&.{op});
    }
    fn ecall1(ctx: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64) ?ecall.RespBody {
        _ = ctx;
        _ = io;
        _ = req_id;
        return ecall.RespBody.init(&.{op +% a0});
    }
    fn ecall2(ctx: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64) ?ecall.RespBody {
        _ = ctx;
        _ = io;
        _ = req_id;
        _ = a1;
        return ecall.RespBody.init(&.{op +% a0});
    }
    fn ecall3(ctx: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64) ?ecall.RespBody {
        _ = ctx;
        _ = io;
        _ = req_id;
        _ = a1;
        _ = a2;
        return ecall.RespBody.init(&.{op +% a0});
    }
    fn ecall4(ctx: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64) ?ecall.RespBody {
        _ = req_id;
        _ = a1;
        _ = a2;
        _ = a3;
        _ = io;
        const self: *EcallService = @ptrCast(@alignCast(ctx.?));
        // The kernel enforces no semantics; `a7 == 0` is the guest's EXIT, so
        // the parent owns termination.
        if (op == 0) {
            self.done = true;
            reportStatus(a0);
            var state: svc.Thread = .{};
            state.setRet(a0);
            self.caps.setState(self.io, self.child_cap, state) catch {};
            _ = self.caps.destroy(self.io, self.child_cap) catch {};
            return null;
        }
        return ecall.RespBody.init(&.{op +% a0});
    }
    fn ecall5(ctx: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) ?ecall.RespBody {
        _ = ctx;
        _ = io;
        _ = req_id;
        _ = a1;
        _ = a2;
        _ = a3;
        _ = a4;
        return ecall.RespBody.init(&.{op +% a0});
    }
    fn ecall6(ctx: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) ?ecall.RespBody {
        _ = io;
        _ = req_id;
        _ = a1;
        _ = a2;
        _ = a3;
        _ = a4;
        _ = a5;
        const self: *EcallService = @ptrCast(@alignCast(ctx.?));
        // The kernel always sends the widest window, so this is the arity a
        // forwarded child's ecalls arrive as. `a7 == 0` is the guest's EXIT, so
        // the parent owns termination.
        if (op == 0) {
            self.done = true;
            reportStatus(a0);
            var state: svc.Thread = .{};
            state.setRet(a0);
            self.caps.setState(self.io, self.child_cap, state) catch {};
            _ = self.caps.destroy(self.io, self.child_cap) catch {};
            return null;
        }
        return ecall.RespBody.init(&.{op +% a0});
    }
};

/// serveRandom keeps one child's entropy pipe moving: it drains any
/// contributions the child offered, fills the take lane while there is room,
/// and then wakes the child so a blocked take sees the new draws. The server
/// was seeded in the setup loop, so `take` never waits here.
fn serveRandom(io: std.Io, server: *random.Server256, pipe: *const dev.Pipe) void {
    const give = pipe.lane(1);
    var e: random.Entropy256 = undefined;
    while (give.peek() != null) {
        _ = give.consume(io, &e) catch break;
        server.give(io, 0, e, 0) catch break;
    }
    const take = pipe.lane(0);
    while (true) {
        const draw = server.take(io, 0) catch break;
        if (!take.tryProduce(&draw)) break;
    }
    take.wake(io);
}

/// mintRun names the pages covering `[at, at + bytes)` in testinit's own
/// space. Reading testinit's page table is the mint; the boot mapped the pages
/// at the addresses it names.
fn mintRun(caps: *svc.kernel.Client, io: std.Io, me: svc.kernel.IdentityCap, at: u64, bytes: u64) !svc.pagetable.PageTable.Run {
    const root = try caps.getRoot(io, me.cap);
    var table = svc.pagetable.PageTable.init(&caps.page_table, io, root, 4);
    return table.mintRun(at, bytes);
}

fn main(init: user.Init) !void {
    const boot_cfg = init.boot orelse user.exit(0xee);
    const caps = init.caps orelse user.exit(0xee);
    // The capability queue is the pipe mount tagged `TAG_SVC_CAP`.
    const cap_mount = launch.findTag(boot_cfg, launch.TAG_SVC_CAP) orelse user.exit(0xef);
    const caps_queue = @as([*]u8, @ptrFromInt(cap_mount.dst))[0..svc.kernel.pipe_size];

    // Map the memory capability the boot granted. The child stacks, service
    // pipes, and heaps are carved from this window.
    const me = caps.whoami(init.io) catch user.exit(0xa1);
    const mem_mount = launch.findSource(boot_cfg, .cap_mem) orelse user.exit(0xef);
    const mem_region = @as([*]const u8, @ptrFromInt(mem_mount.dst))[0 .. @as(usize, mem_mount.len) * page_bytes];
    const ptt_mount = launch.findSource(boot_cfg, .cap_ptt) orelse user.exit(0xef);
    const ptt_region = @as([*]const u8, @ptrFromInt(ptt_mount.dst))[0 .. @as(usize, ptt_mount.len) * page_bytes];
    const mounted = launch.mountMemoryTable(caps, init.io, me.cap, launch.runTokens(mem_region), launch.runTokens(ptt_region), boot_cfg.ptt_pages, mem_va) catch user.exit(0xa1);
    const scratch_len = mounted.end;
    var init_table = mounted.table;
    const scratch_va = mem_va;

    const p: *const scenario_mod.Plan = @ptrFromInt(scenario_va);
    if (p.magic != scenario_mod.magic) user.exit(0xb0);
    const elf_base = scenario_va + scenario_mod.blob_off;
    const eh: *const ElfHeader = @ptrFromInt(elf_base);
    if (eh.e_machine != em_expected) user.exit(0xb1);
    const n: usize = @intCast(p.num_envs);
    if (n == 0 or n > max_envs) user.exit(0xb3);

    var fba = std.heap.FixedBufferAllocator.init(&server_pool);

    const mem_on = p.flags & scenario_mod.Plan.flag_mem != 0;
    const time_on = p.flags & scenario_mod.Plan.flag_time != 0;
    const random_on = p.flags & scenario_mod.Plan.flag_random != 0;
    const console_on = p.flags & scenario_mod.Plan.flag_console != 0;
    const shared_on = p.flags & scenario_mod.Plan.flag_shared != 0;
    const ecall_on = p.flags & scenario_mod.Plan.flag_ecall != 0;

    // Scratch layout: one stack per environment, then the shared page, then one
    // DynMem pipe, one clock pipe, and one entropy pipe per environment, then
    // one forwarded-ecall queue per environment, then one heap per environment.
    const stack_len = p.stack_pages * page_bytes;
    // The bootstrap page-table pools go first, at a block-aligned address, so
    // each child's pools are minted from one block instead of straddling
    // blocks or landing in a leaf-mapped tail token.
    const ptt_pool_pages: u16 = 64;
    const ptt_pool_bytes: u64 = @as(u64, ptt_pool_pages) * page_bytes;
    const ptt_len: u64 = 1 << 21;
    const ptt_at = std.mem.alignForward(u64, scratch_va, ptt_len);
    var at = std.mem.alignForward(u64, ptt_at + n * ptt_len, page_bytes);
    const stack_base = at;
    at = std.mem.alignForward(u64, at + n * stack_len, page_bytes);
    // The shared region is shared by every environment, so it must be a
    // power-of-two page run: the capability that carries it names one.
    const shared_pages: u64 = if (p.shared_pages == 0) 1 else p.shared_pages;
    if (shared_pages & (shared_pages - 1) != 0) user.exit(0xb5);
    const shared_len = shared_pages * page_bytes;
    const shared_phys = at;
    if (shared_on) at += shared_len;
    const mem_pipes_at = std.mem.alignForward(u64, at, page_bytes);
    if (mem_on) at = mem_pipes_at + n * mem_pipe_len;
    const time_pipes_at = std.mem.alignForward(u64, at, page_bytes);
    if (time_on) at = time_pipes_at + n * time_pipe_len;
    const console_pipes_at = std.mem.alignForward(u64, at, page_bytes);
    if (console_on) at = console_pipes_at + n * console_pipe_len;
    const random_pipes_at = std.mem.alignForward(u64, at, page_bytes);
    if (random_on) at = random_pipes_at + n * random_pipe_len;
    const ecall_pipes_at = std.mem.alignForward(u64, at, page_bytes);
    if (ecall_on) at = ecall_pipes_at + n * ecall_pipe_len;
    // One page per environment is the control block the kernel stores the
    // environment's own state in. We mint it and then unmap it, so the kernel
    // is the page's only user.
    const blocks_at = std.mem.alignForward(u64, at, page_bytes);
    at = blocks_at + n * page_bytes;
    const heaps_at = std.mem.alignForward(u64, at, page_bytes);
    const scratch_end = scratch_va + scratch_len;
    if (heaps_at >= scratch_end) user.exit(0xb2);
    // Every environment gets an equal share of the scratch that is left. The
    // boot sizes the scratch, so a large program (a hosted Linux image, say)
    // gets a large heap and a small scenario still gets a usable one.
    const heap_len = std.mem.alignBackward(u64, (scratch_end - heaps_at) / n, page_bytes);
    if (heap_len < page_bytes) user.exit(0xb2);

    // Zero each loadable segment's trailing bytes past `p_filesz` once,
    // before any child exists. The segment pages are shared by every child
    // environment, so doing this inside the per-child setup would wipe an
    // already-scheduled child's `.bss` and heap.
    for (0..eh.e_phnum) |j| {
        const ph: *const ProgramHeader = @ptrFromInt(elf_base + eh.e_phoff + j * eh.e_phentsize);
        if (ph.p_type != pt_load) continue;
        if (ph.p_memsz > ph.p_filesz) {
            const bss_off = ph.p_offset + ph.p_filesz;
            const bss_len = ph.p_memsz - ph.p_filesz;
            const bss_dst: [*]u8 = @ptrFromInt(elf_base + bss_off);
            @memset(bss_dst[0..@intCast(bss_len)], 0);
        }
    }

    var idens: [max_envs]cap.Cap.Token = undefined;
    var services: [max_envs]MemService = undefined;
    var servers: [max_envs]mem.Server = undefined;
    var clocks: [max_envs]time.Server = undefined;
    var clock_services: [max_envs]time.Clock = undefined;
    var randoms: [max_envs]random.Server256 = undefined;
    var random_pipes: [max_envs]dev.Pipe = undefined;
    var consoles: [max_envs]dev.Pipe = undefined;
    var ecall_lanes: [max_envs][2]dev.Pipe.LaneSpec = undefined;
    var ecall_services: [max_envs]EcallService = undefined;
    var ecall_servers: [max_envs]ecall.Server = undefined;

    // Give each core a remaining slice. Core 0 is the one the boot scheduled us
    // on, so `mint_compute` hands back its slice; the rest come from the core
    // capabilities the boot minted. Each `split_compute` peels an equal part
    // off a core's end, leaving us the front, so children keep a later phase
    // and are assigned to cores in turn.
    const slot_bits: u5 = if (n <= 7) 3 else 4;
    const part_shift: u5 = @intCast(8 - @as(u6, slot_bits));
    const part_len: u32 = @as(u32, 1) << part_shift;
    // The compute run holds one capability per core. Core 0 is the one the
    // boot scheduled us on, so `mint_compute` hands back its slice; the rest
    // come from the run.
    const comp_mount = launch.findSource(boot_cfg, .cap_compute);
    const comp_region = if (comp_mount) |m| @as([*]const u8, @ptrFromInt(m.dst))[0 .. @as(usize, m.len) * page_bytes] else &.{};
    const comp_tokens = launch.runTokens(comp_region);
    var ncores: usize = @intCast(comp_tokens.len);
    if (ncores == 0) ncores = 1;
    if (ncores > max_cores) ncores = max_cores;
    var rest: [max_cores]cap.Cap.Token = undefined;
    var rest_len: [max_cores]u32 = undefined;
    for (0..ncores) |c| {
        rest[c] = if (c == 0)
            (caps.getComputeByCore(init.io, me.cap, 0, 0, std.math.maxInt(u32)) catch user.exit(0xa5)).cap
        else
            comp_tokens[c];
        rest_len[c] = cap.ThreadSlice.all().len;
    }
    for (0..n) |i| {
        // A forwarded-ecall queue lives in our own space and the kernel reaches
        // it there; the child never sees it. Build our server side first, then
        // name the queue in the create so the kernel can attach it.
        var config: ?svc.kernel.ECallConfig = null;
        if (ecall_on) {
            const pipe_at = ecall_pipes_at + i * ecall_pipe_len;
            ecall_lanes[i] = ecall.serverLanes(ecall_req_len, ecall_resp_len);
            const pipe = dev.Pipe.init(@as([*]u8, @ptrFromInt(pipe_at))[0..ecall_pipe_size], &ecall_lanes[i]) catch user.exit(0xb4);
            ecall_services[i] = .{ .caps = caps, .io = init.io };
            ecall_servers[i] = ecall.Server.initOn(pipe, ecall_services[i].service());
            config = .{ .addr = pipe_at, .req_queue_len = ecall_req_len, .resp_queue_len = ecall_resp_len };
        }
        const block_at = blocks_at + i * page_bytes;
        const block_run = mintRun(caps, init.io, me, block_at, page_bytes) catch user.exit(0xa2);
        // Drop our own mapping before handing the page to the kernel: a page
        // that still has a userspace reference cannot be claimed as a control
        // block. The token keeps naming the hardware page after the unmount.
        init_table.unmapRange(block_at, page_bytes) catch {};
        const pt_base = ptt_at + i * ptt_len;
        const root_run = mintRun(caps, init.io, me, pt_base, page_bytes) catch user.exit(0xa3);
        const p0_run = mintRun(caps, init.io, me, pt_base + page_bytes, ptt_pool_bytes) catch user.exit(0xa3);
        const p1_run = mintRun(caps, init.io, me, pt_base + page_bytes + ptt_pool_bytes, ptt_pool_bytes) catch user.exit(0xa3);
        const p2_run = mintRun(caps, init.io, me, pt_base + page_bytes + 2 * ptt_pool_bytes, ptt_pool_bytes) catch user.exit(0xa3);
        init_table.unmapRange(pt_base, 1 << 20) catch {};
        const pt_root = caps.page_table.ptnodeCreate(init.io, root_run.tok, 1, 3, root_run.off) catch user.exit(0xa3);
        const pt0 = caps.page_table.ptnodeCreate(init.io, p0_run.tok, ptt_pool_pages, 0, p0_run.off) catch user.exit(0xa3);
        const pt1 = caps.page_table.ptnodeCreate(init.io, p1_run.tok, ptt_pool_pages, 1, p1_run.off) catch user.exit(0xa3);
        const pt2 = caps.page_table.ptnodeCreate(init.io, p2_run.tok, ptt_pool_pages, 2, p2_run.off) catch user.exit(0xa3);
        var child_table = svc.pagetable.PageTable.init(&caps.page_table, init.io, pt_root, 4);
        child_table.setPool(0, pt0, ptt_pool_pages);
        child_table.setPool(1, pt1, ptt_pool_pages);
        child_table.setPool(2, pt2, ptt_pool_pages);
        child_table.ensureRange(@intFromPtr(caps_queue.ptr), svc.kernel.pipe_size) catch user.exit(0xa3);
        if (mem_on) child_table.ensureRange(0x4_0000_0000, heap_len) catch user.exit(0xa3);
        const child = caps.create(init.io, block_run.tok, block_run.off, pt_root, config) catch user.exit(0xa2);
        idens[i] = child.cap;
        if (ecall_on) {
            ecall_services[i].child = child.id;
            ecall_services[i].child_cap = child.cap;
        }
        // Map each loadable segment from the scenario region. `p_offset` and
        // `p_vaddr` are congruent modulo a page, so the page run that holds the
        // segment in the file is the page run that holds it in memory.
        for (0..eh.e_phnum) |j| {
            const ph: *const ProgramHeader = @ptrFromInt(elf_base + eh.e_phoff + j * eh.e_phentsize);
            if (ph.p_type != pt_load) continue;
            // The mapping covers the whole in-memory extent (`p_memsz`), not
            // just the bytes the file holds: a `.bss` tail has no file bytes
            // but still occupies pages. The scenario blob is zero-padded, so
            // the span past `p_filesz` reads as the zeroes the guest expects.
            const first = std.mem.alignBackward(u64, ph.p_offset, page_bytes);
            const last = std.mem.alignForward(u64, ph.p_offset + ph.p_memsz, page_bytes);
            const len = ceilPow2((last - first) / page_bytes) * page_bytes;
            const elf_run = mintRun(caps, init.io, me, elf_base + first, len) catch user.exit(0xa3);
            // Map only the segment's own bytes, not the capability's rounded
            // width: a mount refuses to clobber, and the rounding would cover
            // the next segment's first page.
            child_table.mapLeaves(std.mem.alignBackward(u64, ph.p_vaddr, page_bytes), elf_run.tok, elf_run.off, (last - first) / page_bytes, .{ .read = true, .write = true, .execute = true }) catch user.exit(0xa3);
        }
        // A private stack at the same virtual address in every environment.
        const stack_run = mintRun(caps, init.io, me, stack_base + i * stack_len, stack_len) catch user.exit(0xa3);
        child_table.mapLeaves(p.stack_top - stack_len, stack_run.tok, stack_run.off, stack_len / page_bytes, .{ .read = true, .write = true, .execute = true }) catch user.exit(0xa3);
        if (shared_on) {
            const shared_run = mintRun(caps, init.io, me, shared_phys, shared_len) catch user.exit(0xa3);
            child_table.mapLeaves(p.shared_addr, shared_run.tok, shared_run.off, shared_len / page_bytes, .{ .read = true, .write = true, .execute = true }) catch user.exit(0xa3);
        }
        // The DynMem pipe is one buffer both ends write: mapped into the child
        // at the fixed address, and driven from here at its scratch address.
        if (mem_on) {
            const pipe_at = mem_pipes_at + i * mem_pipe_len;
            const pipe_run = mintRun(caps, init.io, me, pipe_at, mem_pipe_len) catch user.exit(0xa3);
            child_table.mapLeaves(mem_pipe_va, pipe_run.tok, pipe_run.off, mem_pipe_len / page_bytes, .{ .read = true, .write = true, .execute = true }) catch user.exit(0xa3);
            const buf = @as([*]u8, @ptrFromInt(pipe_at))[0..mem_pipe_size];
            services[i] = .{
                .caps = caps,
                .io = init.io,
                .child = child.id,
                .table = &init_table,
                .next = heaps_at + i * heap_len,
                .limit = heaps_at + (i + 1) * heap_len,
            };
            servers[i] = mem.Server.init(fba.allocator(), services[i].service(), buf) catch user.exit(0xa7);
        }

        // The clock pipe is the same shape: mapped into the child at the
        // address the scenario uses, driven here at its scratch address.
        if (time_on) {
            const pipe_at = time_pipes_at + i * time_pipe_len;
            const pipe_run = mintRun(caps, init.io, me, pipe_at, time_pipe_len) catch user.exit(0xa3);
            child_table.mapLeaves(p.time_pipe, pipe_run.tok, pipe_run.off, time_pipe_len / page_bytes, .{ .read = true, .write = true, .execute = true }) catch user.exit(0xa3);
            clock_services[i] = time.Clock.init(0);
            clocks[i] = time.Server.init(@as([*]u8, @ptrFromInt(pipe_at))[0..time_pipe_size], clock_services[i].service()) catch user.exit(0xa7);
        }

        // The console is a one-way byte lane; the UART is the sink, and only
        // this process writes it.
        if (console_on) {
            const pipe_at = console_pipes_at + i * console_pipe_len;
            const pipe_run = mintRun(caps, init.io, me, pipe_at, console_pipe_len) catch user.exit(0xa3);
            child_table.mapLeaves(p.console_pipe, pipe_run.tok, pipe_run.off, console_pipe_len / page_bytes, .{ .read = true, .write = true, .execute = true }) catch user.exit(0xa3);
            consoles[i] = dev.Pipe.init(@as([*]u8, @ptrFromInt(pipe_at))[0..console_pipe_size], &bytestream.source_lanes) catch user.exit(0xa7);
        }

        // The entropy pipe is two lanes: the child takes draws and, in
        // principle, gives contributions. The pool is seeded from the boot
        // handoff, which is not the kernel's capability secret. The pool credits
        // at most 255 bits per source, so one handoff cannot seed it alone: a
        // real machine has several entropy sources, and here the handoff is
        // credited from a few identities to stand in for them.
        if (random_on) {
            const pipe_at = random_pipes_at + i * random_pipe_len;
            const pipe_run = mintRun(caps, init.io, me, pipe_at, random_pipe_len) catch user.exit(0xa3);
            child_table.mapLeaves(p.random_pipe, pipe_run.tok, pipe_run.off, random_pipe_len / page_bytes, .{ .read = true, .write = true, .execute = true }) catch user.exit(0xa3);
            random_pipes[i] = dev.Pipe.init(@as([*]u8, @ptrFromInt(pipe_at))[0..random_pipe_size], &random.server_lanes) catch user.exit(0xa7);
            randoms[i] = .{};
            for (0..4) |k| {
                randoms[i].give(init.io, @intCast(k), boot_cfg.entropy, random.Server256.seeded_bits) catch user.exit(0xa8);
            }
        }

        // The child's environment is a `Config` at the top of its stack: the
        // parent names every address the child may use and points the last
        // register at it. The child names nothing of its own.
        const cfg_span = 256;
        const cfg_va = p.stack_top - cfg_span;
        const cfg: *user.Config = @ptrFromInt(stack_base + (i + 1) * stack_len - cfg_span);
        cfg.* = .{
            .caps_queue = caps_queue,
            .mem_queue = if (mem_on) @as([*]const u8, @ptrFromInt(mem_pipe_va))[0..mem.Client.pipe_config.size()] else null,
            .time_queue = if (time_on) @as([*]const u8, @ptrFromInt(p.time_pipe))[0..time.Client.pipe_config.size()] else null,
            .random_queue = if (random_on) @as([*]const u8, @ptrFromInt(p.random_pipe))[0..random_pipe_size] else null,
            .console_queue = if (console_on) @as([*]const u8, @ptrFromInt(p.console_pipe))[0..bytestream.pipe_config.size()] else null,
        };

        var state: svc.Thread = .{};
        svc.mach.setEntry(&state, eh.e_entry, cfg_va, cfg_va, p.roles[i], 0);
        caps.setState(init.io, child.cap, state) catch user.exit(0xa4);
        const c = i % ncores;
        const parts = caps.split_compute(init.io, rest[c], rest_len[c] - part_len) catch user.exit(0xa5);
        caps.schedSet(init.io, parts[1], child.cap) catch user.exit(0xa6);
        rest[c] = parts[0];
        rest_len[c] -= part_len;
    }
    // Run the scripted host writes once, before waiting. A word written before
    // a fiber parks still reads as changed when it does, so the wake is not
    // lost.
    if (shared_on) for (0..p.num_actions) |k| {
        const action = p.actions[k];
        if (action.kind != scenario_mod.action_write) continue;
        const cell: *volatile u32 = @ptrFromInt(shared_phys + action.offset);
        cell.* = @intCast(action.value);
        user.notify(shared_phys + action.offset, std.math.maxInt(u32));
    };

    // Start a `waitFor` for every child, so a halt arrives as a reply rather
    // than a poll. The watches below are the reply lane's head and each DynMem
    // request lane's head: the kernel wakes this env when any of them changes,
    // and it then serves the pipe or claims the terminal reply.
    const wait_mask = p.wait_mask;
    var wait_ids: [max_envs]u64 = undefined;
    var remaining: usize = 0;
    for (0..n) |i| {
        if (wait_mask & (@as(u32, 1) << @intCast(i)) == 0) continue;
        wait_ids[i] = caps.submitWaitFor(init.io, idens[i]) catch user.exit(0xa9);
        remaining += 1;
    }

    // A forwarded-ecall child is not awaited: its EXIT is an ecall the parent
    // answers by destroying it, so it leaves through `ecall_remaining`.
    var ecall_remaining: usize = if (ecall_on) n else 0;

    var done: [max_envs]bool = @splat(false);
    while (remaining > 0 or ecall_remaining > 0) {
        // Capture wait beliefs BEFORE checking or servicing pending work. If a
        // request or reply arrives while the watches are being prepared, the
        // checks below see it and loop; if it arrives after they run, the
        // cursor differs from the belief and the kernel wakes the await.
        // The reply lane plus up to five service lanes per environment.
        var watches: [1 + 5 * max_envs]user.WatchAny = undefined;
        var kinds: [1 + 5 * max_envs]u8 = undefined;
        var owners: [1 + 5 * max_envs]u8 = undefined;
        var count: usize = 0;
        watches[count] = user.Watch64.init(@ptrFromInt(@intFromPtr(caps.replyWake())), caps.replyWake().*).any();
        kinds[count] = 0;
        owners[count] = 0;
        count += 1;
        if (mem_on) for (0..n) |i| {
            if (done[i]) continue;
            if (count == watches.len) user.exit(0xbf);
            const head = servers[i].pipe.lane(0).head;
            watches[count] = user.Watch64.init(@ptrFromInt(@intFromPtr(head)), head.*).any();
            kinds[count] = 1;
            owners[count] = @intCast(i);
            count += 1;
        };
        if (time_on) for (0..n) |i| {
            if (done[i]) continue;
            if (count == watches.len) user.exit(0xbf);
            const head = clocks[i].pipe.lane(0).head;
            watches[count] = user.Watch64.init(@ptrFromInt(@intFromPtr(head)), head.*).any();
            kinds[count] = 2;
            owners[count] = @intCast(i);
            count += 1;
        };
        if (console_on) for (0..n) |i| {
            if (done[i]) continue;
            if (count == watches.len) user.exit(0xbf);
            const head = consoles[i].lane(0).head;
            watches[count] = user.Watch64.init(@ptrFromInt(@intFromPtr(head)), head.*).any();
            kinds[count] = 3;
            owners[count] = @intCast(i);
            count += 1;
        };
        if (random_on) for (0..n) |i| {
            if (done[i]) continue;
            if (count == watches.len) user.exit(0xbf);
            // The take lane is a producer lane here, so room appears when the
            // child consumes and advances the tail.
            const tail = random_pipes[i].lane(0).tail;
            watches[count] = user.Watch64.init(@ptrFromInt(@intFromPtr(tail)), tail.*).any();
            kinds[count] = 5;
            owners[count] = @intCast(i);
            count += 1;
        };
        if (ecall_on) for (0..n) |i| {
            if (ecall_services[i].done) continue;
            if (count == watches.len) user.exit(0xbf);
            const head = ecall_servers[i].pipe.lane(0).head;
            watches[count] = user.Watch64.init(@ptrFromInt(@intFromPtr(head)), head.*).any();
            kinds[count] = 4;
            owners[count] = @intCast(i);
            count += 1;
        };

        // Drain anything already available before parking, now that the
        // beliefs are captured. If work was done, rebuild the beliefs before
        // awaiting so a concurrent arrival cannot hide behind a fresh belief.
        var progressed = false;
        for (0..n) |i| {
            if (wait_mask & (@as(u32, 1) << @intCast(i)) == 0) continue;
            if (!done[i] and caps.tryWaitFor(wait_ids[i]) != null) {
                done[i] = true;
                remaining -= 1;
                progressed = true;
            }
        }
        if (remaining == 0 and ecall_remaining == 0) break;
        if (mem_on) for (0..n) |i| {
            if (done[i]) continue;
            while (servers[i].pipe.lane(0).peek() != null) {
                progressed = true;
                servers[i].serveOne(init.io) catch break;
            }
        };
        if (time_on) for (0..n) |i| {
            if (done[i]) continue;
            if (clocks[i].pipe.lane(0).peek() != null) {
                progressed = true;
                clocks[i].serveOne(init.io) catch {};
            }
            if (clocks[i].earliest()) |deadline| clocks[i].advance(init.io, deadline) catch {};
        };
        if (console_on) for (0..n) |i| {
            var buf: [bytestream.max_chunk]u8 = undefined;
            while (consoles[i].lane(0).peek() != null) {
                const len = consoles[i].lane(0).consume(init.io, &buf) catch break;
                uart.write(buf[0..len]);
                progressed = true;
            }
        };
        if (random_on) for (0..n) |i| {
            if (done[i]) continue;
            serveRandom(init.io, &randoms[i], &random_pipes[i]);
        };
        if (ecall_on) for (0..n) |i| {
            if (ecall_services[i].done) continue;
            while (ecall_servers[i].serveReady(init.io) catch false) progressed = true;
            if (ecall_services[i].done) ecall_remaining -= 1;
        };
        if (progressed) continue;

        const changed = user.await(watches[0..count]);
        if (changed == 0) continue;
        const i = owners[changed];
        switch (kinds[changed]) {
            1 => if (servers[i].pipe.lane(0).peek() != null) servers[i].serveOne(init.io) catch {},
            2 => {
                if (clocks[i].pipe.lane(0).peek() != null) clocks[i].serveOne(init.io) catch {};
                if (clocks[i].earliest()) |deadline| clocks[i].advance(init.io, deadline) catch {};
            },
            3 => {
                var buf: [bytestream.max_chunk]u8 = undefined;
                while (consoles[i].lane(0).peek() != null) {
                    const len = consoles[i].lane(0).consume(init.io, &buf) catch break;
                    uart.write(buf[0..len]);
                }
            },
            5 => serveRandom(init.io, &randoms[i], &random_pipes[i]),
            4 => {
                if (!ecall_services[i].done) {
                    while (ecall_servers[i].serveReady(init.io) catch false) {}
                    if (ecall_services[i].done) ecall_remaining -= 1;
                }
            },
            else => {},
        }
    }

    // The children wrote their console output before they halted, so drain the
    // rings once more before exiting; nothing may be left behind.
    if (console_on) for (0..n) |i| {
        var buf: [bytestream.max_chunk]u8 = undefined;
        while (consoles[i].lane(0).peek() != null) {
            const len = consoles[i].lane(0).consume(init.io, &buf) catch break;
            uart.write(buf[0..len]);
        }
    };
    user.exit(0);
}

/// ceilPow2 rounds `v` up to the next power of two, at least one.
fn ceilPow2(v: u64) u64 {
    var p: u64 = 1;
    while (p < v) p <<= 1;
    return p;
}

comptime {
    user.entrypointBoot(&main);
}
