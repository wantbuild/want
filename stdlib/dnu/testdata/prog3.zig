//! prog3 asks the clock service directly, through `svc.time`. It reads the
//! time, sleeps until a deadline a thousand nanoseconds later, and exits with
//! the time it woke at.

const std = @import("std");
const user = @import("dnu/user");
const svc = @import("dnu/svc");

// The `std.Io` implementation is built on `std.Io.failing`, which reaches
// `std.heap`, so a bare-metal guest has to state its page size.
pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn main(init: user.Init) !void {
    // The service pipe is the whole transport: two requests fit at once, which
    // is all a program that waits for one answer at a time needs.
    // The parent's Config names the clock pipe.
    const queue = init.config.?.time_queue orelse user.exit(0xee);
    var ask = try svc.time.proto.FixedClient(2).init(queue);
    var client = svc.time.Client.init(ask.service());

    const t0 = try client.now(init.io);
    const woke = try client.sleepUntil(init.io, t0 + 1000);
    user.exit(woke);
}

comptime {
    user.entrypoint(&main);
}
