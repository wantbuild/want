//! guest is a tiny Linux/RISC-V program linuxemu hosts in its tests. It is
//! built for `riscv64-linux-musl` and calls the standard library's Linux
//! syscall interface, so the emulator decodes exactly the calls a normal
//! program issues: `write`, `mmap`, `clock_gettime`, and `exit_group`.

const std = @import("std");
const linux = std.os.linux;

fn out(s: []const u8) void {
    _ = linux.write(1, s.ptr, s.len);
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

    // Read the clock, then exit through `exit_group` (the entry the run-time
    // calls when `main` returns).
    var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    if (ts.sec > 0 or ts.nsec > 0) out("linuxemu: clock ok\n");

    out("linuxemu: done\n");
}
