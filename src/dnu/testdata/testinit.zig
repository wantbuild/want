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
const svc = @import("svc");
const cap = svc.cap;
const mem = svc.mem;
const time = svc.time;
const bytestream = svc.bytestream;
const dev = user.dev;
const user = @import("user");
const shared = @import("test_shared.zig");
const plan_mod = @import("plan");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// page_bytes is the page size the scenario segments are rounded to.
const page_bytes: u64 = 4096;
/// slot_bits is the schedule width `testinit` and its children share. The boot
/// gives `testinit` slot 0, so it schedules child `i` at slot `i + 1`: eight
/// slots, seven children.
const slot_bits: u5 = 3;
/// max_envs bounds the environments one scenario may run.
const max_envs: usize = 7;
/// dst is where the boot's page is mounted in this program's space.
const dst: cap.MemPrefix = .{ .start = 0x4_0000_0000, .log_size = 12 };
/// mem_pipe_va is where a scenario's DynMem pipe is mapped in each child. It is
/// the address `test_shared.mem_pipe` names.
const mem_pipe_va: u64 = 0x1_0000_4000;
/// heap_pages is how much scratch each environment's DynMem pool can hand out.
const heap_pages: u64 = 32;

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

/// MemService is the DynMem `Service` `testinit` hosts. It owns no staging
/// space: the pages it hands out are the scratch pages `testinit` already
/// mapped, so it mints over their addresses directly. The capability it mints
/// is sealed for `testinit`, so it reseals it for the client with `transfer`:
/// the client's own capability server is the one that must open it.
const MemService = struct {
    caps: *cap.Client,
    io: std.Io,
    /// child is the identity the minted capabilities are resealed for.
    child: cap.Identity,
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
        const bytes = std.math.mul(u64, pages, page_bytes) catch return error.OutOfMemory;
        const at = self.next;
        if (at + bytes > self.limit) return error.OutOfMemory;
        self.next = at + bytes;
        // The client sees memory it never wrote before, so clear it.
        @memset(@as([*]u8, @ptrFromInt(at))[0..@intCast(bytes)], 0);
        const mine = try self.caps.mint_space(self.io, at, bytes);
        return self.caps.transfer(self.io, mine, self.child);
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
const console_pipe_len = pipeLen(bytestream.pipe_config.size());
/// The exact sizes the pipe views need; the scratch mapping is rounded up to a
/// power-of-two run for the capability, but `dev.Pipe.init` wants the footprint.
const mem_pipe_size = mem.Client.pipe_config.size();
const time_pipe_size = time.Client.pipe_config.size();
const console_pipe_size = bytestream.pipe_config.size();
/// uart is the real serial device the boot mapped in. Only the console server
/// writes it; the kernel is not told about it.
const uart = dev.UART.initAt(@ptrFromInt(0x1000_0000));

fn main(init: user.Init) !void {
    const tokens = @as([*]const cap.Cap.Token, @ptrFromInt(init.regs[10]))[0..@intCast(init.regs[11])];
    const caps = init.caps orelse user.exit(0xee);

    // Take the page the boot granted, then use the scenario region the boot
    // mapped for the program image.
    _ = caps.mount(init.io, tokens[0], dst, tokens[1]) catch user.exit(0xa1);

    const scenario_va: u64 = init.regs[12];
    const scratch_va: u64 = init.regs[13];
    const scratch_len: u64 = init.regs[14];
    const p: *const plan_mod.Plan = @ptrFromInt(scenario_va);
    if (p.magic != plan_mod.magic) user.exit(0xb0);
    const elf_base = scenario_va + plan_mod.blob_off;
    const eh: *const ElfHeader = @ptrFromInt(elf_base);
    if (eh.e_machine != em_riscv) user.exit(0xb1);
    const n: usize = @intCast(p.num_envs);
    if (n == 0 or n > max_envs) user.exit(0xb3);

    var fba = std.heap.FixedBufferAllocator.init(&server_pool);

    const mem_on = p.flags & plan_mod.Plan.flag_mem != 0;
    const time_on = p.flags & plan_mod.Plan.flag_time != 0;
    const console_on = p.flags & plan_mod.Plan.flag_console != 0;
    const shared_on = p.flags & plan_mod.Plan.flag_shared != 0;

    // Scratch layout: one stack per environment, then the shared page, then one
    // DynMem pipe and one clock pipe per environment, then one heap per
    // environment.
    const stack_len = p.stack_pages * page_bytes;
    var at = std.mem.alignForward(u64, scratch_va + n * stack_len, page_bytes);
    const shared_phys = at;
    if (shared_on) at += page_bytes;
    const mem_pipes_at = std.mem.alignForward(u64, at, page_bytes);
    if (mem_on) at = mem_pipes_at + n * mem_pipe_len;
    const time_pipes_at = std.mem.alignForward(u64, at, page_bytes);
    if (time_on) at = time_pipes_at + n * time_pipe_len;
    const console_pipes_at = std.mem.alignForward(u64, at, page_bytes);
    if (console_on) at = console_pipes_at + n * console_pipe_len;
    const heaps_at = std.mem.alignForward(u64, at, page_bytes);
    const heap_len = heap_pages * page_bytes;
    if (heaps_at + n * heap_len > scratch_va + scratch_len) user.exit(0xb2);

    var idens: [max_envs]cap.Cap.Token = undefined;
    var services: [max_envs]MemService = undefined;
    var servers: [max_envs]mem.Server = undefined;
    var clocks: [max_envs]time.Server = undefined;
    var clock_services: [max_envs]time.Clock = undefined;
    var consoles: [max_envs]dev.Pipe = undefined;

    // Carve each child's share out of our own slice. The boot scheduled us
    // over the whole round; `mint_compute` hands back a capability for that
    // slice, and each `split_compute` peels an equal part off its end, leaving
    // us the front. Children therefore keep a later phase than we do, which is
    // the order the round-robin visits.
    const part_shift: u5 = @intCast(32 - @as(u6, slot_bits));
    const part_len: u32 = @as(u32, 1) << part_shift;
    var rest = caps.mint_compute(init.io) catch user.exit(0xa5);
    var rest_len: u32 = std.math.maxInt(u32);
    for (0..n) |i| {
        const child = caps.create(init.io) catch user.exit(0xa2);
        idens[i] = child.cap;

        // Map each loadable segment from the scenario region. `p_offset` and
        // `p_vaddr` are congruent modulo a page, so the page run that holds the
        // segment in the file is the page run that holds it in memory.
        for (0..eh.e_phnum) |j| {
            const ph: *const ProgramHeader = @ptrFromInt(elf_base + eh.e_phoff + j * eh.e_phentsize);
            if (ph.p_type != pt_load) continue;
            const first = std.mem.alignBackward(u64, ph.p_offset, page_bytes);
            const last = std.mem.alignForward(u64, ph.p_offset + ph.p_filesz, page_bytes);
            const len = ceilPow2((last - first) / page_bytes) * page_bytes;
            const tok = caps.mint_space(init.io, elf_base + first, len) catch user.exit(0xa3);
            _ = caps.mount(init.io, child.cap, .{
                .start = @intCast(std.mem.alignBackward(u64, ph.p_vaddr, page_bytes)),
                .log_size = @intCast(std.math.log2_int(u64, len)),
            }, tok) catch user.exit(0xa3);
        }

        // A private stack at the same virtual address in every environment.
        const stack_tok = caps.mint_space(init.io, scratch_va + i * stack_len, stack_len) catch user.exit(0xa3);
        _ = caps.mount(init.io, child.cap, .{
            .start = @intCast(p.stack_top - stack_len),
            .log_size = @intCast(std.math.log2_int(u64, stack_len)),
        }, stack_tok) catch user.exit(0xa3);

        if (shared_on) {
            const shared_tok = caps.mint_space(init.io, shared_phys, page_bytes) catch user.exit(0xa3);
            _ = caps.mount(init.io, child.cap, .{ .start = @intCast(p.shared_addr), .log_size = 12 }, shared_tok) catch user.exit(0xa3);
        }

        // The DynMem pipe is one buffer both ends write: mapped into the child
        // at the fixed address, and driven from here at its scratch address.
        if (mem_on) {
            const pipe_at = mem_pipes_at + i * mem_pipe_len;
            const pipe_tok = caps.mint_space(init.io, pipe_at, mem_pipe_len) catch user.exit(0xa3);
            _ = caps.mount(init.io, child.cap, .{ .start = @intCast(mem_pipe_va), .log_size = 0 }, pipe_tok) catch user.exit(0xa3);
            const buf = @as([*]u8, @ptrFromInt(pipe_at))[0..mem_pipe_size];
            services[i] = .{
                .caps = caps,
                .io = init.io,
                .child = child.id,
                .next = heaps_at + i * heap_len,
                .limit = heaps_at + (i + 1) * heap_len,
            };
            servers[i] = mem.Server.init(fba.allocator(), services[i].service(), buf) catch user.exit(0xa7);
        }

        // The clock pipe is the same shape: mapped into the child at the
        // address the scenario uses, driven here at its scratch address.
        if (time_on) {
            const pipe_at = time_pipes_at + i * time_pipe_len;
            const pipe_tok = caps.mint_space(init.io, pipe_at, time_pipe_len) catch user.exit(0xa3);
            _ = caps.mount(init.io, child.cap, .{ .start = @intCast(p.time_pipe), .log_size = 0 }, pipe_tok) catch user.exit(0xa3);
            clock_services[i] = time.Clock.init(0);
            clocks[i] = time.Server.init(@as([*]u8, @ptrFromInt(pipe_at))[0..time_pipe_size], clock_services[i].service()) catch user.exit(0xa7);
        }

        // The console is a one-way byte lane; the UART is the sink, and only
        // this process writes it.
        if (console_on) {
            const pipe_at = console_pipes_at + i * console_pipe_len;
            const pipe_tok = caps.mint_space(init.io, pipe_at, console_pipe_len) catch user.exit(0xa3);
            _ = caps.mount(init.io, child.cap, .{ .start = @intCast(p.console_pipe), .log_size = 0 }, pipe_tok) catch user.exit(0xa3);
            consoles[i] = dev.Pipe.init(@as([*]u8, @ptrFromInt(pipe_at))[0..console_pipe_size], &bytestream.source_lanes) catch user.exit(0xa7);
        }

        var state: svc.Thread = .{};
        state.pc = eh.e_entry;
        state.regs[2] = p.stack_top;
        state.regs[10] = p.roles[i];
        caps.setState(init.io, child.cap, state) catch user.exit(0xa4);

        const parts = caps.split_compute(init.io, rest, rest_len - part_len) catch user.exit(0xa5);
        caps.schedSet(init.io, parts[1], child.cap) catch user.exit(0xa6);
        rest = parts[0];
        rest_len -= part_len;
    }

    // Run the scripted host writes once, before waiting. A word written before
    // a fiber parks still reads as changed when it does, so the wake is not
    // lost.
    if (shared_on) for (0..p.num_actions) |k| {
        const action = p.actions[k];
        if (action.kind != plan_mod.action_write) continue;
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

    var done: [max_envs]bool = @splat(false);
    while (remaining > 0) {
        // Drain anything already available before parking, so the beliefs are
        // fresh and no reply is missed between the check and the wait.
        for (0..n) |i| {
            if (wait_mask & (@as(u32, 1) << @intCast(i)) == 0) continue;
            if (!done[i] and caps.tryWaitFor(wait_ids[i]) != null) {
                done[i] = true;
                remaining -= 1;
            }
        }
        if (remaining == 0) break;
        if (mem_on) for (0..n) |i| {
            if (done[i]) continue;
            while (servers[i].pipe.lane(0).peek() != null) servers[i].serveOne(init.io) catch break;
        };
        if (time_on) for (0..n) |i| {
            if (done[i]) continue;
            if (clocks[i].pipe.lane(0).peek() != null) clocks[i].serveOne(init.io) catch {};
            if (clocks[i].earliest()) |deadline| clocks[i].advance(init.io, deadline) catch {};
        };

        // Watch the reply lane and every pending service lane. `kinds` records
        // which service each watch belongs to, so the changed index routes back
        // to the pipe that has work.
        var watches: [8]user.WatchAny = undefined;
        var kinds: [8]u8 = undefined;
        var owners: [8]u8 = undefined;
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
    user.entrypoint(&main, .{
        .caps_queue = @as([*]const u8, @ptrFromInt(shared.cap_pipe))[0..cap.Client.pipe_config.size()],
    });
}
