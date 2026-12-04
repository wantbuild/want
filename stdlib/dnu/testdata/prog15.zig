//! prog15 is linuxemu hosting a real Go program. The Go binary is built for
//! `linux/riscv64` and embedded, so the scenario is a full-sized Linux program
//! whose runtime exercises the emulator's mmap, scheduler, clock, signal, and
//! clone paths at startup. `testinit` gives this process a large DynMem heap,
//! and linuxemu gives that to Go.

const std = @import("std");
const user = @import("dnu/user");
const linuxemu = @import("linuxemu");
const go_guest = @import("go_guest");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// req_queue_len and resp_queue_len size each thread's forwarded-ecall queue.
const req_queue_len: u32 = 16;
const resp_queue_len: u32 = 16;

fn main(init: user.Init) !void {
    var stderr = init.stderr;
    var linux = linuxemu.Linux.init(
        init.caps orelse user.exit(0xee),
        init.io,
        init.alloc,
        if (stderr) |*w| w else null,
        init.fs,
        .{
            .req_queue_len = req_queue_len,
            .resp_queue_len = resp_queue_len,
            .seed = linuxemu.seedFromIo(init.io),
        },
    );
    linux.run(go_guest.elf, &.{"linuxprog"}, &.{"GOMAXPROCS=1"});
}

comptime {
    _ = &user.initIO;
    user.entrypoint(&main);
}
