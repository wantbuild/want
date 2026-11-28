//! arm64 is the guest side of the futex-only ABI on AArch64: the same call set
//! as `riscv.zig`, bound to a different trap.
//!
//! The trap is `svc #0` (supervisor call). It reads the call number from `x8`,
//! the arguments from `x0`..`x5`, and leaves the result in `x0`, which is the
//! same convention Linux uses — so an environment takes over the supervisor
//! call and reads this ABI's signed counts (`0` exits, `+n` awaits n watches,
//! `-n` wakes n waiters), not Linux's.
//!
//! Nothing else is clobbered: the call number sits in a register the argument
//! list does not use, and the result lands in the first argument register.
//!
//! Like `riscv.zig`, it needs no imports at all.

const faayn = @import("faayn.zig");

pub const Call = faayn.Call;
pub const Watch = faayn.Watch;
pub const WatchAny = faayn.WatchAny;
pub const WatchSize = faayn.WatchSize;

// One entry point per arity, so a call passes exactly the arguments its number
// defines. The first argument doubles as the return value.

fn syscall1(number: Call, a0: u64) u64 {
    return asm volatile ("svc #0"
        : [ret] "={x0}" (-> u64),
        : [num] "{x8}" (@as(u64, @bitCast(@backingInt(number)))),
          [a0] "{x0}" (a0),
        : .{ .memory = true });
}

/// exit stops the machine, leaving `status` in `x0` for the host to read.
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

/// await1 blocks until `w.addr` differs from `w.belief`, then returns the value
/// it now holds. The environment reports the changed index; the value is read
/// back from the word, which the environment has updated.
pub fn await1(w: faayn.WatchAny) u64 {
    var watches = [_]faayn.WatchAny{w};
    _ = syscall1(Call.awaiting(1), @intFromPtr(&watches));
    return w.value();
}

/// await blocks until any of `addrs` changes, then returns the index of the
/// first changed entry. Every watch travels through guest memory at `addrs.ptr`.
pub fn await(addrs: []const faayn.WatchAny) u32 {
    if (addrs.len == 0) return 0;
    return @truncate(syscall1(Call.awaiting(addrs.len), @intFromPtr(addrs.ptr)));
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
