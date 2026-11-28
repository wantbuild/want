//! riscv is the guest side of the futex-only ABI: one `ecall` and the wrappers
//! a program calls. It needs no imports beyond the ABI, so a bare-metal hart
//! can use it without pulling in anything but the compiler builtins.

const faayn = @import("faayn.zig");

pub const Call = faayn.Call;
pub const Watch = faayn.Watch;
pub const WatchAny = faayn.WatchAny;
pub const WatchSize = faayn.WatchSize;

// The machine takes the call number in a7 and, for every await, the address of
// the watch array in a0. One entry point covers every arity.

fn syscall1(number: Call, a0: u64) u64 {
    return asm volatile ("ecall"
        : [ret] "={x10}" (-> u64),
        : [num] "{x17}" (@as(u64, @bitCast(@backingInt(number)))),
          [a0] "{x10}" (a0),
        : .{ .memory = true });
}

/// exit stops the machine, leaving `status` in a0 for the host to read.
pub fn exit(status: u64) noreturn {
    _ = syscall1(.EXIT, status);
    unreachable;
}

/// notify wakes up to `wake_n` waiters of the word at `addr`. As in `std.Io`'s
/// futex wake, zero wakes none, which makes no call at all: the call number is
/// the signed wake count, and zero is EXIT.
pub fn notify(addr: usize, wake_n: u32) void {
    if (wake_n == 0) return;
    _ = syscall1(Call.waking(wake_n), addr);
}

/// await blocks until any of `addrs` changes, then returns the index of the
/// first changed entry. Every watch travels through guest memory at `addrs.ptr`.
pub fn await(addrs: []const faayn.WatchAny) u32 {
    if (addrs.len == 0) return 0;
    return @truncate(syscall1(Call.awaiting(addrs.len), @intFromPtr(addrs.ptr)));
}

/// await1 blocks until `w.addr` differs from `w.belief`, then returns the value
/// it now holds. The environment reports the changed index; the value is read
/// back from the word, which the environment has updated.
pub fn await1(w: faayn.WatchAny) u64 {
    var watches = [_]faayn.WatchAny{w};
    _ = syscall1(Call.awaiting(1), @intFromPtr(&watches));
    return w.value();
}

/// await2 is `await` over two watches passed by value.
pub fn await2(a: faayn.WatchAny, b: faayn.WatchAny) u32 {
    var watches = [_]faayn.WatchAny{ a, b };
    return @truncate(syscall1(Call.awaiting(2), @intFromPtr(&watches)));
}

/// await3 is `await` over three watches passed by value.
pub fn await3(a: faayn.WatchAny, b: faayn.WatchAny, c: faayn.WatchAny) u32 {
    var watches = [_]faayn.WatchAny{ a, b, c };
    return @truncate(syscall1(Call.awaiting(3), @intFromPtr(&watches)));
}
