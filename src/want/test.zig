const std = @import("std");
const sys_mod = @import("sys");
const stores = @import("stores");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const spore = @import("spore");
const want = @import("want");
const want_stdlib = @import("stdlib");
const myccanon = @import("myccanon");
const mvm_root = @import("mvm");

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

    // Every embedded .sp package must parse cleanly. Non-.sp files (future
    // Go/helper sources) are allowed in the embedded object.
    var parser = spore.Parser.init(std.heap.ArenaAllocator.init(alloc));
    defer parser.deinit();
    var it = obj.iterator();
    while (it.next()) |kv| {
        const path = kv.key_ptr.*;
        if (!std.mem.endsWith(u8, path, ".sp")) continue;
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
    const want_src = want.stdLibSource();
    var builder = try spore.Builder.init(alloc, &.{want_src});
    defer builder.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();

    // docker, linux, and zig import build; a clean compile proves the FS type,
    // Task, spawn, pick, and the CSpec container shape all type-check.
    for ([_][]const u8{ "want:docker", "want:linux", "want:zig", "want:podman" }) |pkg| {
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

/// resolveStdlibType compiles `pkg` against the want stdlib and returns the
/// AnyType descriptor bound to `name`.
fn resolveStdlibType(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, pkg: []const u8, name: []const u8) !myc.AnyType {
    const want_src = want.stdLibSource();
    var builder = try spore.Builder.init(alloc, &.{want_src});
    defer builder.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const mod = try builder.build(io, ro, wo, pkg, &diags);
    const av = (try myccanon.nsGet(io, alloc, ro, mod.ns, name)) orelse return error.NoSuchType;
    return try myc.load(myc.AnyType, io, ro, .{ .cid = av.ref.cid });
}

fn expectSameAnyType(a: myc.AnyType, b: myc.AnyType) !void {
    try std.testing.expectEqual(a.type2, b.type2);
    try std.testing.expectEqual(a.ref.cid, b.ref.cid);
}

test "want stdlib Struct/TaggedUnion types match the annotated host types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const io = std.testing.io;
    const ro = store.ro();
    const wo = store.wo();

    // Every executor boundary now annotates all nested structs/unions, so the
    // spore stdlib must declare the same shapes or the host's unwrapAnyValue
    // (which compares content-addressed descriptors) would reject them.

    // wantfs.Segment, reached as a task input (linux.cspawn Init.memfd) and as a
    // result (download.*, want.pick, wasm.run).
    const fs_at = try resolveStdlibType(io, alloc, ro, wo, "want:build", "FS");
    const host_fs = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(wantfs.Segment),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(fs_at, host_fs);

    // linux.cspawn's CSpawnTask, including its nested Init/Mount/MountSrc/
    // Input/Output Structs and TaggedUnions.
    const cspec_at = try resolveStdlibType(io, alloc, ro, wo, "want:linux", "CSpec");
    const host_cspec = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(sys_mod.exec.linux.CSpawnTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(cspec_at, host_cspec);

    // linux.cspawn's CSpawnResult, the result spore reads back from a run.
    const csresult_at = try resolveStdlibType(io, alloc, ro, wo, "want:linux", "CSpawnResult");
    const host_csresult = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(sys_mod.exec.linux.CSpawnResult),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(csresult_at, host_csresult);

    // download.ArchiveFormat, an Enum Distinct over a 1-bit base.
    const arch_at = try resolveStdlibType(io, alloc, ro, wo, "want:build", "ArchiveFormat");
    const host_arch = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(sys_mod.exec.download.ArchiveFormat),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(arch_at, host_arch);

    // download.TreeTask now carries the ArchiveFormat enum.
    const tree_at = try resolveStdlibType(io, alloc, ro, wo, "want:build", "TreeTask");
    const host_tree = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(sys_mod.exec.download.TreeTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(tree_at, host_tree);

    // want.place's PlaceTask: a list of {name, single-file FS}, constructed
    // by spore and unwrapped by the host want.place op.
    const place_at = try resolveStdlibType(io, alloc, ro, wo, "want:build", "PlaceTask");
    const host_place = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(sys_mod.exec.want_exec.PlaceTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(place_at, host_place);

    // want.filterPaths's FilterPathsTask: the FS to filter plus a
    // build/paths Set (the host's PathSpec).
    const filter_at = try resolveStdlibType(io, alloc, ro, wo, "want:build", "FilterPathsTask");
    const host_filter = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(sys_mod.exec.want_exec.FilterPathsTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(filter_at, host_filter);

    // build.Ctx: the Struct a target's do proc runs against, carrying the
    // typed jobs port and the input tree. The host marshals want_exec.BuildCtx
    // as the mvm.run env, so the two descriptors must be byte-identical.
    const ctx_at = try resolveStdlibType(io, alloc, ro, wo, "want:build", "Ctx");
    const host_ctx = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(sys_mod.exec.want_exec.BuildCtx),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(ctx_at, host_ctx);

    // download.DownloadCtx: the Struct a download.checked callback runs
    // against, carrying the internet capability port and the jobs port.
    const dctx_at = try resolveStdlibType(io, alloc, ro, wo, "want:build", "DownloadCtx");
    const host_dctx = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(sys_mod.exec.download.DownloadCtx),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(dctx_at, host_dctx);

    // download.CheckedTask: the download.checked input. Its fs Proc takes
    // Product[DownloadCtx, AnyValue] and returns an FS, and the task carries
    // the opaque input AnyValue plus the pinned checksum.
    const ctask_at = try resolveStdlibType(io, alloc, ro, wo, "want:build", "CheckedTask");
    const host_ctask = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(sys_mod.exec.download.CheckedTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(ctask_at, host_ctask);

    // The JobCtx port's motor/sensor TaggedUnions (and their nested
    // JobState/JobResult). The spore side constructs the motor from these
    // shapes and the host unwrapAnyValue descriptor-checks it.
    const req_at = try resolveStdlibType(io, alloc, ro, wo, "want:build", "JobReq");
    const host_req = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(mvm.JobReq),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(req_at, host_req);

    const resp_at = try resolveStdlibType(io, alloc, ro, wo, "want:build", "JobResp");
    const host_resp = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(mvm.JobResp),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(resp_at, host_resp);

    const state_at = try resolveStdlibType(io, alloc, ro, wo, "want:build", "JobState");
    const host_state = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(mvm.JobState),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(state_at, host_state);

    const result_at = try resolveStdlibType(io, alloc, ro, wo, "want:build", "JobResult");
    const host_result = try zigcelium.deriveAnyType(
        sys_mod.exec.task_marshaller.typeOfMarshal(mvm.JobResult),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(result_at, host_result);
}

test "want stdlib ctxPort extracts the Maybe payload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const io = std.testing.io;
    const ro = store.ro();
    const wo = store.wo();

    // A program that reaches through the want stdlib's sys.ctxPort, the
    // helper that pulls a port out of a system context's Maybe-wrapped
    // namespace entries. Regression: ctxPort read field 0, which stopped being
    // the payload when `Maybe` became (TaggedUnion {nothing, just}); the
    // program then unwrapped a zero-width value and the VM rejected it.
    const src =
        \\sys = (#import "want:sys")
        \\\(ctx: sys.Ctx) (#Port Unit Unit) { (sys.ctxPort ctx "stdout") }
    ;
    var json: std.Io.Writer.Allocating = .init(alloc);
    defer json.deinit();
    try json.writer.writeAll("{");
    try std.json.Stringify.value("app/app.sp", .{}, &json.writer);
    try json.writer.writeByte(':');
    try std.json.Stringify.value(src, .{}, &json.writer);
    try json.writer.writeByte('}');
    const app = spore.JSONSource.init(try json.toOwnedSlice());

    const want_src = want.stdLibSource();
    var builder = try spore.Builder.init(alloc, &.{ app.source(), want_src });
    defer builder.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const mod = builder.build(io, ro, wo, "app", &diags) catch |err| {
        if (diags.count() > 0) {
            const rendered = try diags.render(alloc);
            defer alloc.free(rendered);
            std.debug.print("ctxPort compile diagnostics:\n{s}\n", .{rendered});
        }
        return err;
    };
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    const entry = try mod.main(io, alloc, ro);

    // A context ns whose `stdout` entry wraps a Port token, the shape
    // assembleCtx builds: a Maybe.just of the AnyValue-wrapped Port.
    const Port = myc.Port(void, void);
    const port = Port{ .token = 0x5A5A };
    var entries = [_]mvm.NSEntry{.{
        .key = try myc.String.init(io, wo, "stdout"),
        .value = try myc.AnyValue.init(Port, io, wo, port),
    }};
    const ns = try mvm.ns_marshaller.marshal([]mvm.NSEntry, io, wo, entries[0..]);
    const input = try zigcelium.makeAnyValue(mvm.NS, io, wo, ns);

    const prog = try myc.load(myc.AnyProg, io, ro, .{ .cid = entry.ref.cid });
    const proc = myc.Proc(myc.AnyValue, myc.AnyValue){ .prog = prog };
    const result = try mvm_root.doApply(myc.AnyValue, myc.AnyValue, io, alloc, ro, wo, proc, input);

    const want_port = try myc.AnyValue.init(Port, io, wo, port);
    try std.testing.expectEqual(want_port._type.type2.code, result._type.type2.code);
    try std.testing.expectEqual(want_port._type.ref.cid, result._type.ref.cid);
    try std.testing.expectEqual(want_port.ref.cid, result.ref.cid);
}

test "assembleCtx sys port descriptor matches the spore (Port JobReq JobResp)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const io = std.testing.io;
    const ro = store.ro();
    const wo = store.wo();

    // A program that yields the AnyType descriptor the spore stdlib names for
    // the sys (JobCtx) port. build.jobPort unwraps the sys context entry with
    // (Port JobReq JobResp), and AnyValue unwrap checks that descriptor, so the
    // host's assembleCtx entry must carry a byte-identical descriptor.
    const src =
        \\build = (#import "want:build")
        \\\(ctx: build.Ctx) AnyType { (#anyType (#Port build.JobReq build.JobResp)) }
    ;
    var json: std.Io.Writer.Allocating = .init(alloc);
    defer json.deinit();
    try json.writer.writeAll("{");
    try std.json.Stringify.value("app/app.sp", .{}, &json.writer);
    try json.writer.writeByte(':');
    try std.json.Stringify.value(src, .{}, &json.writer);
    try json.writer.writeByte('}');
    const app = spore.JSONSource.init(try json.toOwnedSlice());

    const want_src = want.stdLibSource();
    var builder = try spore.Builder.init(alloc, &.{ app.source(), want_src });
    defer builder.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const mod = builder.build(io, ro, wo, "app", &diags) catch |err| {
        if (diags.count() > 0) {
            const rendered = try diags.render(alloc);
            defer alloc.free(rendered);
            std.debug.print("sys port descriptor compile diagnostics:\n{s}\n", .{rendered});
        }
        return err;
    };
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    const entry = try mod.main(io, alloc, ro);

    const sys_av = try sys_mod.exec.sysPortAnyValue(io, wo, .{ .token = 0x1234 });
    var entries = [_]mvm.NSEntry{.{
        .key = try myc.String.init(io, wo, "sys"),
        .value = sys_av,
    }};
    const ns = try mvm.ns_marshaller.marshal([]mvm.NSEntry, io, wo, entries[0..]);
    const input = try zigcelium.makeAnyValue(mvm.NS, io, wo, ns);

    const prog = try myc.load(myc.AnyProg, io, ro, .{ .cid = entry.ref.cid });
    const proc = myc.Proc(myc.AnyValue, myc.AnyValue){ .prog = prog };
    const result = try mvm_root.doApply(myc.AnyValue, myc.AnyValue, io, alloc, ro, wo, proc, input);

    // The result's Ref points at a 36-byte AnyType cell: the spore-side
    // descriptor. Compare it to the host's sys port descriptor.
    var buf: [36]u8 = undefined;
    const n = try ro.get(io, result.ref.cid, &buf);
    try std.testing.expectEqual(@as(usize, 36), n);
    var got: myc.AnyType = undefined;
    @memcpy(std.mem.asBytes(&got)[0..36], &buf);
    try std.testing.expectEqual(sys_av._type.type2.code, got.type2.code);
    try std.testing.expectEqual(sys_av._type.ref.cid, got.ref.cid);
}

test "assembleCtx interns the well-known build-context ports" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys_mod.System.init(alloc, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const ns = try want.assembleCtx(std.testing.io, &system, rw.wo(), null);

    const entries = try myccanon.nsList(std.testing.io, rw.ro(), alloc, ns);
    defer alloc.free(entries);

    try std.testing.expectEqual(@as(usize, 6), entries.len);

    const exp = [_]struct { key: []const u8, tag: std.meta.Tag(sys_mod.Capability) }{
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

        var port = myc.Port(void, void){ .token = 0 };
        if (std.mem.eql(u8, exp[i].key, "sys")) {
            // The sys entry carries the canonical (Port JobReq JobResp)
            // descriptor, so it does not unwrap as Port(void, void). Read its
            // token directly; the descriptor's own match is exercised by the
            // spore jobPort tests.
            var buf: [32]u8 = undefined;
            const n = try rw.ro().get(std.testing.io, e.value.ref.cid, &buf);
            try std.testing.expectEqual(@as(usize, 32), n);
            @memcpy(std.mem.asBytes(&port.token), &buf);
        } else {
            port = try zigcelium.unwrapAnyValue(myc.Port(void, void), std.testing.io, alloc, rw.ro(), e.value);
        }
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
    // Create a wantfs.Segment with files under top-level directories
    var writer = wantfs.Writer.init(alloc, wo);
    defer writer.deinit();
    try writer.putFile(io, "docs/readme.md", 0o100644, "# Docs");
    try writer.putFile(io, "src/main.zig", 0o100644, "pub fn main() void {}");
    const seg = try writer.flush(io);

    const seg_val = try sys_mod.exec.task_marshaller.makeAnyValue(wantfs.Segment, std.testing.io, wo, seg);
    const exec_task = wasm.Task{
        .wasm_binary = wasm_bytes,
        .input = seg_val,
    };
    const input = try exec_task.toAnyValue(std.testing.io, wo);
    const op_name = try zigcelium.marshal([]const u8, std.testing.io, wo, "wasm.run");

    const task = sys.Task{
        .op_name = op_name,
        .input = input,
    };

    const spawned = try system.spawn(mem_store.ro(), task, try sys.systemLimit());
    const job = spawned[1];

    const res = try job.await();
    switch (res) {
        .ok => |val| {
            const out_seg = try sys_mod.exec.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, alloc, mem_store.ro(), val);
            try std.testing.expectEqual(seg.idx.item_count, out_seg.idx.item_count);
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

test "tool/bash.sp compiles against the want stdlib" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    const want_src = want.stdLibSource();

    // The live tool/bash.sp is the `want run tool/bash.sp` target; read it
    // straight off disk (the writeFiles cache does not track .sp inputs, so
    // tests use the live file instead of the embedded stdlib).
    const src = try std.Io.Dir.cwd().openDir(std.testing.io, ".", .{ .iterate = true });
    defer src.close(std.testing.io);
    const data = try src.readFileAlloc(std.testing.io, "tool/bash.sp", alloc, .unlimited);
    defer alloc.free(data);

    const io = std.testing.io;
    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "tool/bash.sp", 0o100644, data);
    const root = try w.flush(io);

    var wf = try alloc.create(spore.WantFSSource);
    wf.* = spore.WantFSSource.init(store.ro(), root);

    var builder = try spore.Builder.init(alloc, &.{ want_src, wf.source() });
    defer builder.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const mod = builder.build(std.testing.io, store.ro(), store.wo(), "tool/bash.sp", &diags) catch |err| {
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

test "tool/net-demo.sp compiles against the want stdlib" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    const want_src = want.stdLibSource();

    // The live tool/net-demo.sp is the `want run --net tool/net-demo.sp`
    // target; read it straight off disk (the writeFiles cache does not track
    // .sp inputs, so tests use the live file instead of the embedded stdlib).
    const src = try std.Io.Dir.cwd().openDir(std.testing.io, ".", .{ .iterate = true });
    defer src.close(std.testing.io);
    const data = try src.readFileAlloc(std.testing.io, "tool/net-demo.sp", alloc, .unlimited);
    defer alloc.free(data);

    const io = std.testing.io;
    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "tool/net-demo.sp", 0o100644, data);
    const root = try w.flush(io);

    var wf = try alloc.create(spore.WantFSSource);
    wf.* = spore.WantFSSource.init(store.ro(), root);

    var builder = try spore.Builder.init(alloc, &.{ want_src, wf.source() });
    defer builder.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const mod = builder.build(std.testing.io, store.ro(), store.wo(), "tool/net-demo.sp", &diags) catch |err| {
        if (diags.count() > 0) {
            const rendered = try diags.render(alloc);
            defer alloc.free(rendered);
            std.debug.print("net-demo.sp compile diagnostics:\n{s}\n", .{rendered});
        }
        return err;
    };
    // A clean compile means main resolved (the module exposes an entrypoint).
    _ = try mod.main(std.testing.io, std.testing.allocator, store.ro());
}

test "tool/zig-watch.sp compiles against the want stdlib" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    const want_src = want.stdLibSource();

    // The live tool/zig-watch.sp is the `want run tool/zig-watch.sp`
    // target; read it straight off disk (the writeFiles cache does not track
    // .sp inputs, so tests use the live file instead of the embedded stdlib).
    const src = try std.Io.Dir.cwd().openDir(std.testing.io, ".", .{ .iterate = true });
    defer src.close(std.testing.io);
    const data = try src.readFileAlloc(std.testing.io, "tool/zig-watch.sp", alloc, .unlimited);
    defer alloc.free(data);

    const io = std.testing.io;
    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "tool/zig-watch.sp", 0o100644, data);
    const root = try w.flush(io);

    var wf = try alloc.create(spore.WantFSSource);
    wf.* = spore.WantFSSource.init(store.ro(), root);

    var builder = try spore.Builder.init(alloc, &.{ want_src, wf.source() });
    defer builder.deinit();

    var diag_arena = std.heap.ArenaAllocator.init(alloc);
    defer diag_arena.deinit();
    var diags = spore.Diagnostics.init(diag_arena);
    defer diags.deinit();
    const mod = builder.build(io, store.ro(), store.wo(), "tool/zig-watch.sp", &diags) catch |err| {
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

test "module config parses the root WANT via spore evalScript" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // The marshaled type must be a Distinct (annotated Struct); that is what
    // lets the config script address fields by name.
    comptime {
        const MT = zigcelium.marshallerOf(want.ModuleConfig).typeOfMarshal(want.ModuleConfig);
        if (!@hasDecl(MT, "is_distinct")) @compileError("ModuleConfig must marshal as an annotated Distinct");
    }

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    // The script's final table is name-keyed: ModuleConfig marshals as an
    // annotated Distinct Struct.
    var cfg = try want.ModuleConfig.parse(io, alloc, store.wo(), "{.vcs = \"git\"}\n", null);
    defer cfg.deinit(alloc);

    try std.testing.expectEqualStrings("git", cfg.vcs);
}

test "Module.load parses the root WANT and filters planning files" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "WANT", 0o100644, "{.vcs = \"git\"}\n");
    try w.putFile(io, "build/app.want", 0o100644, "1\n");
    try w.putFile(io, "src/main.zig", 0o100644, "pub fn main() void {}");
    try w.putFile(io, "src/util/util.sp", 0o100644, "x = 1\n");
    const root = try w.flush(io);

    var mod = try want.Module.load(io, alloc, store.rw(), root, null);
    defer mod.modcfg.deinit(alloc);

    try std.testing.expectEqualStrings("git", mod.modcfg.vcs);

    // cfgfs keeps only the .want/.wants files: the root WANT is not a .want
    // file, and plain sources are excluded.
    var it = try wantfs.Iter.init(io, alloc, store.ro(), mod.cfgfs, .{});
    defer it.deinit();
    var info_count: usize = 0;
    while (try it.next(io)) |entry| {
        try std.testing.expectEqualStrings("build/app.want", entry.key.path);
        if (entry.key.end_at == 0) info_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), info_count);

    // plansrc keeps only the importable .sp sources: the .want file and the
    // .zig source are not importable, so they are excluded. That is what lets
    // an unrelated edit keep the cached plan (the op is keyed on plansrc).
    var pit = try wantfs.Iter.init(io, alloc, store.ro(), mod.plansrc, .{});
    defer pit.deinit();
    var plan_count: usize = 0;
    while (try pit.next(io)) |entry| {
        try std.testing.expectEqualStrings("src/util/util.sp", entry.key.path);
        if (entry.key.end_at == 0) plan_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), plan_count);
}

test "Module.load reports NotAModule when WANT is missing" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "src/main.zig", 0o100644, "pub fn main() void {}");
    const root = try w.flush(io);
    try std.testing.expectError(error.NotAModule, want.Module.load(io, alloc, store.rw(), root, null));
}

test "Module.load reports InvalidModuleConfig with diagnostics for a bad WANT" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();

    // The legacy named-key config shape (deps/vcs) does not parse against the
    // current positional schema.
    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "WANT", 0o100644, "{deps: {}, vcs: \"git\"}\n");
    const root = try w.flush(io);

    try std.testing.expectError(error.InvalidModuleConfig, want.Module.load(io, alloc, store.rw(), root, &diags));
    try std.testing.expect(diags.count() > 0);

    // The diagnostics render against the source with line/column positions.
    const data = try wantfs.readFileAlloc(io, alloc, store.ro(), root, want.MODULE_CONFIG_PATH);
    defer alloc.free(data);
    const rendered = try want.renderDiags(alloc, data, &diags);
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.startsWith(u8, rendered, "WANT:1:"));
}

test "planFromWire converts specs into PathSets" {
    const alloc = std.testing.allocator;

    const zero_proc = sys_mod.exec.want_exec.Work{
        .prog = std.mem.zeroes(myc.AnyProg),
    };
    const wire_plan = sys_mod.exec.want_exec.Plan{ .targets = &.{
        .{
            .input = &.{ .{ .unit = "build.zig" }, .{ .prefix = "src/" } },
            .output = &.{.{ .suffix = ".out.txt" }},
            .src = "build/app.want",
            .root = "build",
            .unit = 1,
            .do = zero_proc,
        },
        .{ .input = &.{}, .output = &.{}, .src = "gen.wants", .root = "", .unit = 0, .do = zero_proc },
    } };

    var plan = try want.planFromWire(alloc, wire_plan);
    defer plan.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), plan.targets.len);
    // Each input spec becomes a PathSet of the same shape.
    try std.testing.expect(plan.targets[0].input.len == 2);
    try std.testing.expect(plan.targets[0].input[0].contains("build.zig"));
    try std.testing.expect(!plan.targets[0].input[0].contains("other"));
    try std.testing.expect(plan.targets[0].input[1].contains("src/foo"));
    // The target's provenance and unit flag are carried over.
    try std.testing.expectEqualStrings("build/app.want", plan.targets[0].src);
    try std.testing.expectEqual(@as(u1, 1), plan.targets[0].unit);
    try std.testing.expectEqual(@as(u1, 0), plan.targets[1].unit);
    // The output specs and root are carried over as PathSets of the same
    // shape: a suffix spec matches by filename suffix.
    try std.testing.expectEqual(@as(usize, 1), plan.targets[0].output.len);
    try std.testing.expect(plan.targets[0].output[0].contains("gen.out.txt"));
    try std.testing.expect(!plan.targets[0].output[0].contains("gen.out"));
    try std.testing.expectEqualStrings("build", plan.targets[0].root);
    // A target with no inputs reads nothing.
    try std.testing.expectEqual(@as(usize, 0), plan.targets[1].input.len);
    try std.testing.expectEqual(@as(usize, 0), plan.targets[1].output.len);
    try std.testing.expectEqualStrings("", plan.targets[1].root);
    // The do Proc is carried over as-is.
    try std.testing.expectEqual(false, plan.targets[0].do.prog.has_data);
}

// planFixture is a test module inside a fresh System: `files` are written
// into the system store, the module is loaded from them, and the embedded
// want stdlib is rendered into the same store (the store the plan op reads
// the module's trees from).
const PlanFixture = struct {
    tmp: std.testing.TmpDir,
    system: sys_mod.System,
    mod: want.Module,
    stdlib: wantfs.Segment,

    fn deinit(self: *PlanFixture, alloc: std.mem.Allocator) void {
        self.mod.modcfg.deinit(alloc);
        self.system.deinit();
        self.tmp.cleanup();
    }

    fn init(alloc: std.mem.Allocator, files: []const struct { path: []const u8, data: []const u8 }) !PlanFixture {
        var self: PlanFixture = undefined;
        errdefer self.tmp.cleanup();
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer self.system.deinit();
        self.system = try sys_mod.System.init(alloc, std.testing.io, self.tmp.dir);
        const rw = self.system.fsstore.rw();
        const wo = rw.wo();

        var w = wantfs.Writer.init(alloc, wo);
        defer w.deinit();
        for (files) |f| try w.putFile(std.testing.io, f.path, 0o100644, f.data);
        const root = try w.flush(std.testing.io);

        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
        defer diags.deinit();
        errdefer self.mod.modcfg.deinit(alloc);
        self.mod = try want.Module.load(std.testing.io, alloc, rw, root, &diags);

        self.stdlib = try want.wantStdLibRoot(alloc, std.testing.io, wo);
        return self;
    }
};

// unitSnippet is a minimal .want file body: no inputs and an inert do proc.
const planUnitSnippet =
    \\ns = (#import "core:ns")
    \\.input = []
    \\.do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }
    \\
;

test "plan validates a module and describes its targets" {
    const alloc = std.testing.allocator;
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.vcs = \"git\"}" },
        .{ .path = "gen.wants", .data =
        \\paths = (#import "want:build/paths")
        \\ns = (#import "core:ns")
        \\.targets = [{.input = [] .output = [(paths.unit "out.txt")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }}]
        \\
        },
        .{ .path = "hello.txt.want", .data = planUnitSnippet },
    });
    defer f.deinit(alloc);

    var plan = try want.plan(&f.system, f.system.fsstore.rw(), f.mod, f.stdlib);
    defer plan.deinit(alloc);

    // One target per planning file, in path order.
    try std.testing.expectEqual(@as(usize, 2), plan.targets.len);
    // The multi file's target: provenance, root, and declared output.
    try std.testing.expectEqualStrings("gen.wants", plan.targets[0].src);
    try std.testing.expectEqualStrings("", plan.targets[0].root);
    try std.testing.expectEqual(@as(usize, 1), plan.targets[0].output.len);
    try std.testing.expect(plan.targets[0].output[0].contains("out.txt"));
    // The unit file's target: the derived output path hello.txt, rooted at
    // the module root.
    try std.testing.expectEqualStrings("hello.txt.want", plan.targets[1].src);
    try std.testing.expectEqualStrings("", plan.targets[1].root);
    try std.testing.expectEqual(@as(usize, 1), plan.targets[1].output.len);
    try std.testing.expect(plan.targets[1].output[0].contains("hello.txt"));
}

test "plan resolves a planning file's unqualified module import" {
    const alloc = std.testing.allocator;

    // A planning file is an ordinary member of the module source, so it can
    // import another package in the module with a bare, colon-less path. The
    // spore stdlib still needs its "core:" prefix.
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.vcs = \"git\"}" },
        .{ .path = "hello.txt.want", .data =
        \\util = (#import "util")
        \\ns = (#import "core:ns")
        \\.input = []
        \\.do = \(ctx: ns.NS) AnyValue { (util.answer) }
        \\
        },
        .{ .path = "util/util.sp", .data =
        \\.answer = \() AnyValue { (#anyValue {}) }
        \\
        },
    });
    defer f.deinit(alloc);

    var plan = try want.plan(&f.system, f.system.fsstore.rw(), f.mod, f.stdlib);
    defer plan.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), plan.targets.len);
    try std.testing.expectEqualStrings("hello.txt.want", plan.targets[0].src);
    // The do proc compiled, so the module import resolved.
    try std.testing.expect(plan.targets[0].do.prog.has_data);
}

test "plan rejects a unit output that exists in the source tree" {
    const alloc = std.testing.allocator;
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.vcs = \"git\"}" },
        .{ .path = "hello.txt", .data = "already here" },
        .{ .path = "hello.txt.want", .data = planUnitSnippet },
    });
    defer f.deinit(alloc);

    var plan = try want.planUnvalidated(&f.system, f.system.fsstore.rw(), f.mod, f.stdlib);
    defer plan.deinit(alloc);
    const issues = try want.validatePlan(std.testing.io, alloc, f.system.fsstore.rw().ro(), f.mod, plan);
    try std.testing.expect(issues != null);
    defer alloc.free(issues.?);
    try std.testing.expect(std.mem.indexOf(u8, issues.?, "output 'hello.txt' already exists in the source tree") != null);
}

test "plan rejects targets with overlapping outputs" {
    const alloc = std.testing.allocator;
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.vcs = \"git\"}" },
        // The multi file declares the same output the unit file derives...
        .{ .path = "gen.wants", .data =
        \\paths = (#import "want:build/paths")
        \\ns = (#import "core:ns")
        \\.targets = [{.input = [] .output = [(paths.unit "out.txt")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }}]
        \\
        },
        // ...and the unit file derives the output out.txt.
        .{ .path = "out.txt.want", .data = planUnitSnippet },
    });
    defer f.deinit(alloc);

    var plan = try want.planUnvalidated(&f.system, f.system.fsstore.rw(), f.mod, f.stdlib);
    defer plan.deinit(alloc);
    const issues = try want.validatePlan(std.testing.io, alloc, f.system.fsstore.rw().ro(), f.mod, plan);
    try std.testing.expect(issues != null);
    defer alloc.free(issues.?);
    try std.testing.expect(std.mem.indexOf(u8, issues.?, "claim overlapping outputs") != null);
}

// buildUnitSnippet is a minimal unit wantfile whose do proc copies its
// single input file to the derived output path through the pick/tree ops:
// the whole build pipeline (input tree, context, sub-jobs, result shaping)
// runs end to end.
const buildUnitSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.unit = "./input.txt"}]
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.pick jc ctx.input "input.txt") }
    \\
;

// buildTreeSnippet returns a whole tree from its do proc: the tree shifts
// beneath the derived output path (hello.txt/blob), exercising the
// directory case of the unit-output shift.
const buildTreeSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.unit = "./input.txt"}]
    \\.do = \(ctx: build.Ctx) build.FS {
    \\  jc = ctx.jobs
    \\  (build.place jc [(build.ent "blob" (build.pick jc ctx.input "input.txt"))])
    \\}
    \\
;

test "build runs a trivial unit target" {
    const alloc = std.testing.allocator;
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.vcs = \"git\"}" },
        .{ .path = "hello.txt.want", .data = buildUnitSnippet },
        .{ .path = "input.txt", .data = "hi\n" },
    });
    defer f.deinit(alloc);

    var plan = try want.planUnvalidated(&f.system, f.system.fsstore.rw(), f.mod, f.stdlib);
    defer plan.deinit(alloc);
    try std.testing.expect((try want.validatePlan(std.testing.io, alloc, f.system.fsstore.rw().ro(), f.mod, plan)) == null);

    const out = try want.build(&f.system, f.system.fsstore.rw(), f.mod, plan);
    const data = try wantfs.readFileAlloc(std.testing.io, alloc, f.system.fsstore.rw().ro(), out, "hello.txt");
    defer alloc.free(data);
    try std.testing.expectEqualStrings("hi\n", data);
}

test "WBS records the plan and target jobs" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.vcs = \"git\"}" },
        .{ .path = "hello.txt.want", .data = buildUnitSnippet },
        .{ .path = "input.txt", .data = "hi\n" },
    });
    defer f.deinit(alloc);

    const rw = f.system.fsstore.rw();
    const source = want.Source{ .ro = rw.ro(), .wo = rw.wo(), .rw = rw, .segment = f.mod.srcfs };

    var wbs = try want.WBS.load(&f.system, source);
    defer wbs.deinit();

    // Nothing is recorded before the build starts.
    {
        const roots = try wbs.roots(alloc);
        defer alloc.free(roots);
        try std.testing.expectEqual(@as(usize, 0), roots.len);
    }

    const out = try wbs.run();
    const data = try wantfs.readFileAlloc(io, alloc, rw.ro(), out, "hello.txt");
    defer alloc.free(data);
    try std.testing.expectEqualStrings("hi\n", data);

    // The WBS retains the plan job and one root job per target, with the
    // planning file each target came from.
    const roots = try wbs.roots(alloc);
    defer alloc.free(roots);
    try std.testing.expectEqual(@as(usize, 2), roots.len);
    try std.testing.expectEqualStrings("want.plan", roots[0].src);
    try std.testing.expectEqualStrings("hello.txt.want", roots[1].src);

    // The retained plan is the same one the target job points into.
    try std.testing.expect(wbs.plan != null);
    try std.testing.expectEqual(@as(usize, 1), wbs.plan.?.targets.len);
    try std.testing.expect(roots[1].target == &wbs.plan.?.targets[0]);

    // Both root jobs finished (and are readable after the build).
    try std.testing.expect(switch ((try roots[0].job.info()).state) {
        .done => true,
        .running => false,
    });
    try std.testing.expect(switch ((try roots[1].job.info()).state) {
        .done => true,
        .running => false,
    });
}

test "build shifts a unit target's tree under its output" {
    const alloc = std.testing.allocator;
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.vcs = \"git\"}" },
        .{ .path = "hello.txt.want", .data = buildTreeSnippet },
        .{ .path = "input.txt", .data = "hi\n" },
    });
    defer f.deinit(alloc);

    var plan = try want.planUnvalidated(&f.system, f.system.fsstore.rw(), f.mod, f.stdlib);
    defer plan.deinit(alloc);

    const out = try want.build(&f.system, f.system.fsstore.rw(), f.mod, plan);
    // The whole returned tree shifts beneath the derived output path: the
    // tree's blob file lands at hello.txt/blob.
    const data = try wantfs.readFileAlloc(std.testing.io, alloc, f.system.fsstore.rw().ro(), out, "hello.txt/blob");
    defer alloc.free(data);
    try std.testing.expectEqualStrings("hi\n", data);
}

test "build runs a multi target with suffix outputs" {
    const alloc = std.testing.allocator;
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.vcs = \"git\"}" },
        .{ .path = "seed.txt", .data = "seed" },
        .{ .path = "sub/gen.wants", .data =
        \\ns = (#import "core:ns")
        \\build = (#import "want:build")
        \\paths = (#import "want:build/paths")
        \\.targets = [{.input = [(paths.unit "seed.txt")] .output = [(paths.suffix ".gen")]
        \\  .do = \(ctx: build.Ctx) build.FS {
        \\    jc = ctx.jobs
        \\    (build.place jc [(build.ent "out.gen" (build.pick jc ctx.input "seed.txt"))])
        \\  }}
        \\]
        \\
        },
    });
    defer f.deinit(alloc);

    var plan = try want.planUnvalidated(&f.system, f.system.fsstore.rw(), f.mod, f.stdlib);
    defer plan.deinit(alloc);

    const out = try want.build(&f.system, f.system.fsstore.rw(), f.mod, plan);
    // The produced file is filtered by the suffix output and re-rooted at
    // the .wants file's directory.
    const data = try wantfs.readFileAlloc(std.testing.io, alloc, f.system.fsstore.rw().ro(), out, "sub/out.gen");
    defer alloc.free(data);
    try std.testing.expectEqualStrings("seed", data);
}
test "build/execs.want wires zig.pkg into zig.build" {
    const alloc = std.testing.allocator;

    // The live execs.want fetches the module's Zig dependencies with zig.pkg
    // (audited against the pinned pkgHash) and feeds the result to zig.build.
    // Planning it verifies the wiring type-checks without running the network
    // fetch.
    const srcdir = try std.Io.Dir.cwd().openDir(std.testing.io, ".", .{ .iterate = true });
    defer srcdir.close(std.testing.io);
    const data = try srcdir.readFileAlloc(std.testing.io, "build/execs.want", alloc, .unlimited);
    defer alloc.free(data);

    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.vcs = \"git\"}" },
        .{ .path = "build/execs.want", .data = data },
    });
    defer f.deinit(alloc);

    var plan = try want.planUnvalidated(&f.system, f.system.fsstore.rw(), f.mod, f.stdlib);
    defer plan.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), plan.targets.len);
    try std.testing.expectEqualStrings("build/execs.want", plan.targets[0].src);
    // The do proc compiled to a real Proc.
    try std.testing.expect(plan.targets[0].do.prog.has_data);
}

test "build/test.want wires zig.pkg into zig.buildArgs" {
    const alloc = std.testing.allocator;

    // The live test.want fetches the module's Zig dependencies with zig.pkg
    // (audited against the pinned pkgHash) and runs the `test` build step with
    // zig.buildArgs. Planning it verifies the wiring type-checks without
    // running the network fetch or the tests.
    const srcdir = try std.Io.Dir.cwd().openDir(std.testing.io, ".", .{ .iterate = true });
    defer srcdir.close(std.testing.io);
    const data = try srcdir.readFileAlloc(std.testing.io, "build/test.want", alloc, .unlimited);
    defer alloc.free(data);

    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.vcs = \"git\"}" },
        .{ .path = "build/test.want", .data = data },
    });
    defer f.deinit(alloc);

    var plan = try want.planUnvalidated(&f.system, f.system.fsstore.rw(), f.mod, f.stdlib);
    defer plan.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), plan.targets.len);
    try std.testing.expectEqualStrings("build/test.want", plan.targets[0].src);
    // The do proc compiled to a real Proc.
    try std.testing.expect(plan.targets[0].do.prog.has_data);
}

test "shapeResult rejects an undeclared output path" {
    const alloc = std.testing.allocator;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(std.testing.io, "other.txt", 0o100644, "surprise");
    const produced = try w.flush(std.testing.io);

    const zero_proc = sys_mod.exec.want_exec.Work{
        .prog = std.mem.zeroes(myc.AnyProg),
    };
    const t = want.Target{
        .input = &.{},
        .output = &.{.{ .unit = "out.txt" }},
        .src = "gen.wants",
        .root = "",
        .unit = 0,
        .do = zero_proc,
    };
    var undeclared: ?[]u8 = null;
    try std.testing.expectError(error.UndeclaredOutput, want.shapeResult(alloc, std.testing.io, store.ro(), t, produced, &undeclared));
    try std.testing.expectEqualStrings("other.txt", undeclared.?);
    alloc.free(undeclared.?);
}
