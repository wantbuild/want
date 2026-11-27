//! test.zig is the rvm test suite. It drives the package through its public
//! API only, so the tests describe the machine a user sees rather than the
//! decoder's internal helpers.
//!
//! `root.zig` pulls this file in from a `test` block, so `zig build faayn` (and
//! the aggregate `test`/`test-fast`/`check` steps) run everything here.

const std = @import("std");
const rvm = @import("root.zig");

const VM = rvm.VM;
const Space = rvm.Space;
const EcallResult = rvm.EcallResult;
const elf = rvm.elf;
const linux = @import("linux.zig");

const testing = std.testing;

/// pages is the arena every test's space maps from. It is process-wide and
/// never freed: the tests are short-lived, and it saves threading an allocator
/// through each one. A `Space` maps memory, it never creates it.
var pages = std.heap.ArenaAllocator.init(std.heap.page_allocator);

/// testPages returns `count` zeroed pages from that arena.
fn testPages(count: usize) ![]Space.Page {
    const p = try pages.allocator().alloc(Space.Page, count);
    @memset(std.mem.sliceAsBytes(p), 0);
    return p;
}

fn testMemory() Space {
    return Space.init(std.heap.ArenaAllocator.init(testing.allocator));
}

/// testPage maps one zeroed page at the page containing `addr`, reusing what is
/// already there.
fn testPage(mem: *Space, addr: u64) !*Space.Page {
    return rvm.mapPage(pages.allocator(), mem, addr);
}

/// put maps pages covering `addr..` and copies `bytes` into them.
fn put(mem: *Space, addr: u64, bytes: []const u8) !void {
    return rvm.mapBytes(pages.allocator(), mem, addr, bytes);
}

fn testVm() VM {
    return VM.init(.{}, testMemory());
}

fn put32(vm: *VM, addr: u64, inst: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, inst, .little);
    try put(&vm.memory, addr, &b);
}

fn put16(vm: *VM, addr: u64, inst: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, inst, .little);
    try put(&vm.memory, addr, &b);
}

/// encI assembles an I-type instruction, used by the one test that does not
/// execute a raw encoding.
fn encI(opcode: u32, f3: u32, rs1: u32, rd: u32, imm: i64) u32 {
    const i: u32 = @truncate(@as(u64, @bitCast(imm)));
    return (i & 0xfff) << 20 | (rs1 & 0x1f) << 15 | (f3 & 0x7) << 12 | (rd & 0x1f) << 7 | (opcode & 0x7f);
}

// --- Space ----------------------------------------------------------------

test "a space maps pages but never makes them" {
    var mem = testMemory();
    defer mem.deinit();

    // copyIn faults until someone maps a page there: the space has no memory
    // of its own.
    try testing.expectError(error.PageNotMapped, mem.copyIn(0x1000, "x"));

    const p = try testPage(&mem, 0x1fff);
    try testing.expectEqual(@as(u8, 0), p[0]);
    p[0] = 0xab;
    try testing.expectEqual(@as(u8, 0xab), try mem.loadB(0x1000));
    // The page is the caller's: the space did not allocate it.
    try testing.expectEqual(p, try mem.loadPage(0x1fff));
}

test "a region carries its extent so unmount drops all of it" {
    var mem = testMemory();
    defer mem.deinit();

    const three = try testPages(3);
    const reg = try Space.Region.init(0x2000, 3);
    try mem.mount(reg, three);
    for (0..3) |i| _ = try mem.loadPage(0x2000 + i * Space.PAGE_BYTES);

    // The region names the whole span; unmount needs nothing else.
    try mem.unmount(reg);
    for (0..3) |i| try testing.expectError(error.PageNotMapped, mem.loadPage(0x2000 + i * Space.PAGE_BYTES));
    try testing.expectError(error.NotMounted, mem.unmount(reg));
}

test "mount refuses pages that are already in use" {
    var mem = testMemory();
    defer mem.deinit();

    const one = try testPages(1);

    // A raw mapping is not a mount, and a mount does not replace anything: a
    // page that is already there belongs to whoever mapped it.
    _ = try testPage(&mem, 0x3000);
    try testing.expectError(error.PageAlreadyMapped, mem.mount(try Space.Region.init(0x3000, 1), one));

    // The same goes for a mount, so a second mount at an address fails rather
    // than quietly taking its pages.
    const reg = try Space.Region.init(0x4000, 1);
    try mem.mount(reg, one);
    try testing.expectError(error.PageAlreadyMapped, mem.mount(reg, one));
}

test "unmount tolerates pages that were dropped individually" {
    var mem = testMemory();
    defer mem.deinit();

    const two = try testPages(2);
    const reg = try Space.Region.init(0x5000, 2);
    try mem.mount(reg, two);
    try mem.unmap(0x5000);
    // The extent lives in the region, so the mount can still be dropped as a
    // unit even after one page was removed by itself.
    try mem.unmount(reg);
    try testing.expectError(error.PageNotMapped, mem.loadPage(0x5000 + Space.PAGE_BYTES));
}

test "unmap faults subsequent loads" {
    var mem = testMemory();
    defer mem.deinit();

    _ = try testPage(&mem, 0x2000);
    try mem.unmap(0x2abc);
    try testing.expectError(error.PageNotMapped, mem.loadPage(0x2000));
    try testing.expectError(error.PageNotMapped, mem.loadB(0x2000));
}

test "byte and word accesses are little endian and cross pages" {
    var mem = testMemory();
    defer mem.deinit();

    _ = try testPage(&mem, 0x0000);
    _ = try testPage(&mem, 0x1000);
    try mem.storeB(0x0fff, 0x11);
    try mem.storeB(0x1000, 0x22);
    try testing.expectEqual(@as(u16, 0x2211), try mem.loadH(0x0fff));

    try mem.storeW(0x0ffc, 0x8877665544332211);
    try testing.expectEqual(@as(u64, 0x8877665544332211), try mem.loadW(0x0ffc));
}

test "copyIn and copyOut round trip" {
    var mem = testMemory();
    defer mem.deinit();

    const bytes = "hello, riscv!";
    try put(&mem, 0x8000, bytes);
    var buf: [bytes.len]u8 = undefined;
    try mem.copyOut(&buf, 0x8000);
    try testing.expectEqualStrings(bytes, &buf);
}

test "the page-table entry has the hardware layout" {
    try testing.expectEqual(@as(usize, 8), @sizeOf(Space.Pte));
    try testing.expectEqual(@as(usize, 512), Space.pte_count);
    try testing.expectEqual(@as(usize, Space.PAGE_BYTES), @sizeOf(Space.Table));

    // V at bit 0, the permission/status flags at 1..7, and the PPN at bit 10.
    const leaf = Space.Pte{ .v = 1, .r = 1, .w = 1, .x = 1, .u = 1, .a = 1, .d = 1, .ppn = 0x12345 };
    const flags: u64 = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 6) | (1 << 7);
    try testing.expectEqual((@as(u64, 0x12345) << 10) | flags, @as(u64, @bitCast(leaf)));
    try testing.expect(leaf.leaf());
    try testing.expectEqual(@as(u64, 0x12345) << 12, leaf.paddr());

    // A non-leaf entry with only V set is not a leaf.
    const branch = Space.Pte{ .v = 1, .ppn = 7 };
    try testing.expect(!branch.leaf());
}

test "a high address uses every Sv48 level" {
    var mem = testMemory();
    defer mem.deinit();

    // 2^47 needs four levels; 2^48 is past the address space.
    const p = try testPage(&mem, 0x8000_0000_0000);
    try testing.expectEqual(p, try mem.loadPage(0x8000_0000_0000 + 0x123));
    try testing.expectError(error.BadAddress, mem.loadPage(0x1_0000_0000_0000));
}

// --- ELF loader ------------------------------------------------------------

test "load rejects non-ELF input" {
    var mem = testMemory();
    defer mem.deinit();
    try testing.expectError(error.NotElf, elf.load(&mem, pages.allocator(), "not an elf at all, but long enough to read the header fields here"));
}

test "load maps a minimal synthetic riscv64 image" {
    var mem = testMemory();
    defer mem.deinit();

    // Build a 64-byte header plus one PT_LOAD program header by hand.
    var img: [64 + 56 + 4]u8 = @splat(0);
    @memcpy(img[0..4], "\x7fELF");
    img[4] = 2; // 64-bit
    img[5] = 1; // little endian
    img[6] = 1; // ELF version
    std.mem.writeInt(u16, img[16..18], 2, .little); // ET_EXEC
    std.mem.writeInt(u16, img[18..20], 243, .little); // EM_RISCV
    std.mem.writeInt(u64, img[24..32], 0x8000_0000, .little); // entry
    std.mem.writeInt(u64, img[32..40], 64, .little); // phoff
    std.mem.writeInt(u16, img[54..56], 56, .little); // phentsize
    std.mem.writeInt(u16, img[56..58], 1, .little); // phnum
    // program header
    std.mem.writeInt(u32, img[64..68], 1, .little); // PT_LOAD
    std.mem.writeInt(u64, img[64 + 8 ..][0..8], 120, .little); // p_offset
    std.mem.writeInt(u64, img[64 + 16 ..][0..8], 0x8000_0000, .little); // p_vaddr
    std.mem.writeInt(u64, img[64 + 32 ..][0..8], 4, .little); // p_filesz
    std.mem.writeInt(u64, img[64 + 40 ..][0..8], 8, .little); // p_memsz
    std.mem.writeInt(u32, img[120..124], 0x0000_0013, .little); // addi x0,x0,0

    const entry = try elf.load(&mem, pages.allocator(), &img);
    try testing.expectEqual(@as(u64, 0x8000_0000), entry);
    try testing.expectEqual(@as(u8, 0x13), try mem.loadB(0x8000_0000));
    try testing.expectEqual(@as(u8, 0), try mem.loadB(0x8000_0007)); // BSS zero
}

// --- ECALL handler ---------------------------------------------------------

fn echoHandler(ctx: ?*anyopaque, space: *Space, number: u64, args: [6]u64) i64 {
    _ = ctx;
    _ = space;
    _ = number;
    return @intCast(args[0] + args[1]);
}

fn expectEcall(vm: *VM, want: i64) !void {
    var inst: [4]u8 = undefined;
    std.mem.writeInt(u32, &inst, 0x0000_0073, .little); // ecall
    try put(&vm.memory, 0, &inst);
    _ = vm.run(1);
    try testing.expectEqual(want, @as(i64, @bitCast(vm.state.regs[10])));
}

test "dispatcher routes registered syscalls and defaults to ENOSYS" {
    var d = linux.Dispatcher.init(testing.allocator);
    defer d.deinit();
    try d.on(linux.NR.write, echoHandler);

    var vm = VM.init(.{}, testMemory());
    defer vm.memory.deinit();
    vm.ecall = d.ecall();

    // write(3, 4) -> 7
    vm.state.regs[10] = 3;
    vm.state.regs[11] = 4;
    vm.state.regs[17] = linux.NR.write;
    vm.state.pc = 0;
    try expectEcall(&vm, 7);

    // unregistered -> -ENOSYS
    vm.state.regs[17] = linux.NR.read;
    vm.state.pc = 0;
    try expectEcall(&vm, -38);
}

test "readCString copies out of guest memory" {
    var vm = VM.init(.{}, testMemory());
    defer vm.memory.deinit();
    try put(&vm.memory, 0x100, "hello\x00world");
    const s = try linux.readCString(testing.allocator, &vm.memory, 0x100, 64);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("hello", s);
}

// --- Integer execution -----------------------------------------------------

test "addi retires and advances pc" {
    var vm = testVm();
    defer vm.memory.deinit();
    try put32(&vm, 0, encI(0x13, 0b000, 0, 1, 42));
    _ = vm.run(1);
    try testing.expectEqual(@as(u64, 42), vm.state.regs[1]);
    try testing.expectEqual(@as(u64, 4), vm.state.pc);
    try testing.expectEqual(@as(u64, 1), vm.state.instret);
}

test "ecall dispatches to the handler and advances pc" {
    var vm = testVm();
    defer vm.memory.deinit();
    try put32(&vm, 0, 0x0000_0073);
    const H = struct {
        fn f(ctx: ?*anyopaque, space: *Space, number: u64, args: [6]u64) EcallResult {
            _ = space;
            _ = number;
            _ = args;
            const c: *u64 = @ptrCast(@alignCast(ctx.?));
            c.* += 1;
            return .{ .ret = 7 };
        }
    };
    var calls: u64 = 0;
    vm.ecall = .{ .ctx = &calls, .handler = H.f };
    _ = vm.run(1);
    try testing.expectEqual(@as(u64, 1), calls);
    try testing.expectEqual(@as(u64, 7), vm.state.regs[10]);
    try testing.expectEqual(@as(u64, 4), vm.state.pc);
}

test "ecall without a handler is -ENOSYS" {
    var vm = testVm();
    defer vm.memory.deinit();
    try put32(&vm, 0, 0x0000_0073);
    _ = vm.run(1);
    try testing.expectEqual(@as(i64, -38), @as(i64, @bitCast(vm.state.regs[10])));
}

test "amoadd writes the old value to rd and the new value to memory" {
    var vm = testVm();
    defer vm.memory.deinit();
    _ = try testPage(&vm.memory, 0x1000);
    try vm.memory.storeW(0x1000, 0x100);
    vm.state.regs[13] = 0x1000; // a3 base
    vm.state.regs[12] = 5; // a2 source
    // amoadd.d a1, a2, (a3): funct5=0, f3=011, rs2=12, rs1=13, rd=11.
    const inst = (@as(u32, 0b00000) << 27) | (12 << 20) | (13 << 15) | (0b011 << 12) | (11 << 7) | 0x2f;
    try put32(&vm, 0, inst);
    _ = vm.run(1);
    try testing.expectEqual(@as(u64, 0x100), vm.state.regs[11]);
    try testing.expectEqual(@as(u64, 0x105), try vm.memory.loadW(0x1000));
}

// --- Compressed execution --------------------------------------------------

test "compressed slli keeps the six-bit shift amount" {
    var vm = testVm();
    defer vm.memory.deinit();
    vm.state.regs[13] = 0x0000_0000_0080_1000; // a3
    try put16(&vm, 0, 0x169e); // c.slli a3, 0x27
    _ = vm.run(1);
    try testing.expectEqual(@as(u64, 0x4008_0000_0000_0000), vm.state.regs[13]);
}

test "compressed srli uses the srli funct3 and keeps shift bit 5" {
    var vm = testVm();
    defer vm.memory.deinit();
    vm.state.regs[15] = 0xffff_ffff_f000_0000; // a5
    try put16(&vm, 0, 0x9381); // c.srli a5, 0x20
    _ = vm.run(1);
    try testing.expectEqual(@as(u64, 0x0000_0000_ffff_ffff), vm.state.regs[15]);
}

test "compressed sd uses the encoded base register" {
    var vm = testVm();
    defer vm.memory.deinit();
    _ = try testPage(&vm.memory, 0x2000);
    vm.state.regs[13] = 0x2000; // a3 base
    vm.state.regs[14] = 0xabcd_1234_5678_9abc; // a4
    try put16(&vm, 0, 0xe2f8); // c.sd a4, 0xc0(a3)
    _ = vm.run(1);
    try testing.expectEqual(@as(u64, 0xabcd_1234_5678_9abc), try vm.memory.loadW(0x20c0));
}

test "compressed ld uses the encoded base and destination" {
    var vm = testVm();
    defer vm.memory.deinit();
    _ = try testPage(&vm.memory, 0x3000);
    try vm.memory.storeW(0x3008, 0x1122_3344_5566_7788);
    vm.state.regs[15] = 0x3000; // a5 base
    const c: u16 = (0b011 << 13) | (1 << 10) | (7 << 7) | (5 << 2); // c.ld a3, 8(a5)
    try put16(&vm, 0, c);
    _ = vm.run(1);
    try testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), vm.state.regs[13]);
}

test "compressed addi4spn still uses sp as its base" {
    var vm = testVm();
    defer vm.memory.deinit();
    vm.state.regs[2] = 0x1000;
    const c: u16 = (0b000 << 13) | (1 << 5) | (2 << 2); // c.addi4spn a0, sp, 8
    try put16(&vm, 0, c);
    _ = vm.run(1);
    try testing.expectEqual(@as(u64, 0x1008), vm.state.regs[10]);
}

// --- Floating point --------------------------------------------------------

test "fma negated forms preserve signed zero and sign" {
    var vm = testVm();
    defer vm.memory.deinit();
    vm.state.ext_F.setF64(0, 1.5);
    vm.state.ext_F.setF64(1, 2.0);
    vm.state.ext_F.setF64(2, 3.0);
    // fnmsub.d f3, f0, f1, f2 = -(1.5*2) + 3 = +0.0
    const fnmsub = (2 << 27) | (0b01 << 25) | (1 << 20) | (0 << 15) | (0 << 12) | (3 << 7) | 0x4b;
    try put32(&vm, 0, fnmsub);
    _ = vm.run(1);
    try testing.expectEqual(@as(u64, 0), vm.state.ext_F.regs[3]);
    // fnmadd.d f4, f0, f1, f2 = -(1.5*2) - 3 = -6.0
    const fnmadd = (2 << 27) | (0b01 << 25) | (1 << 20) | (0 << 15) | (0 << 12) | (4 << 7) | 0x4f;
    try put32(&vm, 4, fnmadd);
    _ = vm.run(1);
    try testing.expectEqual(@as(f64, -6.0), @as(f64, @bitCast(vm.state.ext_F.regs[4])));
}

test "cycle, time, and instret are distinct read-only CSRs" {
    var vm = testVm();
    defer vm.memory.deinit();
    vm.state.cycle = 7;
    vm.state.instret = 9;
    vm.time = 0x1234;
    try put32(&vm, 0, encI(0x73, 0b010, 0, 1, 0xc02)); // csrrs x1, instret, x0
    try put32(&vm, 4, encI(0x73, 0b010, 0, 2, 0xc00)); // csrrs x2, cycle, x0
    try put32(&vm, 8, encI(0x73, 0b010, 0, 3, 0xc01)); // csrrs x3, time, x0
    _ = vm.run(3);
    try testing.expectEqual(@as(u64, 9), vm.state.regs[1]);
    try testing.expectEqual(@as(u64, 8), vm.state.regs[2]); // one step already retired
    try testing.expectEqual(@as(u64, 0x1234), vm.state.regs[3]);
}

// --- Execution state -------------------------------------------------------

test "a trap moves the machine to the trapped state and records the fault" {
    var vm = testVm();
    defer vm.memory.deinit();
    _ = vm.run(1); // nothing is mapped at pc 0
    try testing.expect(vm.halted());
    try testing.expectEqual(std.meta.Tag(VM.RunState).trapped, std.meta.activeTag(vm.run_state));
    const f = vm.fault().?;
    try testing.expectEqual(@as(u64, 0), f.pc);
    try testing.expectEqual(error.InstructionFault, f.kind);
}

test "ebreak is an unhandled breakpoint exception" {
    var vm = testVm();
    defer vm.memory.deinit();
    try put32(&vm, 0, 0x0010_0073); // ebreak
    _ = vm.run(1);
    try testing.expect(vm.halted());
    try testing.expectEqual(std.meta.Tag(VM.RunState).trapped, std.meta.activeTag(vm.run_state));
    try testing.expectEqual(error.Breakpoint, vm.fault().?.kind);
}

test "an ecall halt moves the machine to the halted state with no fault" {
    var vm = testVm();
    defer vm.memory.deinit();
    const H = struct {
        fn f(ctx: ?*anyopaque, space: *Space, number: u64, args: [6]u64) EcallResult {
            _ = ctx;
            _ = space;
            _ = number;
            _ = args;
            return .halt;
        }
    };
    vm.ecall = .{ .handler = H.f };
    try put32(&vm, 0, 0x0000_0073);
    _ = vm.run(1);
    try testing.expect(vm.halted());
    try testing.expectEqual(std.meta.Tag(VM.RunState).halted, std.meta.activeTag(vm.run_state));
    try testing.expectEqual(@as(?VM.Fault, null), vm.fault());
}
