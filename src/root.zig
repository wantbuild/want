const std = @import("std");
const Io = std.Io;

pub const Spore = @import("spore/root.zig");
pub const Exec = @import("exec/root.zig");
pub const System = @import("want/sys.zig").System;

pub fn printAnotherMessage(writer: *Io.Writer) Io.Writer.Error!void {
    try writer.print("Run `zig build test` to run the tests.\n", .{});
}

test "basic test" {
    try std.testing.expect(true);
}

test {
    _ = @import("spore/parser_test.zig");
    _ = @import("spore/print_test.zig");
    _ = @import("spore/mycelium_test.zig");
    _ = @import("spore/vm_test.zig");
}
