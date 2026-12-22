//! linuxboot is the minimal static Linux program the boot benchmark hosts
//! under linuxemu: it writes one marker and exits, so the measured time is
//! dominated by booting dnu and linuxemu to the Linux user entry point.

const std = @import("std");

pub fn main() void {
    const msg = "linux up\n";
    _ = std.os.linux.write(1, msg.ptr, msg.len);
}
