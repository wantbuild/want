test {
    _ = @import("sys/root.zig");
    _ = @import("wantfs_test.zig");
    _ = @import("exec/root.zig");
    _ = @import("ui/ui.zig");
    _ = @import("main.zig");

    @import("std").testing.refAllDecls(@This());
}
