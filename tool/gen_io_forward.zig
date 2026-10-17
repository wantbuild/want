const std = @import("std");

/// fixMangled rewrites @typeName's mangled names for anonymous std types
/// ("Io.Operation.Result__union_7") into the public declaration they mirror
/// ("Io.Operation.Result"), so the emitted signatures are valid source.
fn fixMangled(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    var cur = name;
    for ([_][]const u8{ "__union_", "__enum_" }) |suffix| {
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, cur, i, suffix)) |at| {
            var start = at;
            while (start > 0 and (std.ascii.isAlphanumeric(cur[start - 1]) or
                cur[start - 1] == '_' or cur[start - 1] == '.')) start -= 1;
            var end = at + suffix.len;
            while (end < cur.len and std.ascii.isDigit(cur[end])) end += 1;
            cur = try std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ cur[0..start], cur[start..at], cur[end..] });
            i = start + (at - start);
        }
    }
    return cur;
}

fn typeName(alloc: std.mem.Allocator, comptime T: type) ![]const u8 {
    return try fixMangled(alloc, @typeName(T));
}

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const struct_info = @typeInfo(std.Io.VTable).@"struct";

    var buf: [1 << 20]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    const w = &fw.interface;

    try w.writeAll(
        \\//! io_forward is a comptime-forwarding std.Io.VTable: every method calls
        \\//! the same method on the wrapped io's `base` field, rewriting the first
        \\//! (userdata) argument from the wrapper to the base's userdata. A wrapper
        \\//! type `T` used with Forward must have:
        \\//!
        \\//!   base: std.Io,
        \\//!   fn netConnectIp(self: *T, *const Io.net.IpAddress,
        \\//!       Io.net.IpAddress.ConnectOptions) Io.net.IpAddress.ConnectError!Io.net.Socket,
        \\//!
        \\//! The forwarders are generated from std.Io.VTable itself, so they stay in
        \\//! lockstep with std: if the vtable gains a field, `vtable` below fails to
        \\//! compile until the field is added. Do not hand-edit; regenerate and
        \\//! format with:
        \\//!
        \\//!   zig run tool/gen_io_forward.zig > src/exec/io/io_forward.zig
        \\//!   zig fmt src/exec/io/io_forward.zig
        \\
        \\const std = @import("std");
        \\const Io = std.Io;
        \\const mem = std.mem;
        \\const process = std.process;
        \\
        \\pub fn Forward(comptime T: type) type {
        \\    return struct {
        \\
    );

    inline for (struct_info.field_names, struct_info.field_types) |name, Ty| {
        const ptr_info = @typeInfo(Ty).pointer;
        const fn_info = @typeInfo(ptr_info.child).@"fn";
        if (comptime std.mem.eql(u8, name, "netConnectIp")) continue;
        try w.print("        fn fwd_{s}(", .{name});
        inline for (fn_info.param_types, fn_info.param_attrs, 0..) |p, attrs, i| {
            if (i != 0) try w.writeAll(", ");
            if (attrs.@"noalias") try w.writeAll("noalias ");
            try w.print("a{d}: {s}", .{ i, try typeName(alloc, p.?) });
        }
        try w.print(") {s} {{\n", .{try typeName(alloc, fn_info.return_type.?)});
        try w.writeAll("            const self: *T = @ptrCast(@alignCast(a0));\n");
        try w.print("            return self.base.vtable.{s}(self.base.userdata", .{name});
        for (1..fn_info.param_types.len) |i| {
            try w.print(", a{d}", .{i});
        }
        try w.writeAll(");\n        }\n\n");
    }

    try w.writeAll(
        \\        fn entry_netConnectIp(
        \\            a0: ?*anyopaque,
        \\            a1: *const Io.net.IpAddress,
        \\            a2: Io.net.IpAddress.ConnectOptions,
        \\        ) Io.net.IpAddress.ConnectError!Io.net.Socket {
        \\            const self: *T = @ptrCast(@alignCast(a0));
        \\            return T.netConnectIp(self, a1, a2);
        \\        }
        \\
        \\        pub const vtable: std.Io.VTable = .{
        \\
    );

    inline for (struct_info.field_names) |name| {
        if (comptime std.mem.eql(u8, name, "netConnectIp")) {
            try w.writeAll("            .netConnectIp = entry_netConnectIp,\n");
        } else {
            try w.print("            .{s} = fwd_{s},\n", .{ name, name });
        }
    }

    try w.writeAll(
        \\        };
        \\    };
        \\}
        \\
    );

    try fw.interface.flush();
}
