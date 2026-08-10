test {
    _ = @import("exec/root.zig");
    _ = @import("exec/linux/shim_test.zig");
    _ = @import("exec/linux/spawn_test.zig");
    _ = @import("spore/root.zig");
    _ = @import("mvm");
    _ = @import("mycelium");
    _ = @import("wantfs_test.zig");
    _ = @import("ui/ui.zig");
    _ = @import("main.zig");
    _ = @import("sys/root.zig");
}
