pub const VM = @import("vm.zig").VM;
pub const Prog = @import("vm.zig").Prog;
pub const IOHandler = @import("io.zig").IOHandler;
pub const InteractFn = @import("io.zig").InteractFn;
pub const accelerators = @import("accelerators.zig");
pub const checkProg = @import("checks.zig").checkProg;
pub const analyze = @import("checks.zig").analyze;
pub const Checks = @import("checks.zig");
pub const Context = @import("checks.zig").Context;
pub const Type = @import("checks.zig").Type;
pub const NodeInfo = @import("checks.zig").NodeInfo;

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
    _ = @import("vm_test.zig");
    _ = @import("checks_test.zig");
}
