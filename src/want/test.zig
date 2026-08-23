const std = @import("std");
const sys_mod = @import("sys");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");

const sys = sys_mod;
const wasm = sys_mod.exec.wasm;

test "want-init runs on the wasm executor and logs top-level directories" {
    const alloc = std.testing.allocator;
    const wasm_bytes = @embedFile("embedded/want-init.wasm");

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(alloc, std.testing.io, tmp.dir);
    defer system.deinit();

    var mem_store = stores.Mem.init(alloc);
    defer mem_store.deinit();
    const wo = mem_store.wo();

    // Create a wantfs.Root with files under top-level directories
    var writer = wantfs.Writer.init(alloc, std.testing.io, wo);
    defer writer.deinit();
    try writer.putFile("docs/readme.md", 0o100644, "# Docs");
    try writer.putFile("src/main.zig", 0o100644, "pub fn main() void {}");
    const root = try writer.flush();

    const root_val = try zigcelium.makeAnyValue(wantfs.Root, std.testing.io, wo, root);
    const exec_task = wasm.Task{
        .wasm_binary = wasm_bytes,
        .input = root_val,
    };
    const input = try exec_task.toAnyValue(std.testing.io, wo);
    const op_name = try zigcelium.marshal([]const u8, std.testing.io, wo, "wasm.run");

    const task = sys.Task{
        .op_name = op_name,
        .input = input,
    };

    const spawned = try system.spawn(mem_store.ro(), task);
    const job = spawned[1];

    const res = try job.await();
    switch (res) {
        .ok => |val| {
            const out_root = try zigcelium.unwrapAnyValue(wantfs.Root, std.testing.io, alloc, mem_store.ro(), val);
            try std.testing.expectEqual(root.idx.item_count, out_root.idx.item_count);
        },
        .err => return error.JobFailed,
    }

    var log_buf: [64]u8 = undefined;
    const logged = try job.dir.readFile(std.testing.io, "log/want-init", &log_buf);
    try std.testing.expectEqualStrings("want-init started\n", logged);

    var stderr_buf: [64]u8 = undefined;
    const logged_stderr = try job.dir.readFile(std.testing.io, "log/stderr", &stderr_buf);
    try std.testing.expectEqualStrings("docs\nsrc\n", logged_stderr);
}
