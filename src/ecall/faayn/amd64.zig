//! amd64 is the guest side of the futex-only ABI on x86-64: the same call set
//! as `riscv.zig`, bound to a different trap.
//!
//! This machine has one user-mode trap an environment can take over: `syscall`.
//! It reads the call number from `rax`, the arguments from `rdi`, `rsi`, `rdx`,
//! `r10`, `r8`, and `r9` (`rcx` carries the return address, so it cannot hold an
//! argument), and leaves the result in `rax`. The instruction also writes the
//! return address to `rcx` and the flags to `r11`, so those are clobbered.
//!
//! Note that the *numbers* are this ABI's signed counts (`0` exits, `+n` awaits
//! n watches, `-n` wakes n waiters), not Linux's, which shares the `syscall`
//! instruction but numbers its calls differently. These wrappers therefore
//! belong to a hart whose trap is serviced by the rvm environment; on Linux
//! they would read `0` as `read`.
//!
//! Like `riscv.zig`, it needs no imports at all.

const faayn = @import("faayn.zig");

pub const Call = faayn.Call;
pub const Watch = faayn.Watch;
pub const WatchAny = faayn.WatchAny;
pub const WatchSize = faayn.WatchSize;

// One entry point per arity, so a call passes exactly the arguments its number
// defines. `syscall` returns in `rax` and clobbers `rcx`/`r11` no matter how
// many arguments are given.

fn syscall1(number: Call, a0: u64) u64 {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> u64),
        : [num] "{rax}" (@as(u64, @bitCast(@backingInt(number)))),
          [a0] "{rdi}" (a0),
        : .{ .rcx = true, .r11 = true, .memory = true });
}

/// exit stops the machine, leaving `status` in `rax` for the host to read.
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
