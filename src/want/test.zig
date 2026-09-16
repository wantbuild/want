const std = @import("std");
const sys_mod = @import("sys");
const stores = @import("stores");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const spore = @import("spore");
const want = @import("want");
const want_stdlib = @import("stdlib");

const mvm = sys_mod.exec.mvm;

const sys = sys_mod;
const wasm = sys_mod.exec.wasm;

test "want stdlib is embedded and every .sp package parses" {
    const alloc = std.testing.allocator;

    // The embedding lives on the want module; check its JSON source resolves
    // a package the same way the loaders will.
    const want_stdlib_json = want_stdlib.json;
    try std.testing.expect(want_stdlib_json.len > 0);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, want_stdlib_json, .{});
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.ExpectedStdLibObject,
    };

    // The expected package set for bash.sp/execs.want + the build system.
    try std.testing.expect(obj.contains("build/build.sp"));
    try std.testing.expect(obj.contains("build/fs.sp"));
    try std.testing.expect(obj.contains("linux/linux.sp"));
    try std.testing.expect(obj.contains("docker/docker.sp"));
    try std.testing.expect(obj.contains("zig/zig.sp"));

    // Every embedded .sp package must parse cleanly.
    var parser = spore.Parser.init(std.heap.ArenaAllocator.init(alloc));
    defer parser.deinit();
    var sp_count: usize = 0;
    var it = obj.iterator();
    while (it.next()) |kv| {
        const path = kv.key_ptr.*;
        if (!std.mem.endsWith(u8, path, ".sp")) continue;
        sp_count += 1;
        const source = switch (kv.value_ptr.*) {
            .string => |s| s,
            else => continue,
        };
        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
        defer diags.deinit();
        _ = try parser.parseStr(source, &diags);
        if (diags.count() > 0) {
            std.debug.print("errors: {s}\n", .{path});
        }
        try std.testing.expectEqual(@as(usize, 0), diags.count());
    }
    // No stray non-.sp payload may hide in the embedded object.
    try std.testing.expectEqual(sp_count, obj.count());
}

test "want stdlib is importable from the want module via the spore Source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The want module exposes the embedding as a spore JSONSource; importing
    // a package through it is exactly the path `run` will use.
    const src = want.StdLib.source();
    const fs_files = try src.import(std.testing.io, alloc, "docker");
    // A dir listing can only grow as split files land in a package, so only
    // check a floor (and that the canonical file is present).
    try std.testing.expect(fs_files.len >= 1);
    try std.testing.expectEqualStrings("docker.sp", fs_files[0].name);

    const build_files = try src.import(std.testing.io, alloc, "build");
    try std.testing.expect(build_files.len >= 3);
    try std.testing.expectEqualStrings("build.sp", build_files[0].name);
    try std.testing.expectEqualStrings("download.sp", build_files[1].name);
    try std.testing.expectEqualStrings("fs.sp", build_files[2].name);
}

test "want stdlib packages compile cleanly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    // The want stdlib is the external source; the Builder appends the spore
    // stdlib (ns, bits, strings) automatically.
    const want_src = want.StdLib.source();
    var builder = spore.Builder.init(alloc, &.{want_src});
    defer builder.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();

    // docker, linux, and zig import build; a clean compile proves the FS type,
    // Task, spawn, pick, and the CSpec container shape all type-check.
    for ([_][]const u8{ "docker", "linux", "zig" }) |pkg| {
        const mod = builder.build(std.testing.io, store.ro(), store.wo(), pkg, &diags) catch |err| {
            if (diags.count() > 0) {
                const rendered = try diags.render(alloc);
                defer alloc.free(rendered);
                std.debug.print("{s} compile diagnostics:\n{s}\n", .{ pkg, rendered });
            }
            return err;
        };
        _ = mod;
    }
}

test "assembleCtx interns the well-known build-context ports" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys_mod.System.init(alloc, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const ns = try want.assembleCtx(std.testing.io, &system, rw.wo());

    const entries = try zigcelium.unmarshal([]mvm.NSEntry, alloc, std.testing.io, rw.ro(), ns);
    defer alloc.free(entries);

    try std.testing.expectEqual(@as(usize, 6), entries.len);

    const exp = [_]struct { key: []const u8, tag: std.meta.Tag(sys_mod.Post) }{
        .{ .key = "sys", .tag = .sys },
        .{ .key = "stdin", .tag = .stdin },
        .{ .key = "stdout", .tag = .stdout },
        .{ .key = "stderr", .tag = .stderr },
        .{ .key = "cwd", .tag = .host_rw },
        .{ .key = "devnull", .tag = .host_rw },
    };

    var tokens = std.AutoHashMap(u256, void).init(alloc);
    defer tokens.deinit();
    for (entries, 0..) |e, i| {
        var key_buf: [32]u8 = undefined;
        const key_len = try myc.readString(std.testing.io, rw.ro(), e.key, &key_buf);
        try std.testing.expectEqualStrings(exp[i].key, key_buf[0..key_len]);

        const port = try zigcelium.unwrapAnyValue(myc.Port(void, void), std.testing.io, alloc, rw.ro(), e.value);
        const got = system.get_port(port) orelse return error.UnknownPort;
        try std.testing.expect(std.meta.activeTag(got) == exp[i].tag);

        // The sys port is the canonical token 0; every token is unique.
        if (exp[i].tag == .sys) {
            try std.testing.expectEqual(@as(u256, 0), port.token);
        } else {
            try std.testing.expect(port.token != 0);
        }
        try std.testing.expect(tokens.get(port.token) == null);
        try tokens.put(port.token, {});

        // The cwd port binds the absolute path of the test's working directory.
        if (exp[i].tag == .host_rw) {
            try std.testing.expect(std.fs.path.isAbsolute(got.host_rw));
        }
    }
}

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

    const io = std.testing.io;
    // Create a wantfs.Root with files under top-level directories
    var writer = wantfs.Writer.init(alloc, wo);
    defer writer.deinit();
    try writer.putFile(io, "docs/readme.md", 0o100644, "# Docs");
    try writer.putFile(io, "src/main.zig", 0o100644, "pub fn main() void {}");
    const root = try writer.flush(io);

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

test "build/bash.sp compiles against the want stdlib" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    const want_src = want.StdLib.source();

    // The live build/bash.sp is the `want run build/bash.sp` target; read it
    // straight off disk (the writeFiles cache does not track .sp inputs, so
    // tests use the live file instead of the embedded stdlib).
    const src = try std.Io.Dir.cwd().openDir(std.testing.io, ".", .{ .iterate = true });
    defer src.close(std.testing.io);
    const data = try src.readFileAlloc(std.testing.io, "build/bash.sp", alloc, .unlimited);
    defer alloc.free(data);

    const io = std.testing.io;
    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "build/bash.sp", 0o100644, data);
    const root = try w.flush(io);

    var wf = try alloc.create(spore.WantFSSource);
    wf.* = spore.WantFSSource.init(store.ro(), root);

    var builder = spore.Builder.init(alloc, &.{ want_src, wf.source() });
    defer builder.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const mod = builder.build(std.testing.io, store.ro(), store.wo(), "build/bash.sp", &diags) catch |err| {
        if (diags.count() > 0) {
            const rendered = try diags.render(alloc);
            defer alloc.free(rendered);
            std.debug.print("bash.sp compile diagnostics:\n{s}\n", .{rendered});
        }
        return err;
    };
    // A clean compile means main resolved (the module exposes an entrypoint).
    _ = try mod.main(std.testing.io, std.testing.allocator, store.ro());
}

test "build/zig-watch.sp compiles against the want stdlib" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    const want_src = want.StdLib.source();

    // The live build/zig-watch.sp is the `want run build/zig-watch.sp`
    // target; read it straight off disk (the writeFiles cache does not track
    // .sp inputs, so tests use the live file instead of the embedded stdlib).
    const src = try std.Io.Dir.cwd().openDir(std.testing.io, ".", .{ .iterate = true });
    defer src.close(std.testing.io);
    const data = try src.readFileAlloc(std.testing.io, "build/zig-watch.sp", alloc, .unlimited);
    defer alloc.free(data);

    const io = std.testing.io;
    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "build/zig-watch.sp", 0o100644, data);
    const root = try w.flush(io);

    var wf = try alloc.create(spore.WantFSSource);
    wf.* = spore.WantFSSource.init(store.ro(), root);

    var builder = spore.Builder.init(alloc, &.{ want_src, wf.source() });
    defer builder.deinit();

    var diag_arena = std.heap.ArenaAllocator.init(alloc);
    defer diag_arena.deinit();
    var diags = spore.Diagnostics.init(diag_arena);
    defer diags.deinit();
    const mod = builder.build(io, store.ro(), store.wo(), "build/zig-watch.sp", &diags) catch |err| {
        if (diags.count() > 0) {
            const rendered = try diags.render(alloc);
            defer alloc.free(rendered);
            std.debug.print("zig-watch.sp compile diagnostics:\n{s}\n", .{rendered});
        }
        return err;
    };
    // A clean compile means main resolved (the module exposes an entrypoint).
    _ = try mod.main(std.testing.io, std.testing.allocator, store.ro());
}
