//! guest is a tiny Linux program linuxemu hosts in its tests. It is built for
//! the Linux ABI of each architecture dnu supports and calls the standard
//! library's Linux syscall interface, so the emulator decodes exactly the
//! calls a normal program issues: `write`, `mmap`, `mremap`, `clock_gettime`,
//! `clone`, `futex`, and `exit_group`, plus syscalls the emulator deliberately
//! leaves unimplemented.

const std = @import("std");
const linux = std.os.linux;

fn out(s: []const u8) void {
    _ = linux.write(1, s.ptr, s.len);
}

fn isErr(r: usize, e: anytype) bool {
    return @as(isize, @bitCast(r)) == -@as(isize, @intCast(@intFromEnum(e)));
}

fn ok(r: usize) bool {
    return @as(isize, @bitCast(r)) >= 0;
}

fn fail(label: []const u8) void {
    out("linuxemu: FAIL ");
    out(label);
    out("\n");
}

var start_word: u32 = 0;
var done_word: u32 = 0;

fn worker(arg: usize) callconv(.c) u8 {
    _ = arg;
    // Wait until the parent has started us, yielding scheduler time while the
    // spin is bounded; then publish and wake the parent through futex.
    var spins: usize = 0;
    while (@atomicLoad(u32, &start_word, .acquire) == 0 and spins < 1_000_000) : (spins += 1) {
        _ = linux.sched_yield();
    }
    @atomicStore(u32, &done_word, 0x1234, .release);
    const op: linux.FUTEX_OP = .{ .cmd = .WAKE, .private = true };
    _ = linux.futex_3arg(&done_word, op, 1);
    return 0;
}

pub fn main() void {
    out("linuxemu: hello from linux\n");

    // Anonymous, private, read-write memory, then touch it.
    const map = linux.mmap(
        null,
        4096,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    if (@as(isize, @bitCast(map)) >= 0) {
        const page: [*]u8 = @ptrFromInt(map);
        @memcpy(page[0..4], "MAP\n");
        _ = linux.write(1, page, 4);
    }

    // Unimplemented syscalls must report ENOSYS, not success. Zig and its
    // dependencies use ENOSYS to choose their fallback paths.
    {
        const rc = linux.syscall2(.io_uring_setup, 1, 0);
        if (isErr(rc, linux.E.NOSYS)) out("linuxemu: io_uring ENOSYS ok\n") else fail("io_uring ENOSYS");
    }
    {
        var rseq_buf: [64]u8 = @splat(0);
        const rc = linux.syscall4(.rseq, @intFromPtr(&rseq_buf), 32, 0, 0x53053053);
        if (ok(rc)) out("linuxemu: rseq ok\n") else fail("rseq");
    }
    {
        const rc = linux.syscall6(.copy_file_range, 999, 0, 999, 0, 16, 0);
        if (isErr(rc, linux.E.BADF)) out("linuxemu: copy_file_range EBADF ok\n") else fail("copy_file_range EBADF");
    }
    {
        const rc = linux.syscall3(.ioctl, 1, 0x5413, 0);
        if (isErr(rc, linux.E.NOTTY)) out("linuxemu: ioctl ENOTTY ok\n") else fail("ioctl ENOTTY");
    }
    {
        const rc = linux.syscall3(.fcntl, 1, 2, 1); // F_SETFD, FD_CLOEXEC
        if (ok(rc)) out("linuxemu: fcntl ok\n") else fail("fcntl");
    }

    // A free mmap address hint should be honored; Zig's PageAllocator relies
    // on the returned range containing a suitably aligned address, and using
    // the hint directly avoids an extra prefix munmap.
    {
        const hint: usize = 0x5000_0000_0000;
        const rc = linux.mmap(
            @ptrFromInt(hint),
            0x10000,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        if (rc == hint) out("linuxemu: mmap hint ok\n") else fail("mmap hint");
        if (ok(linux.munmap(@ptrFromInt(hint), 0x10000))) out("linuxemu: munmap hint ok\n") else fail("munmap hint");
    }

    // The PageAllocator slab pattern: overallocate by both sides of a 64 KiB
    // aligned address, trim the unused suffix, then unmap the retained slab.
    // Repeating the request must get the hint back after the range is freed.
    {
        const aligned: usize = 0x5000_0100_0000;
        const raw = linux.mmap(
            @ptrFromInt(aligned),
            0x1f000,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        if (raw != aligned) {
            fail("mmap slab aligned");
        } else {
            const p: [*]u8 = @ptrFromInt(aligned);
            p[0] = 0x5a;
            const dropped = linux.munmap(@ptrFromInt(aligned + 0x10000), 0xf000);
            if (!ok(dropped) or p[0] != 0x5a) {
                fail("munmap slab trim");
            } else if (!ok(linux.munmap(@ptrFromInt(aligned), 0x10000))) {
                fail("munmap slab free");
            } else {
                const again = linux.mmap(
                    @ptrFromInt(aligned),
                    0x10000,
                    .{ .READ = true, .WRITE = true },
                    .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                    -1,
                    0,
                );
                if (again == aligned) out("linuxemu: mmap slab reuse ok\n") else fail("mmap slab reuse");
                _ = linux.munmap(@ptrFromInt(aligned), 0x10000);
            }
        }
    }

    // mremap grows a mapping with MAYMOVE while preserving its contents.
    {
        const old = linux.mmap(
            null,
            0x2000,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        if (!ok(old)) {
            fail("mremap mmap");
        } else {
            const p: [*]u8 = @ptrFromInt(old);
            p[0] = 0x31;
            p[0x1000] = 0x62;
            const grown = linux.mremap(
                @ptrFromInt(old),
                0x2000,
                0x4000,
                .{ .MAYMOVE = true },
                null,
            );
            if (!ok(grown)) {
                fail("mremap grow");
            } else {
                const q: [*]u8 = @ptrFromInt(grown);
                q[0x3000] = 0x73;
                if (q[0] == 0x31 and q[0x1000] == 0x62 and q[0x3000] == 0x73) {
                    out("linuxemu: mremap ok\n");
                } else {
                    fail("mremap contents");
                }
                _ = linux.munmap(@ptrFromInt(grown), 0x4000);
            }
        }
    }

    // clone(CLONE_VM|...) creates a Linux thread over the same address space,
    // and futex wakes the parent after the child publishes its result.
    {
        const stack_map = linux.mmap(
            null,
            64 * 1024,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        if (!ok(stack_map)) {
            fail("clone stack mmap");
        } else {
            start_word = 0;
            done_word = 0;
            var tid_field: i32 = 0x5a5a5a5a;
            const flags = linux.CLONE.VM | linux.CLONE.FS | linux.CLONE.FILES |
                linux.CLONE.SIGHAND | linux.CLONE.THREAD | linux.CLONE.SYSVSEM |
                linux.CLONE.CHILD_CLEARTID;
            const tid = linux.clone(
                worker,
                stack_map + 64 * 1024,
                flags,
                0,
                null,
                0,
                @ptrCast(&tid_field),
            );
            if (isErr(tid, linux.E.NOSYS)) {
                fail("clone unsupported");
            } else if (tid == 0) {
                // Not reached on the parent; the clone wrapper runs `worker`
                // in the child.
                fail("clone child");
            } else if (!ok(tid)) {
                fail("clone failed");
            } else {
                @atomicStore(u32, &start_word, 1, .release);
                const wake: linux.FUTEX_OP = .{ .cmd = .WAKE, .private = true };
                _ = linux.futex_3arg(&start_word, wake, 1);
                var spins: usize = 0;
                while (@atomicLoad(u32, &done_word, .acquire) == 0 and spins < 1_000_000) : (spins += 1) {
                    const wait: linux.FUTEX_OP = .{ .cmd = .WAIT, .private = true };
                    const rc = linux.futex_4arg(&done_word, wait, 0, null);
                    if (rc == 0) break;
                    if (!isErr(rc, linux.E.AGAIN)) break;
                }
                if (@atomicLoad(u32, &done_word, .acquire) == 0x1234) {
                    out("linuxemu: clone futex ok\n");
                } else {
                    fail("clone futex publish");
                }
                // Wait for the worker to finish leaving (the kernel clears
                // child_tid and wakes us) before unmapping its stack.
                var exit_spins: usize = 0;
                while (@atomicLoad(i32, &tid_field, .acquire) != 0 and exit_spins < 1_000_000) : (exit_spins += 1) {
                    const cur: u32 = @intCast(@atomicLoad(i32, &tid_field, .acquire));
                    const rc = linux.futex_4arg(&tid_field, .{ .cmd = .WAIT, .private = true }, cur, null);
                    if (rc == 0) break;
                    if (!isErr(rc, linux.E.AGAIN)) break;
                }
                if (@atomicLoad(i32, &tid_field, .acquire) != 0) {
                    fail("clone exit");
                }
            }
            _ = linux.munmap(@ptrFromInt(stack_map), 64 * 1024);
        }
    }

    // Read the clock, then exit through `exit_group` (the entry the run-time
    // calls when `main` returns).
    var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    if (ts.sec > 0 or ts.nsec > 0) out("linuxemu: clock ok\n");

    out("linuxemu: done\n");
}
