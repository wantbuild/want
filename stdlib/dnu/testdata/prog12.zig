//! prog12 is the forwarded-ecall scenario. It makes an ordinary ecall, reads
//! the reply, and exits with a status that shows what it got back.
const std = @import("std");
const builtin = @import("builtin");
const user = @import("dnu/user");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// rawEcall is a plain ecall carrying an operation and one argument, on the
/// machine's own call instruction. The kernel forwards it to the parent, so the
/// call number is not a faayn count here.
fn rawEcall(op: u64, a0: u64) u64 {
    return switch (builtin.cpu.arch) {
        .riscv64 => asm volatile ("ecall"
            : [ret] "={x10}" (-> u64),
            : [op] "{x17}" (op),
              [a0] "{x10}" (a0),
            : .{ .memory = true }),
        .x86_64 => asm volatile ("syscall"
            : [ret] "={rax}" (-> u64),
            : [op] "{rax}" (op),
              [a0] "{rdi}" (a0),
            : .{ .rcx = true, .r11 = true, .memory = true }),
        .aarch64 => asm volatile ("svc #0"
            : [ret] "={x0}" (-> u64),
            : [op] "{x8}" (op),
              [a0] "{x0}" (a0),
            : .{ .memory = true }),
        else => @compileError("prog12: no ecall for " ++ @tagName(builtin.cpu.arch)),
    };
}

fn main(init: user.Init) !void {
    _ = init;
    const result = rawEcall(0x10, 0x20);
    user.exit(if (result == 0x30) 0x5a else 0xbad);
}

comptime {
    _ = &user.initIO;
    user.entrypoint(&main);
}
