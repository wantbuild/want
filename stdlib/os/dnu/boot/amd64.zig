//! amd64 is the x86-64 entry point for the kernel's capability bootstrap. It
//! is the amd64 twin of `riscv64.zig`: the boot assembly (`amd64_entry.S`) has
//! already set up long mode and paging and jumped to the high half, and
//! `bootMain` finishes the machine setup and starts the first environment.
//!
//! Everything that is policy -- the futex parking, the capability handler, the
//! driver -- lives in `stdlib/os/dnu/kernel/`. This file is only the board: the UART,
//! the allocator, the hart, and the ELF the host placed in RAM.

const std = @import("std");
const dev = @import("dnu/dev");
const mach = @import("dnu/mach");
const kernel_mod = @import("dnu/kernel");

/// amd64_boot_pml4 is the boot's static top-level table, defined in
/// `amd64_entry.S`. The machine runtime installs it as the kernel root.
extern var amd64_boot_pml4: mach.amd64.Table;

const boot_mod = @import("dnu/boot");
const launch = @import("launch.zig").launch;
const launch_mod = @import("dnu/launch");
const Config = launch_mod.Config;

/// com1 is the QEMU `pc` machine's first serial port.
const com1: u16 = 0x3f8;

/// plan_addr is where the host places the `launch_mod` image descriptor with
/// QEMU's `-device loader`; the boot reads it there.
const plan_addr: u64 = 0x0200_0000;
/// arena_start is the first byte of RAM the boot hands the first process. It
/// sits above the kernel image, the descriptor page, and the gap the host
/// uses for the scenario region and per-mount virtio-fs device regions. The
/// 84 MiB point fits the maximum mount set below the arena and still leaves
/// room for the task image and stack in a 128 MiB guest.
const arena_start: u64 = 0x0540_0000;

/// arena_bytes is the arena size; it must match `boot.default_scratch`.
const arena_bytes: u64 = 64 << 20;

/// pool backs the kernel's allocator, including its page tables, the pipe, and
/// the userspace pages.
var pool: [32 << 20]u8 align(4096) = undefined;

/// fba_state backs the kernel's allocator. A `FixedBufferAllocator` is not
/// thread-safe, so `locked_alloc` serializes every core's allocation; both are
/// global so their addresses stay stable for the kernel's lifetime.
var fba_state: std.heap.FixedBufferAllocator = undefined;
var locked_alloc: kernel_mod.LockedAllocator = undefined;

/// max_cores bounds the harts this boot starts, matching the machine's
/// per-hart tables.
const max_cores: u32 = mach.amd64.max_harts;
/// stack_bytes is each hart's kernel stack.
const stack_bytes: usize = 64 * 1024;

/// harts is the per-hart machine state, indexed by core id (== APIC id).
var harts: [max_cores]mach.amd64.Hart = @splat(.{});

/// ap_stacks is one kernel stack per hart. The AP trampoline picks its own by
/// APIC id before calling `apMain`.
export var ap_stacks: [max_cores][stack_bytes]u8 align(16) = undefined;

/// boot_ready is set once hart 0 has initialized the kernel and installed its
/// own trap vector, so an AP knows the shared kernel is usable.
var boot_ready: std.atomic.Value(bool) = .init(false);

/// ap_count records the APs that arrived in `apMain`, so hart 0 can size the
/// kernel to the machine: the trampoline's broadcast starts every AP QEMU
/// made, and absent ones never check in.
var ap_count: std.atomic.Value(u32) = .init(0);

/// settle_cycles bounds the wait for the APs to check in.
const settle_cycles: usize = 1 << 20;

/// core_wake is set by `wakeCore` for a core with nothing to do. `idle` polls
/// it instead of `hlt`: no interrupt wakes a halted core yet.
var core_wake: [max_cores]std.atomic.Value(bool) = @splat(.init(false));

/// ap_trampoline_start and ap_trampoline_end bracket the AP bring-up blob in
/// `amd64_entry.S`; `copyTrampoline` moves it to physical 0x8000.
extern var ap_trampoline_start: u8;
extern var ap_trampoline_end: u8;

/// kernel is the one kernel this boot runs.
var kernel: kernel_mod.Kernel = undefined;

/// result_phys, when nonzero, is the guest physical page the boot writes the
/// final thread frame to instead of the serial sink.
var result_phys: u64 = 0;

/// line_phys and line_slots name the shared line counter page the boot exposes
/// to the kernel for external device regions. line_last tracks the last value
/// polled on each incoming line slot.
const max_device_lines: u32 = 64;
var line_phys: u64 = 0;
var line_slots: u32 = 0;
var line_last: [max_device_lines]u64 = @splat(0);

fn lineWord(line: u32) ?*u64 {
    if (line_phys == 0 or line >= line_slots or line >= max_device_lines) return null;
    const va = mach.amd64.kernelPtrFromPhys(line_phys + @as(u64, line) * @sizeOf(u64));
    return @ptrFromInt(va);
}

fn lineNotify(ctx: ?*anyopaque, line: u32) void {
    _ = ctx;
    if (lineWord(line)) |p| _ = @atomicRmw(u64, p, .Add, 1, .release);
    // Trap to the host KVM run loop with the outgoing line id. The host turns
    // this into an eventfd/pipe wake for the device server.
    asm volatile ("outl %[v], %[p]"
        :
        : [v] "{eax}" (line),
          [p] "{dx}" (boot_mod.line_notify_port),
        : .{ .memory = true });
}

fn lineWait() void {
    // Block in the host KVM run loop until the host asserts an incoming line.
    // The kernel polls the shared line page when this returns.
    asm volatile ("outl %[v], %[p]"
        :
        : [v] "{eax}" (@as(u32, 0)),
          [p] "{dx}" (boot_mod.line_wait_port),
        : .{ .memory = true });
}

fn linePoll(ctx: ?*anyopaque, line: u32) bool {
    _ = ctx;
    const p = lineWord(line) orelse return false;
    const cur = @atomicLoad(u64, p, .acquire);
    if (cur == line_last[line]) return false;
    line_last[line] = cur;
    return true;
}

var device_regions: [boot_mod.max_device_regions]kernel_mod.DeviceRegion = undefined;

/// resultSink copies the final thread frame into the shared result page. It
/// runs after mach install, so the physical page is reachable through the
/// kernel's direct map.
fn resultSink(bytes: []const u8) void {
    if (result_phys == 0) {
        serialWrite(bytes);
        return;
    }
    const va = mach.amd64.kernelPtrFromPhys(result_phys);
    const dst: [*]u8 = @ptrFromInt(va);
    @memcpy(dst[0..bytes.len], bytes);
}

fn outb(port: u16, value: u8) void {
    asm volatile ("outb %[v], %[p]"
        :
        : [v] "{al}" (value),
          [p] "{dx}" (port),
        : .{ .memory = true });
}

fn serialPutc(c: u8) void {
    outb(com1, c);
}

fn serialWrite(bytes: []const u8) void {
    // Send in chunks with one string I/O exit per chunk instead of one exit per
    // byte. KVM's exit I/O data area is one page, so 256-byte chunks stay well
    // inside it and still cut the result frame from hundreds of exits to two.
    var off: usize = 0;
    while (off < bytes.len) {
        const chunk = bytes[off..];
        const n: u32 = @intCast(@min(chunk.len, 256));
        asm volatile (
            \\ cld
            \\ movq %[src], %%rsi
            \\ movl %[count], %%ecx
            \\ movw %[port], %%dx
            \\ rep outsb
            :
            : [src] "r" (chunk.ptr),
              [count] "r" (n),
              [port] "r" (com1),
            : .{ .rsi = true, .rcx = true, .rdx = true, .memory = true });
        off += n;
    }
}

/// randomFill fills `buf` with a deterministic pattern. It is the kernel's
/// randomness for the capability secret; a real board would seed from rdrand,
/// but the test only needs a source the kernel accepts.
var entropy_seed: u64 = 0;
var random_calls: u64 = 0;

fn mixSeed(input: u64) u64 {
    var z = input;
    z = (z ^ (z >> 30)) *% 0xbf58_476d_1ce4_e5b9;
    z = (z ^ (z >> 27)) *% 0x94d0_49bb_1331_11eb;
    return z ^ (z >> 31);
}

fn fillPseudo(buf: []u8, seed: u64) void {
    var x = seed;
    for (buf) |*b| {
        x = mixSeed(x +% 0x9e37_79b9_7f4a_7c15);
        b.* = @truncate(x);
    }
}

fn randomFill(buf: []u8) error{NoEntropy}!void {
    if (entropy_seed != 0) {
        random_calls +%= 1;
        fillPseudo(buf, entropy_seed ^ (random_calls *% 0x9e37_79b9_7f4a_7c15));
        return;
    }
    var x: u64 = 0x9e37_79b9_7f4a_7c15;
    for (buf) |*b| {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        b.* = @truncate(x);
    }
}

fn sleep(cycles: u64) void {
    var i: u64 = 0;
    while (i < cycles) : (i += 1) std.atomic.spinLoopHint();
}

/// idle parks a core with nothing to do until another core wakes it. MONITOR/
/// MWAIT sleeps on the core's wake flag until another core writes it.
fn idle(core_id: u32) void {
    // When external device regions exist, poll their incoming lines instead of
    // sleeping on MWAIT: a host write to shared memory cannot wake MWAIT yet.
    if (kernel.hasDeviceRegions()) {
        while (true) {
            if (core_wake[core_id].swap(false, .acquire)) return;
            if (kernel.pollDeviceLines()) return;
            lineWait();
        }
    }
    while (!core_wake[core_id].swap(false, .acquire)) {
        const addr: u64 = @intFromPtr(&core_wake[core_id]);
        asm volatile ("monitor"
            :
            : [p] "{rax}" (addr),
              [hints] "{rcx}" (@as(u64, 0)),
              [ext] "{rdx}" (@as(u64, 0)),
            : .{ .memory = true });
        // Close the gap between the flag swap and MONITOR: a wake set before
        // the address was monitored would otherwise sleep forever.
        if (core_wake[core_id].load(.acquire)) continue;
        asm volatile ("mwait"
            :
            : [hints] "{rax}" (@as(u64, 0)),
              [ext] "{rcx}" (@as(u64, 0)),
            : .{ .memory = true });
        _ = kernel.pollInterrupts(core_id);
    }
}

/// wakeCore posts a wake for `core_id`, so its idle loop rechecks for work.
fn wakeCore(core_id: u32) void {
    if (core_id < max_cores) core_wake[core_id].store(true, .release);
}

/// lapic_base is the local APIC's MMIO page, mapped uncached by the boot.
const lapic_base: usize = 0xFEE0_0000;

fn lapicWrite(off: usize, value: u32) void {
    const p: *volatile u32 = @ptrFromInt(lapic_base + off);
    p.* = value;
}

/// lapicWait spins until the ICR's delivery-status bit clears.
fn lapicWait() void {
    const icr: *volatile u32 = @ptrFromInt(lapic_base + 0x300);
    var spins: usize = 0;
    while (icr.* & (1 << 12) != 0 and spins < 1_000_000) : (spins += 1) {
        asm volatile ("pause");
    }
}

/// sendIpi broadcasts an IPI to every AP but this hart; `bits` carries the
/// level/trigger flags. Destination shorthand 0b11 excludes the sender.
fn sendIpi(mode: u32, vector: u32, bits: u32) void {
    lapicWrite(0x300, (mode << 8) | bits | (0b11 << 18) | vector);
    lapicWait();
}

/// copyTrampoline places the AP trampoline at physical 0x8000, where the SIPI
/// vector points.
fn copyTrampoline() void {
    const len = @intFromPtr(&ap_trampoline_end) - @intFromPtr(&ap_trampoline_start);
    const src = @as([*]const u8, @ptrFromInt(@intFromPtr(&ap_trampoline_start)))[0..len];
    const dst: [*]u8 = @ptrFromInt(0x8000);
    @memcpy(dst[0..len], src);
}

/// startAps runs the INIT-SIPI-SIPI sequence that starts every AP in the
/// trampoline at 0x8000.
fn startAps() void {
    sendIpi(0b101, 0, 1 << 14); // INIT, level assert
    sleep(10_000_000);
    sendIpi(0b101, 0, (1 << 14) | (1 << 15)); // INIT, level deassert
    sleep(1_000_000);
    var round: usize = 0;
    while (round < 2) : (round += 1) {
        sendIpi(0b110, 0x08, 0); // SIPI to page 0x8000
        sleep(1_000_000);
    }
}

/// apMain is the AP trampoline's 64-bit target: it installs its own trap vector
/// and drives the run loop until shutdown. It is called by the trampoline, so
/// it must be exported under that name.
export fn apMain(core: u32) callconv(.c) noreturn {
    if (core >= max_cores) halt();
    _ = ap_count.fetchAdd(1, .seq_cst);
    mach.amd64.install(&harts[core], core, &amd64_boot_pml4, ecall);
    while (!boot_ready.load(.acquire)) asm volatile ("pause");
    kernel.run(core) catch {};
    halt();
}

/// VM is the kernel's guest type, derived from its public `Runner` so the boot
/// need not name it.
const RunnerFn = @typeInfo(kernel_mod.Env.Runner).pointer.child;
const VM = @typeInfo(@typeInfo(RunnerFn).@"fn".param_types[1].?).pointer.child;

/// mount returns the kernel address that names the same bytes as `hw`. The
/// kernel pool is reached through its high-half alias; a device address is
/// already physical and stays as it is.
fn mount(space: ?*mach.Space, hw: u64, bytes: u64) anyerror!u64 {
    _ = space;
    _ = bytes;
    if (hw >= mach.amd64.kernel_vma) return hw;
    return mach.amd64.kernelPtrFromPhys(hw);
}

/// unmount is the inverse of `mount`; see there.
fn unmount(space: ?*mach.Space, at: u64, len: u64) anyerror!void {
    _ = space;
    _ = at;
    _ = len;
}

/// resolve turns a kernel address into a hardware address. The kernel's RAM is
/// identity-mapped, and its high-half pointers alias the physical frame at
/// `va - kernel_vma`.
fn resolve(space: ?*mach.Space, va: u64) anyerror!u64 {
    _ = space;
    if (va >= mach.amd64.kernel_vma) return va - mach.amd64.kernel_vma;
    if (va >= mach.amd64.high_phys2_base) return mach.amd64.direct_split + (va - mach.amd64.high_phys2_base);
    const high4_end = mach.amd64.high_phys4_base + (mach.amd64.high_phys4_end - mach.amd64.high_phys4_start);
    if (va >= mach.amd64.high_phys4_base and va < high4_end) return mach.amd64.high_phys4_start + (va - mach.amd64.high_phys4_base);
    return va;
}

/// runner enters the guest for one slice through the amd64 runner, on the hart
/// named by `ctx.core`.
fn runner(ctx: kernel_mod.Ctx, vm: *VM, max_cycles: u64) u64 {
    _ = max_cycles;
    mach.amd64.run(&harts[ctx.core], &vm.thread, &vm.space);
    return 1;
}

export fn bootMain(magic: u32, info: u32) callconv(.c) noreturn {
    _ = magic;
    _ = info;
    serialWrite("dnu init: amd64 qemu pc\n");

    const plan: [*]const u8 = @ptrFromInt(plan_addr);
    if (launch_mod.headerMagic(plan) != launch_mod.image_magic) {
        serialWrite("dnu init: bad boot plan\n");
        halt();
    }
    const plan_slice: []const u8 = plan[0..@intCast(launch_mod.headerLen(plan))];

    const default_arena = @as([*]align(4096) u8, @ptrFromInt(arena_start))[0..arena_bytes];

    // Decode the image against the default arena; the launcher carves its
    // spans from where the decode left off so nothing the image lives on is
    // reused. A usermode task may ask for a larger arena in the image header.
    var decode_fba = std.heap.FixedBufferAllocator.init(default_arena);
    const dalloc = decode_fba.allocator();
    const mounts = dalloc.alloc(launch_mod.Mount, launch_mod.headerNumMounts(plan)) catch |err| launchFail(err);
    var image = launch_mod.decode(dalloc, plan_slice, mounts) catch |err| launchFail(err);
    const taken = boot_mod.takeBootConfig(mounts);
    entropy_seed = taken.config.entropy;
    result_phys = taken.config.result_phys;
    line_phys = taken.config.line_phys;
    line_slots = taken.config.line_slots;
    @memset(&line_last, 0);
    const region_n: usize = @min(taken.config.device_region_count, boot_mod.max_device_regions);
    for (0..region_n) |i| {
        const r = taken.config.device_regions[i];
        device_regions[i] = .{
            .start = r.start,
            .len = r.len,
            .to_device = r.to_device,
            .from_device = r.from_device,
        };
    }
    image.mounts = mounts[0..taken.mounts_len];

    // Start every AP QEMU made and count the ones that check in, so the kernel
    // is sized to the machine rather than to anything in the image. When the
    // image declares it wants a single core, skip the INIT-SIPI settle delays
    // entirely.
    const expected_cores = taken.config.cores;
    if (expected_cores != 1) {
        copyTrampoline();
        startAps();
        if (expected_cores > 1) {
            var settle: usize = 0;
            while (1 + ap_count.load(.acquire) < expected_cores and settle < settle_cycles) : (settle += 1) {
                asm volatile ("pause");
            }
        } else {
            var settle: usize = 0;
            while (settle < settle_cycles) : (settle += 1) asm volatile ("pause");
        }
    }
    const ncores: u32 = if (expected_cores == 1) 1 else 1 + ap_count.load(.acquire);
    const arena_used = std.mem.alignForward(usize, decode_fba.end_index, 4096);
    const scratch_bytes: u64 = if (taken.config.scratch_bytes != 0) blk: {
        if (taken.config.scratch_bytes < arena_used) {
            serialWrite("dnu init: boot arena too small\n");
            halt();
        }
        break :blk taken.config.scratch_bytes;
    } else arena_bytes;
    const arena = @as([*]align(4096) u8, @ptrFromInt(arena_start))[0..@intCast(scratch_bytes)];

    const devices = [_]launch_mod.Device{
        .{ .kind = .pipe, .data = .{ .pipe = .{ .phys = 0x1_0000_8000, .config = launch_mod.Slice(dev.LaneSpec).empty(), .side = .left } } },
        .{ .kind = .uart, .data = .{ .uart = .{ .phys = 0x3f8 } } },
    };
    const config = Config{
        .arena = @alignCast(arena[arena_used..]),
        .arena_zeroed = true,
        .high_base = if (taken.config.high_scratch_bytes != 0) 4 << 30 else 0,
        .high_len = taken.config.high_scratch_bytes,
        .page_bytes = mach.Space.PAGE_BYTES,
        .max_cores = max_cores,
        .devices = &devices,
        .round_cycles = 100_000,
        .slot_min_cycles = 1000,
        .cores = ncores,
        .shutdown_sink = if (result_phys != 0) resultSink else serialWrite,
    };

    fba_state = std.heap.FixedBufferAllocator.init(&pool);
    locked_alloc = .init(fba_state.allocator());
    const a = locked_alloc.allocator();
    kernel = kernel_mod.Kernel.init(.{
        .random = randomFill,
        .allocator = a,
        .sleep = sleep,
        .idle = &idle,
        .wake_core = &wakeCore,
        .runner = &runner,
        .mount = &mount,
        .unmount = &unmount,
        .resolve = &resolve,
        .device_regions = device_regions[0..region_n],
        .line_ops = if (line_phys != 0) .{
            .ctx = null,
            .notify = &lineNotify,
            .poll = &linePoll,
        } else null,
    }, ncores, .{
        .round_cycles = config.round_cycles,
        .slot_min_cycles = config.slot_min_cycles,
    }) catch {
        serialWrite("dnu init: failed\n");
        halt();
    };
    serialWrite("dnu init: kernel up\n");
    mach.amd64.install(&harts[0], 0, &amd64_boot_pml4, ecall);
    serialWrite("dnu init: installed\n");
    // Release the APs, then run hart 0's own schedule. They may reach
    // `kernel.run` before `launch` schedules ID 1; they idle until it does.
    boot_ready.store(true, .release);

    const status = launch(&kernel, config, image) catch |err| launchFail(err);

    serialWrite("init status = ");
    putHex(status);
    serialPutc('\n');
    var id: u32 = 2;
    while (kernel.getState(id)) |st| : (id += 1) {
        serialWrite("env status = ");
        putHex(kernel.exitStatus(id) orelse st.ret());
        serialPutc('\n');
    } else |_| {}
    poweroff();
}

/// launchFail reports a decode or launch error and halts.
fn launchFail(err: anyerror) noreturn {
    serialWrite("dnu init: launch failed: ");
    serialWrite(@errorName(err));
    serialPutc('\n');
    halt();
}

/// ecall is the machine trap handler: it forwards the trap to the kernel, which
/// owns the decoding and the policy.
pub fn ecall(hart_ptr: *mach.amd64.Hart, thread: *mach.Thread, cause: u64, tval: u64) void {
    const base: usize = @intFromPtr(&harts[0]);
    const core: u32 = @intCast((@intFromPtr(hart_ptr) - base) / @sizeOf(mach.amd64.Hart));
    kernel.trap(core, thread, cause, tval);
}

/// poweroff asks QEMU's ACPI PM to enter S5, which ends the emulator cleanly.
fn poweroff() noreturn {
    // PM1a control block on the `pc` machine; SLP_TYP S5 is 0x2000.
    asm volatile ("outw %[v], %[p]"
        :
        : [v] "{ax}" (@as(u16, 0x2000)),
          [p] "{dx}" (@as(u16, 0x604)),
        : .{ .memory = true });
    halt();
}

fn halt() noreturn {
    while (true) {
        asm volatile ("hlt");
    }
}

/// putHex writes `value` in hexadecimal with a `0x` prefix.
fn putHex(value: u64) void {
    serialWrite("0x");
    var lead = true;
    var shift: usize = 16;
    while (shift > 0) {
        shift -= 1;
        const nibble: u8 = @intCast((value >> @intCast(shift * 4)) & 0xf);
        if (nibble != 0 or !lead or shift == 0) {
            lead = false;
            serialPutc("0123456789abcdef"[nibble]);
        }
    }
}
