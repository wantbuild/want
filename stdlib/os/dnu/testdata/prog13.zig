//! prog13 is linuxemu as a scenario: a dnu program that hosts a Linux/RISC-V
//! binary and emulates its syscalls. It is loaded by `testinit`, which supplies
//! the capability, DynMem, and console services.
//!
//! The Linux guest is embedded in the program, so the scenario region only
//! needs to carry this ELF.

const std = @import("std");
const user = @import("dnu/user");
const linuxemu = @import("linuxemu");
const linux_guest = @import("linux_guest");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// req_queue_len and resp_queue_len size each thread's forwarded-ecall queue.
const req_queue_len: u32 = 16;
const resp_queue_len: u32 = 16;

fn main(init: user.Init) !void {
    var stderr = init.stderr;
    // The scenario has no tagged virtio-fs service; the emulator's Linux
    // guest runs with no mounted filesystem.
    var linux = linuxemu.Linux.init(
        init.caps orelse user.exit(0xee),
        init.io,
        init.alloc,
        if (stderr) |*w| w else null,
        null,
        .{
            .req_queue_len = req_queue_len,
            .resp_queue_len = resp_queue_len,
            .seed = linuxemu.seedFromIo(init.io),
        },
    );
    linux.run(linux_guest.elf, &.{"linuxprog"}, &.{"GOMAXPROCS=1"});
}

comptime {
    _ = &user.initIO;
    user.entrypoint(&main);
}
