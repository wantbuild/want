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

const test_table = @import("test_table.zig");

const mvm = exec.mvm;

const sys = sys_mod;
const exec = @import("exec");
const io_exec = exec.io_exec;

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
    try std.testing.expect(obj.contains("os/linux/linux.sp"));
    try std.testing.expect(obj.contains("os/linux/podman/oci.sp"));
    try std.testing.expect(obj.contains("lang/zig/zig.sp"));

    // Every embedded .sp package must parse cleanly. Non-.sp files (future
    // Go/helper sources) are allowed in the embedded object.
    var it = obj.iterator();
    while (it.next()) |kv| {
        const path = kv.key_ptr.*;
        if (!std.mem.endsWith(u8, path, ".sp")) continue;
        const source = switch (kv.value_ptr.*) {
            .string => |s| s,
            else => continue,
        };
        var nodes: std.ArrayList(spore.ast.Node) = try .initCapacity(alloc, 1024);
        defer nodes.deinit(alloc);
        var diags: std.ArrayList(spore.Diagnostic) = .empty;
        defer diags.deinit(alloc);
        try spore.parse(alloc, source, &nodes, &diags);
        if (diags.items.len > 0) {
            std.debug.print("errors: {s}\n", .{path});
        }
        try std.testing.expectEqual(@as(usize, 0), diags.items.len);
    }
}

test "want stdlib is importable from the want module via the spore Source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The want module exposes the embedding as a spore JSONSource; importing
    // a package through it is exactly the path `run` will use.
    const src = want.STDLIB.source();
    const fs_files = try src.import(std.testing.io, alloc, "os/linux/podman");
    // A dir listing can only grow as split files land in a package, so only
    // check a floor (and that the canonical files are present).
    try std.testing.expect(fs_files.len >= 4);
    var saw_podman = false;
    var saw_oci = false;
    for (fs_files) |f| {
        if (std.mem.eql(u8, f.name, "podman.sp")) saw_podman = true;
        if (std.mem.eql(u8, f.name, "oci.sp")) saw_oci = true;
    }
    try std.testing.expect(saw_podman);
    try std.testing.expect(saw_oci);

    const build_files = try src.import(std.testing.io, alloc, "build");
    try std.testing.expect(build_files.len >= 3);
    try std.testing.expectEqualStrings("build.sp", build_files[0].name);
    try std.testing.expectEqualStrings("download.sp", build_files[1].name);
    try std.testing.expectEqualStrings("fs.sp", build_files[2].name);
}

test "want stdlib packages compile cleanly" {
    const alloc = std.testing.allocator;

    // Discover every package root from the embedded .sp files, so new packages
    // are automatically compiled without maintaining a package list here.
    var packages: std.ArrayList([]const u8) = .empty;
    defer {
        for (packages.items) |pkg| alloc.free(pkg);
        packages.deinit(alloc);
    }
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, want_stdlib.json, .{});
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return error.ExpectedStdLibObject,
        };
        var package_set = std.StringHashMap(void).init(alloc);
        defer package_set.deinit();
        var obj_it = obj.iterator();
        while (obj_it.next()) |kv| {
            const path = kv.key_ptr.*;
            if (!std.mem.endsWith(u8, path, ".sp")) continue;
            const dir = std.fs.path.dirname(path) orelse continue;
            try package_set.put(dir, {});
        }
        var package_it = package_set.keyIterator();
        while (package_it.next()) |pkg| try packages.append(alloc, try alloc.dupe(u8, pkg.*));
    }
    std.mem.sort([]const u8, packages.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    // The want stdlib is the external source; the Session appends the spore
    // stdlib (ns, bits, strings) automatically. Each package gets its own
    // arena/store so compiling one package's graph is released before the next
    // and the full-suite test does not hold every package in memory at once.
    const want_src = want.STDLIB_SOURCE();
    for (packages.items) |pkg_path| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const pkg_alloc = arena.allocator();
        const pkg = try std.fmt.allocPrint(pkg_alloc, "want:{s}", .{pkg_path});

        var store = stores.Mem.init(pkg_alloc);
        defer store.deinit();
        var session = try spore.Session.init(pkg_alloc, &.{want_src}, .{ .store = store.rw() });
        defer session.deinit();
        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(pkg_alloc));
        defer diags.deinit();

        const mod = session.build(std.testing.io, pkg, &diags) catch |err| {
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

/// resolveStdlibType compiles `pkg` against the want stdlib through `session`
/// and returns the AnyType descriptor bound to `name`. The returned
/// descriptor references the session's store, so the session must outlive it.
fn resolveStdlibType(io: std.Io, alloc: std.mem.Allocator, session: *spore.Session, pkg: []const u8, name: []const u8) !myc.AnyType {
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const mod = try session.build(io, pkg, &diags);
    const av = (try myccanon.nsGet(io, alloc, session.ro(), mod.ns, name)) orelse return error.NoSuchType;
    return try myc.load(myc.AnyType, io, session.ro(), .{ .cid = av.ref.cid });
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
    var session = try spore.Session.init(alloc, &.{want.STDLIB_SOURCE()}, .{ .store = store.rw() });
    defer session.deinit();

    // Every executor boundary now annotates all nested structs/unions, so the
    // spore stdlib must declare the same shapes or the host's unwrapAnyValue
    // (which compares content-addressed descriptors) would reject them.

    // wantfs.Segment, reached as a task input (a VM initrd/mount) and as a
    // result (download.*, want.pick, wasm.run).
    const fs_at = try resolveStdlibType(io, alloc, &session, "want:build", "FS");
    const host_fs = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(wantfs.Segment),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(fs_at, host_fs);

    // The CSpec/CSpawnResult shapes remain mirrored against the host types
    // used by the legacy host executor code.
    const cspec_at = try resolveStdlibType(io, alloc, &session, "want:os/linux", "CSpec");
    const host_cspec = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.host.CSpawnTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(cspec_at, host_cspec);

    const csresult_at = try resolveStdlibType(io, alloc, &session, "want:os/linux", "CSpawnResult");
    const host_csresult = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.host.CSpawnResult),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(csresult_at, host_csresult);

    // vm's AMD64Task, including its nested device/mount table Structs and
    // TaggedUnions.
    const vmtask_at = try resolveStdlibType(io, alloc, &session, "want:vm", "AMD64Task");
    const host_vmtask = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.vm.MachineTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(vmtask_at, host_vmtask);

    // vm's VmResult, the result spore reads back from a run.
    const vmresult_at = try resolveStdlibType(io, alloc, &session, "want:vm", "VmResult");
    const host_vmresult = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.vm.VmResult),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(vmresult_at, host_vmresult);

    // vm/utask's usermode task shapes: the initial thread, mounts, check, and
    // collected filesystems the `vm.<arch>_u` executor now takes.
    const uamd64_at = try resolveStdlibType(io, alloc, &session, "want:vm", "AMD64UTask");
    const host_uamd64 = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.vm.AMD64UTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(uamd64_at, host_uamd64);

    const uriscv64_at = try resolveStdlibType(io, alloc, &session, "want:vm", "RISCV64UTask");
    const host_uriscv64 = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.vm.RISCV64UTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(uriscv64_at, host_uriscv64);

    const loadelf_at = try resolveStdlibType(io, alloc, &session, "want:vm", "LoadElfResult");
    const host_loadelf = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.vm.LoadElfResult),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(loadelf_at, host_loadelf);

    // vm/utask's outcomes: the final thread and collected filesystems a
    // `vm.<arch>_u` run returns.
    const uoamd64_at = try resolveStdlibType(io, alloc, &session, "want:vm", "AMD64UResult");
    const host_uoamd64 = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.vm.AMD64UOutcome),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(uoamd64_at, host_uoamd64);

    const uoriscv64_at = try resolveStdlibType(io, alloc, &session, "want:vm", "RISCV64UResult");
    const host_uoriscv64 = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.vm.RISCV64UOutcome),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(uoriscv64_at, host_uoriscv64);

    // download.ArchiveFormat, an Enum Distinct over a 1-bit base.
    const arch_at = try resolveStdlibType(io, alloc, &session, "want:build", "ArchiveFormat");
    const host_arch = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(io_exec.download.ArchiveFormat),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(arch_at, host_arch);

    // download.CompressionFormat, an Enum Distinct over a 2-bit base.
    const compression_at = try resolveStdlibType(io, alloc, &session, "want:build", "CompressionFormat");
    const host_compression = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(io_exec.download.CompressionFormat),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(compression_at, host_compression);

    // download.HashAlgo, an Enum Distinct over a 2-bit base.
    const hash_algo_at = try resolveStdlibType(io, alloc, &session, "want:build", "HashAlgo");
    const host_hash_algo = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(io_exec.download.HashAlgo),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(hash_algo_at, host_hash_algo);

    // download.TreeTask now carries the HashAlgo, ArchiveFormat, and
    // CompressionFormat enums.
    const tree_at = try resolveStdlibType(io, alloc, &session, "want:build", "TreeTask");
    const host_tree = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(io_exec.download.TreeTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(tree_at, host_tree);

    // want.assemblefs's AssembleFSTask: a list of {name, single-file FS}, constructed
    // by spore and unwrapped by the host want.assemblefs op.
    const assemble_at = try resolveStdlibType(io, alloc, &session, "want:build", "AssembleFSTask");
    const host_assemble = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.want_exec.AssembleFSTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(assemble_at, host_assemble);

    // want.place's PlaceTask: a Segment plus the path to mount it at, the exact
    // inverse of PickTask.
    const place_at = try resolveStdlibType(io, alloc, &session, "want:build", "PlaceTask");
    const host_place = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.want_exec.PlaceTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(place_at, host_place);

    // want.filterPaths's FilterPathsTask: the FS to filter plus a
    // build/paths Set (the host's PathSet).
    const filter_at = try resolveStdlibType(io, alloc, &session, "want:build", "FilterPathsTask");
    const host_filter = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.want_exec.FilterPathsTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(filter_at, host_filter);

    // want.file's FileTask: bytes plus mode, constructed by spore and
    // unwrapped by the host want.file op.
    const filetask_at = try resolveStdlibType(io, alloc, &session, "want:build", "FileTask");
    const host_filetask = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(exec.want_exec.FileTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(filetask_at, host_filetask);

    // oci's OCIImageTask: the task spore builds for download.oci_image (in
    // build/oci.sp) and the host unwraps.
    const ocitask_at = try resolveStdlibType(io, alloc, &session, "want:build", "OCIImageTask");
    const host_ocitask = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(io_exec.download.OCIImageTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(ocitask_at, host_ocitask);

    // oci's PushOCIImageTask: the task spore builds for io.push_oci_image and
    // the host unwraps.
    const pushtask_at = try resolveStdlibType(io, alloc, &session, "want:build", "PushOCIImageTask");
    const host_pushtask = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(io_exec.push_oci_image.PushOCIImageTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(pushtask_at, host_pushtask);

    // oci's PushedOCIImage: the push op's result, read back by spore.
    const pushedimage_at = try resolveStdlibType(io, alloc, &session, "want:build", "PushedOCIImage");
    const host_pushedimage = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(io_exec.push_oci_image.PushedOCIImage),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(pushedimage_at, host_pushedimage);

    // build.Ctx: the Struct a target's do proc runs against, carrying the
    // typed jobs port, the input tree, and the secrets granted to the
    // planning file. The host marshals want_exec.BuildCtx as the mvm.apply
    // input, so the two descriptors must be byte-identical.
    const ctx_at = try resolveStdlibType(io, alloc, &session, "want:build", "Ctx");
    const host_ctx = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(want.BuildCtx),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(ctx_at, host_ctx);

    // download.DownloadCtx: the Struct a download.checked callback runs
    // against, carrying the internet capability port and the jobs port.
    const dctx_at = try resolveStdlibType(io, alloc, &session, "want:build", "DownloadCtx");
    const host_dctx = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(io_exec.download.DownloadCtx),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(dctx_at, host_dctx);

    // build.SinkCtx: the Struct a unit wantfile's .sink proc runs against,
    // carrying the jobs port, the target's do output, an internet capability
    // port, and the secrets granted to the unit file.
    const sctx_at = try resolveStdlibType(io, alloc, &session, "want:build", "SinkCtx");
    const host_sctx = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(want.SinkCtx),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(sctx_at, host_sctx);

    // build.GitInfo: the revision a build-git build binds under metadata's
    // "git" key.
    const ginfo_at = try resolveStdlibType(io, alloc, &session, "want:build", "GitInfo");
    const host_ginfo = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(want.GitInfo),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(ginfo_at, host_ginfo);

    // core:ns's NS: the namespace shape BuildCtx.metadata and
    // SinkCtx.metadata carry. The host's canonical NS must derive to the same
    // plain `(#List (#Product String AnyValue))` descriptor.
    const ns_at = try resolveStdlibType(io, alloc, &session, "core:ns", "NS");
    const host_ns = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(myccanon.NS),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(ns_at, host_ns);

    // download.CheckedTask: the download.checked input. Its fs Proc takes
    // Product[DownloadCtx, AnyValue] and returns an FS, and the task carries
    // the opaque input AnyValue plus the pinned checksum.
    const ctask_at = try resolveStdlibType(io, alloc, &session, "want:build", "CheckedTask");
    const host_ctask = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(io_exec.download.CheckedTask),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(ctask_at, host_ctask);

    // The JobCtx port's motor/sensor TaggedUnions (and their nested
    // JobState/JobResult). The spore side constructs the motor from these
    // shapes and the host unwrapAnyValue descriptor-checks it.
    const req_at = try resolveStdlibType(io, alloc, &session, "want:build", "JobReq");
    const host_req = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(mvm.JobReq),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(req_at, host_req);

    const resp_at = try resolveStdlibType(io, alloc, &session, "want:build", "JobResp");
    const host_resp = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(mvm.JobResp),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(resp_at, host_resp);

    const state_at = try resolveStdlibType(io, alloc, &session, "want:build", "JobState");
    const host_state = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(mvm.JobState),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(state_at, host_state);

    const result_at = try resolveStdlibType(io, alloc, &session, "want:build", "JobResult");
    const host_result = try zigcelium.deriveAnyType(
        exec.task_marshaller.typeOfMarshal(mvm.JobResult),
        io,
        stores.Null.wo(),
    );
    try expectSameAnyType(result_at, host_result);
}

test "Build git metadata round-trips GitInfo under the git key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const io = std.testing.io;
    const rw = store.rw();

    // A sha1 object ID occupies the low 160 bits of commit_id; the zero-pad
    // is implicit in the u256.
    const sha1: u160 = 0xdeadbeefcafef00d0123456789abcdef01234567;
    var refs = [_][]const u8{ "refs/heads/main", "refs/remotes/origin/main" };
    var tags = [_][]const u8{"v1.2.3"};
    const ns = try want.gitMetadata(io, rw.wo(), .{
        .commit_id = sha1,
        .refs = refs[0..],
        .tags = tags[0..],
        .initial_ref = "release/v1",
    });

    const av = (try myccanon.nsGet(io, alloc, rw.ro(), ns, "git")) orelse return error.MissingGitEntry;
    const got = try exec.task_marshaller.unwrapAnyValue(want.GitInfo, io, alloc, rw.ro(), av);
    defer {
        for (got.refs) |name| alloc.free(name);
        alloc.free(got.refs);
        for (got.tags) |name| alloc.free(name);
        alloc.free(got.tags);
        alloc.free(got.initial_ref);
    }
    try std.testing.expectEqual(@as(u256, sha1), got.commit_id);
    try std.testing.expectEqual(@as(usize, 2), got.refs.len);
    try std.testing.expectEqualStrings("refs/heads/main", got.refs[0]);
    try std.testing.expectEqualStrings("refs/remotes/origin/main", got.refs[1]);
    try std.testing.expectEqual(@as(usize, 1), got.tags.len);
    try std.testing.expectEqualStrings("v1.2.3", got.tags[0]);
    try std.testing.expectEqualStrings("release/v1", got.initial_ref);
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
    // program then unwrapped a zero-width value and the VM rejected it. The
    // context arrives as an AnyValue cell (the VM has no raw List input) and
    // is unwrapped to sys.Ctx (= core:ns's NS) in the program.
    const src =
        \\host = (#import "want:host")
        \\\(ctx: AnyValue) (#Port Unit Unit) { (host.ctxPort (#unwrap host.Ctx ctx) "stdout") }
    ;
    var json: std.Io.Writer.Allocating = .init(alloc);
    defer json.deinit();
    try json.writer.writeAll("{");
    try std.json.Stringify.value("app/app.sp", .{}, &json.writer);
    try json.writer.writeByte(':');
    try std.json.Stringify.value(src, .{}, &json.writer);
    try json.writer.writeByte('}');
    const app = spore.JSONSource.init(try json.toOwnedSlice());

    const want_src = want.STDLIB_SOURCE();
    var session = try spore.Session.init(alloc, &.{ app.source(), want_src }, .{ .store = store.rw() });
    defer session.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const mod = session.build(io, "app", &diags) catch |err| {
        if (diags.count() > 0) {
            const rendered = try diags.render(alloc);
            defer alloc.free(rendered);
            std.debug.print("ctxPort compile diagnostics:\n{s}\n", .{rendered});
        }
        return err;
    };
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    // A context ns whose `stdout` entry wraps a Port token, the shape
    // assembleCtx builds: a Maybe.just of the AnyValue-wrapped Port.
    const Port = myc.Port(void, void);
    const port = Port{ .token = 0x5A5A };
    var entries = [_]mvm.NSEntry{.{
        .key = try myc.String.init(io, wo, "stdout"),
        .value = try myc.AnyValue.init(Port, io, wo, port),
    }};
    const ns = try myccanon.makeNS(io, wo, entries[0..]);
    const input = try zigcelium.makeAnyValue(mvm.NS, io, wo, ns);

    // The entry has the declared type (Proc AnyValue (Port Unit Unit)); the
    // program unwraps the context cell to sys.Ctx, the core:ns NS the host
    // mirrors as mvm.NS.
    const proc = try mod.mainT(myc.Proc(myc.AnyValue, Port), io, alloc, ro);
    const result = try mvm_root.doApply(myc.AnyValue, Port, io, alloc, ro, wo, proc, input);
    try std.testing.expectEqual(@as(u256, 0x5A5A), result.token);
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

    const want_src = want.STDLIB_SOURCE();
    var session = try spore.Session.init(alloc, &.{ app.source(), want_src }, .{ .store = store.rw() });
    defer session.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const mod = session.build(io, "app", &diags) catch |err| {
        if (diags.count() > 0) {
            const rendered = try diags.render(alloc);
            defer alloc.free(rendered);
            std.debug.print("sys port descriptor compile diagnostics:\n{s}\n", .{rendered});
        }
        return err;
    };
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    const entry = try mod.main(io, alloc, ro);

    const sys_av = try exec.sysPortAnyValue(io, wo, .{ .token = 0x1234 });
    var entries = [_]mvm.NSEntry{.{
        .key = try myc.String.init(io, wo, "sys"),
        .value = sys_av,
    }};
    const ns = try myccanon.makeNS(io, wo, entries[0..]);
    const input = try zigcelium.makeAnyValue(mvm.NS, io, wo, ns);

    // The entry produces an AnyType; its body never reads its context, so the
    // permissive AnyValue input is carried but never typed.
    const prog = try myc.load(myc.AnyProg, io, ro, .{ .cid = entry.ref.cid });
    const proc = myc.Proc(myc.AnyValue, myc.AnyType){ .prog = prog };
    const result = try mvm_root.doApply(myc.AnyValue, myc.AnyType, io, alloc, ro, wo, proc, input);

    // The result is the 36-byte AnyType cell the spore program produced;
    // compare it to the host's sys port descriptor.
    try std.testing.expectEqual(sys_av._type.type2.code, result.type2.code);
    try std.testing.expectEqual(sys_av._type.ref.cid, result.ref.cid);
}

// The run context assembly (assembleCtx) moved to src/cmd/run.zig; its
// test moved to src/cmd/main.zig with it.

// The tool scripts (tool/bash.sp, tool/net-demo.sp, tool/zig-watch.sp) are
// type-checked by the real build: tool/smoke.want imports them, so
// `./want.sh build` compiles them during planning and fails on a stale stdlib
// use. They are deliberately not compiled again here.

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

    // This is the compile the plan job runs for the root WANT; a module with
    // no deps parses without the preamble bindings.
    var session = try spore.Session.init(alloc, &.{}, .{ .store = store.rw() });
    defer session.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const pkg = try session.buildScript(want.ModuleConfig, &diags, io, alloc, "{.deps = []}\n");
    // The script is a struct literal (a main expression), so it is evaluated
    // as the config rather than assembled from exports.
    var cfg = try spore.packageMain(want.ModuleConfig, &diags, io, alloc, alloc, session.ro(), session.wo(), pkg);
    defer cfg.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), cfg.deps.len);
}

test "module config parses deps with the WANT preamble" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    // The WANT preamble as the planner builds it: Ctx and FS are type
    // aliases, LATEST is the compiled-in want stdlib as an FS value.
    const stdlib = try want.STDLIB_WANTFS(alloc, io, store.wo());
    defer stdlib.deinit(alloc);
    const ctx_at = try zigcelium.deriveAnyType(zigcelium.typeOfMarshal(want.BuildCtx), io, store.wo());
    const fs_at = try zigcelium.deriveAnyType(zigcelium.typeOfMarshal(wantfs.Segment), io, store.wo());
    const prelude = [_]spore.Binding{
        .{ .name = "Ctx", .value = try zigcelium.makeAnyValue(myc.AnyType, io, store.wo(), ctx_at) },
        .{ .name = "FS", .value = try zigcelium.makeAnyValue(myc.AnyType, io, store.wo(), fs_at) },
        .{ .name = "LATEST", .value = try zigcelium.makeAnyValue(wantfs.Segment, io, store.wo(), stdlib) },
    };
    var session = try spore.Session.init(alloc, &.{}, .{ .store = store.rw(), .prelude = &prelude });
    defer session.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();

    const pkg = try session.buildScript(want.ModuleConfig, &diags, io, alloc, "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}\n");
    var cfg = try spore.packageMain(want.ModuleConfig, &diags, io, alloc, alloc, session.ro(), session.wo(), pkg);
    defer cfg.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), diags.count());
    try std.testing.expectEqual(@as(usize, 1), cfg.deps.len);
    try std.testing.expectEqualStrings("want", cfg.deps[0].name);
}

// The Module.load tests moved to the plan job (see PlanFixture): the root
// WANT parses into the plan's config, a tree without one is not a module, and
// a bad config surfaces its compile diagnostics in the plan job's Failure.
// The planFromWire test is gone with its function: the planner builds PathSets
// directly, so no wire-to-PathSet conversion exists to test.

fn checkPlanBadModuleConfig() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The removed `vcs` field does not parse against the current schema; the
    // plan job's Failure carries the rendered diagnostics.
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.vcs = \"git\"}\n" },
    });
    defer f.deinit();

    const msg = try f.planFailure(alloc);
    try std.testing.expect(std.mem.indexOf(u8, msg, "WANT:1:") != null);
}

fn checkPlanAllowGrants() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Export form: `.allow` is an extra export alongside `.deps`. Its
    // PathSet patterns and name lists assemble into Plan.allow_grants, and
    // the WANT can import want:build/paths because the bootstrap session
    // registers the compiled-in stdlib under "want:".
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data =
        \\paths = (#import "want:build/paths")
        \\.deps = []
        \\.allow = [
        \\  {{.all = {}}, ["cloudflare"]},
        \\  {(paths.prefix "site/"), ["S3_KEY", "cloudflare"]},
        \\  {(paths.unit "build/doc.want"), ["DOCS_TOKEN"]},
        \\]
        \\
        },
    });
    defer f.deinit();

    const plan = try f.plan(alloc);
    try std.testing.expectEqual(@as(usize, 3), plan.allow_grants.len);
    try std.testing.expectEqual(@as(usize, 1), plan.allow_grants[0].names.len);
    try std.testing.expectEqualStrings("cloudflare", plan.allow_grants[0].names[0]);
    try std.testing.expectEqual(@as(usize, 2), plan.allow_grants[1].names.len);
    try std.testing.expectEqualStrings("DOCS_TOKEN", plan.allow_grants[2].names[0]);

    // A grant applies to a file its pattern matches, in grant order with
    // first-occurrence deduplication: site/x.want matches both the all grant
    // and the prefix grant, and "cloudflare" appears only once.
    const site_names = try want.allowNamesFor(plan.allow_grants, alloc, "site/x.want");
    try std.testing.expectEqual(@as(usize, 2), site_names.len);
    try std.testing.expectEqualStrings("cloudflare", site_names[0]);
    try std.testing.expectEqualStrings("S3_KEY", site_names[1]);

    // The unit grant matches only its exact file.
    const doc_names = try want.allowNamesFor(plan.allow_grants, alloc, "build/doc.want");
    try std.testing.expectEqual(@as(usize, 2), doc_names.len);
    try std.testing.expectEqualStrings("cloudflare", doc_names[0]);
    try std.testing.expectEqualStrings("DOCS_TOKEN", doc_names[1]);
}

fn checkPlanNoAllow() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // `.allow` is not a ModuleConfig field, so a struct-literal WANT that
    // predates it still compiles and grants nothing.
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}\n" },
    });
    defer f.deinit();

    const plan = try f.plan(alloc);
    try std.testing.expectEqual(@as(usize, 0), plan.allow_grants.len);
}

test "plan parses the WANT's budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // `.budget` is a plain export, seeded with an expected type and read back
    // from the package namespace (like the config directory's `.budget`, see
    // cmd/config.zig). Its fields are build.Cost (memory bytes, cpu
    // microseconds per second, timeout seconds).
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data =
        \\.deps = []
        \\.budget = {
        \\  .memory = 1048576
        \\  .cpu = 2000000
        \\  .timeout = 30
        \\}
        \\
        },
    });
    defer f.deinit();

    const plan = try f.plan(alloc);
    const budget = plan.budget orelse return error.MissingBudget;
    try std.testing.expectEqual(@as(u64, 1048576), budget.memory);
    try std.testing.expectEqual(@as(u64, 2_000_000), budget.cpu);
    try std.testing.expectEqual(@as(u64, 30), budget.timeout);
}

test "plan leaves an absent WANT budget unconstrained" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // `.budget` is not a ModuleConfig field, so a struct-literal WANT that
    // predates it still compiles and has no budget.
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}\n" },
    });
    defer f.deinit();

    const plan = try f.plan(alloc);
    try std.testing.expect(plan.budget == null);
}

/// launchRootLimit launches `files` as a module in a fresh System whose root
/// budget is `root`, and returns the root job's spawn ceiling. The build is
/// awaited (its outcome ignored) so the job does not outlive the fixture.
fn launchRootLimit(alloc: std.mem.Allocator, root: sys.Cost, files: []const FixtureFile) !sys.Cost {
    const io = sys.testIo();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var system = try sys.System.initTestWith(aalloc, tmp.dir, try exec.Executor.create(io, aalloc), .{ .budget = root });
    defer system.deinit();

    var fixtures = stores.Mem.init(alloc);
    defer fixtures.deinit();
    const fw = fixtures.rw();
    const fro = fw.ro();

    var w = try wantfs.Writer.init(alloc, fw.wo());
    defer w.deinit();
    for (files) |f| try w.putFile(io, f.path, 0o100644, f.data);
    const srcfs = try (try w.flush(io)).clone(alloc);
    defer srcfs.deinit(alloc);
    try exec.task_marshaller.sync(wantfs.Segment, io, aalloc, fro, system.store.rw().wo(), srcfs);

    const md = try myccanon.makeNS(io, system.store.rw().wo(), &.{});
    const spawned = try want.launch(&system, srcfs, &.{}, false, &.{}, md);
    const budget = spawned[1].budget;
    _ = spawned[1].await() catch {};
    return budget;
}

test "launch clamps the module budget to the root budget" {
    const alloc = std.testing.allocator;

    const own = sys.Cost{
        .memory = 4 << 30,
        .cpu = 8 * sys.cpu_per_core,
        .timeout = 3600,
    };
    const budget = sys.Cost{
        .memory = 1 << 30,
        .cpu = 2 * sys.cpu_per_core,
        .timeout = 120,
    };
    const want_with_budget = ".deps = []\n" ++
        ".budget = {.memory = 1073741824 .cpu = 2000000 .timeout = 120}\n";
    const want_without_budget = ".deps = []\n";

    // A budget under the root budget wins, dimension-wise.
    const got = try launchRootLimit(alloc, own, &.{.{ .path = "WANT", .data = want_with_budget }});
    try std.testing.expectEqual(budget.memory, got.memory);
    try std.testing.expectEqual(budget.cpu, got.cpu);
    try std.testing.expectEqual(budget.timeout, got.timeout);

    // A budget above the root budget is clamped to it.
    const large = try launchRootLimit(alloc, budget, &.{.{ .path = "WANT", .data = ".deps = []\n" ++
        ".budget = {.memory = 4294967296 .cpu = 8000000 .timeout = 3600}\n" }});
    try std.testing.expectEqual(budget.memory, large.memory);
    try std.testing.expectEqual(budget.cpu, large.cpu);
    try std.testing.expectEqual(budget.timeout, large.timeout);

    // No budget at all leaves the root budget in place.
    const none = try launchRootLimit(alloc, own, &.{.{ .path = "WANT", .data = want_without_budget }});
    try std.testing.expectEqual(own.memory, none.memory);
    try std.testing.expectEqual(own.cpu, none.cpu);
    try std.testing.expectEqual(own.timeout, none.timeout);

    // A zero budget is literal for the claimable resources; the unset timeout
    // keeps the root's, since a zero timeout means no timeout at all.
    const zeroed = try launchRootLimit(alloc, own, &.{.{ .path = "WANT", .data = ".deps = []\n" ++
        ".budget = {.memory = 0 .cpu = 0 .timeout = 0}\n" }});
    try std.testing.expectEqual(@as(u64, 0), zeroed.memory);
    try std.testing.expectEqual(@as(u64, 0), zeroed.cpu);
    try std.testing.expectEqual(own.timeout, zeroed.timeout);
}

test "launch with a zero budget fails the build" {
    const alloc = std.testing.allocator;
    const io = sys.testIo();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    // The root budget is real, but the module budget is a literal zero: the
    // root job is spawned with a zero ceiling, so the build itself cannot
    // claim anything and fails instead of starting work.
    const own = sys.Cost{ .memory = 4 << 30, .cpu = 8 * sys.cpu_per_core, .timeout = 3600 };

    var system = try sys.System.initTestWith(aalloc, tmp.dir, try exec.Executor.create(io, aalloc), .{
        .budget = own,
    });
    defer system.deinit();

    var fixtures = stores.Mem.init(alloc);
    defer fixtures.deinit();
    const fw = fixtures.rw();
    const fro = fw.ro();

    const want_file = try file(io, fw.wo(), "WANT", 0o100644, ".deps = []\n" ++
        ".budget = {.memory = 0 .cpu = 0 .timeout = 0}\n");
    const srcfs = try segment(io, alloc, fw.wo(), &.{ want_file[0], want_file[1] });
    defer srcfs.deinit(alloc);

    const rw = system.store.rw();
    try exec.task_marshaller.sync(wantfs.Segment, io, aalloc, fro, rw.wo(), srcfs);

    const md = try myccanon.makeNS(io, rw.wo(), &.{});
    const spawned = try want.launch(&system, srcfs, &.{}, false, &.{}, md);
    try std.testing.expectEqual(@as(u64, 0), spawned[1].budget.memory);
    try std.testing.expectEqual(@as(u64, 0), spawned[1].budget.cpu);
    const res = try spawned[1].await();
    switch (res) {
        .ok => return error.BudgetDidNotBreak,
        .err => {},
    }
}

/// FixtureFile is one file written into a PlanFixture's module tree.
const FixtureFile = struct { path: []const u8, data: []const u8 };

/// PlanFixture is a test module inside a fresh System: `files` are written
/// into the system store, and the resulting tree is handed to a want.plan job
/// (the planner runs inside the job).
const PlanFixture = struct {
    tmp: std.testing.TmpDir,
    system: sys.System,
    /// root is the module's source tree: the files written into the store.
    root: wantfs.Segment,
    /// submods is the submodule path list handed to the plan job, in
    /// ascending order. Defaults to none.
    submods: []const []const u8 = &.{},

    fn deinit(self: *PlanFixture) void {
        self.root.deinit(std.testing.allocator);
        self.system.deinit();
        self.tmp.cleanup();
    }

    fn init(alloc: std.mem.Allocator, files: []const FixtureFile) !PlanFixture {
        var self: PlanFixture = undefined;
        self.submods = &.{};
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer self.tmp.cleanup();
        self.system = try sys.System.initTest(self.tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
        errdefer self.system.deinit();

        const io = sys.testIo();
        var w = try wantfs.Writer.init(alloc, self.system.store.rw().wo());
        defer w.deinit();
        for (files) |f| try w.putFile(io, f.path, 0o100644, f.data);
        self.root = try (try w.flush(io)).clone(std.testing.allocator);
        return self;
    }

    /// PlanResult is one plan job's outcome: the Plan, or the Failed job's
    /// Failure message (allocated from the caller's allocator).
    const PlanResult = union(enum) {
        plan: want.Planner.Plan,
        failure: []const u8,
    };

    /// planResult runs a want.plan job over the module's tree and returns its
    /// outcome.
    fn planResult(self: *PlanFixture, alloc: std.mem.Allocator) !PlanResult {
        const io = sys.testIo();
        const rw = self.system.store.rw();
        const stdlib = try want.STDLIB_WANTFS(alloc, io, rw.wo());
        defer stdlib.deinit(alloc);
        const task = sys.Task{
            .op_name = try myccanon.SmallString.init(exec.want_exec.OP_PLAN),
            .input = try exec.task_marshaller.makeAnyValue(exec.want_exec.PlanTask, io, rw.wo(), .{
                .cfgfs = self.root,
                .submods = try zigcelium.marshal([]const []const u8, io, rw.wo(), self.submods),
                .stdlib = stdlib,
                .metadata = try myccanon.makeNS(io, rw.wo(), &.{}),
            }),
        };
        const spawned = try self.system.spawn(rw.ro(), task);
        const res = try spawned[1].await();
        const got = switch (res) {
            .ok => |v| v.value,
            .err => |v| {
                const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
                const fail = try exec.task_marshaller.unwrapAnyValue(PlainFailure, io, alloc, rw.ro(), v);
                alloc.free(fail.code);
                alloc.free(fail.trace);
                return .{ .failure = fail.message };
            },
        };
        const pl = try exec.task_marshaller.unwrapAnyValue(want.Planner.Plan, io, alloc, rw.ro(), got);
        return .{ .plan = pl };
    }

    /// plan runs a want.plan job and returns its Plan.
    fn plan(self: *PlanFixture, alloc: std.mem.Allocator) !want.Planner.Plan {
        return switch (try self.planResult(alloc)) {
            .plan => |p| p,
            .failure => |msg| blk: {
                std.debug.print("plan job failed: {s}\n", .{msg});
                break :blk error.PlanFailed;
            },
        };
    }

    /// planFailure runs a want.plan job expected to fail and returns its
    /// Failure message.
    fn planFailure(self: *PlanFixture, alloc: std.mem.Allocator) ![]const u8 {
        return switch (try self.planResult(alloc)) {
            .failure => |msg| msg,
            .plan => error.UnexpectedPlan,
        };
    }
};

// unitSnippet is a minimal .want file body: no inputs and an inert do proc.
const planUnitSnippet =
    \\ns = (#import "core:ns")
    \\.input = []
    \\.do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }
    \\
;

// planSinkSnippet is planUnitSnippet plus a .sink export: the sink compiles
// against build.SinkCtx and returns Unit. Planning it must record a Sink.
const planSinkSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = []
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.emptyDir jc) }
    \\.sink = \(ctx: build.SinkCtx) Unit {
    \\  jc = ctx.jobs
    \\  (build.emptyDir jc)
    \\  {}
    \\}
    \\
;

// badSinkSnippet exports a .sink that is not a Proc: the compiler constrains
// the export to build.SinkCtx, so planning must fail with its diagnostics.
const badSinkSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = []
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.emptyDir jc) }
    \\.sink = 5
    \\
;

test "PathSet parse interprets patterns as specs" {
    const alloc = std.testing.allocator;

    const Case = struct {
        pattern: []const u8,
        tag: std.meta.Tag(want.PathSet),
        path: []const u8,
    };
    const cases = [_]Case{
        // A plain path is a unit; a trailing slash is not special (the unit
        // names the directory entry itself).
        .{ .pattern = "build/execs", .tag = .unit, .path = "build/execs" },
        .{ .pattern = "build/", .tag = .unit, .path = "build/" },
        // A trailing wildcard is a prefix of everything before it.
        .{ .pattern = "build/*", .tag = .prefix, .path = "build/" },
        .{ .pattern = "a*", .tag = .prefix, .path = "a" },
        // A leading wildcard is a suffix of everything after it.
        .{ .pattern = "*.pb.go", .tag = .suffix, .path = ".pb.go" },
        .{ .pattern = "*z", .tag = .suffix, .path = "z" },
        // A lone wildcard is everything.
        .{ .pattern = "*", .tag = .all, .path = "" },
    };
    for (cases) |case| {
        var spec = try want.PathSet.parse(alloc, case.pattern);
        defer spec.destroy(alloc);
        try std.testing.expectEqual(case.tag, std.meta.activeTag(spec));
        const got = switch (spec) {
            .unit, .prefix, .suffix => |p| p,
            .empty, .all, .NOT, .AND => "",
        };
        try std.testing.expectEqualStrings(case.path, got);
    }

    // A middle wildcard cannot be one PathSet; empty and doubled wildcards
    // are rejected too.
    try std.testing.expectError(error.EmptyPattern, want.PathSet.parse(alloc, ""));
    try std.testing.expectError(error.UnsupportedPattern, want.PathSet.parse(alloc, "a*b"));
    try std.testing.expectError(error.TooManyWildcards, want.PathSet.parse(alloc, "a**"));
}

test "PathSet AND/NOT semantics and recursive wire" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();
    const rw = mem.rw();

    const skip = want.PathSet{ .unit = "src/skip.go" };
    var and_children = [_]want.PathSet{
        .{ .prefix = "src/" },
        .{ .suffix = ".go" },
        .{ .NOT = &skip },
    };
    const set = want.PathSet{ .AND = &and_children };

    try std.testing.expect(set.contains("src/main.go"));
    try std.testing.expect(!set.contains("src/skip.go"));
    try std.testing.expect(!set.contains("src/main.rs"));
    try std.testing.expect(!set.contains("lib/main.go"));

    const all = want.PathSet{ .all = {} };
    const not_all = want.PathSet{ .NOT = &all };
    try std.testing.expect(not_all.isEmpty());
    try std.testing.expect(!not_all.intersects(.all));
    try std.testing.expect(set.intersects(.{ .prefix = "src/" }));
    try std.testing.expect(!set.intersects(.{ .prefix = "docs/" }));

    // Recursive wire round-trip, including value check/sync through the Tree.
    const av = try exec.task_marshaller.makeAnyValue(want.PathSet, io, rw.wo(), set);
    var got = try exec.task_marshaller.unwrapAnyValue(want.PathSet, io, alloc, rw.ro(), av);
    defer got.destroy(alloc);
    try std.testing.expect(got.contains("src/main.go"));
    try std.testing.expect(!got.contains("src/skip.go"));

    var dst = stores.Mem.init(alloc);
    defer dst.deinit();
    try exec.task_marshaller.sync(want.PathSet, io, alloc, rw.ro(), dst.wo(), set);

    // The recursive Spore paths package constructs the same Shape; a WANT
    // using paths.and/paths.not unwraps into the host PathSet.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();
    var f = try PlanFixture.init(aalloc, &.{
        .{ .path = "WANT", .data =
        \\paths = (#import "want:build/paths")
        \\.deps = []
        \\.allow = [
        \\  {(paths.and [(paths.prefix "src/") (paths.suffix ".go") (paths.not (paths.unit "src/skip.go"))]), ["X"]},
        \\]
        \\
        },
    });
    defer f.deinit();
    const plan = try f.plan(aalloc);
    try std.testing.expectEqual(@as(usize, 1), plan.allow_grants.len);
    try std.testing.expect(plan.allow_grants[0].paths.contains("src/main.go"));
    try std.testing.expect(!plan.allow_grants[0].paths.contains("src/skip.go"));
    try std.testing.expect(!plan.allow_grants[0].paths.contains("src/main.rs"));
    try std.testing.expect(!plan.allow_grants[0].paths.contains("docs/a.go"));

    // A Spore-built value also syncs cleanly to another store (matching the
    // recursive List[Ref[Self]] store keys).
    var dst2 = stores.Mem.init(alloc);
    defer dst2.deinit();
    try exec.task_marshaller.sync(want.PathSet, io, alloc, f.system.store.rw().ro(), dst2.wo(), plan.allow_grants[0].paths);
}

fn checkPlanValidatesModule() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
        .{ .path = "gen.wants", .data =
        \\paths = (#import "want:build/paths")
        \\ns = (#import "core:ns")
        \\.targets = [{.input = [] .output = [(paths.unit "out.txt")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }}]
        \\
        },
        .{ .path = "hello.txt.want", .data = planUnitSnippet },
    });
    defer f.deinit();

    const plan = try f.plan(alloc);

    // One target per planning file, in path order.
    try std.testing.expectEqual(@as(usize, 2), plan.targets.len);
    // The multi file's target: provenance and declared output.
    try std.testing.expectEqualStrings("gen.wants", plan.targets[0].defined_at.path);
    try std.testing.expectEqual(@as(usize, 1), plan.targets[0].output.len);
    try std.testing.expect(plan.targets[0].output[0].contains("out.txt"));
    // The unit file's target: the derived output path hello.txt.
    try std.testing.expectEqualStrings("hello.txt.want", plan.targets[1].defined_at.path);
    try std.testing.expectEqual(@as(usize, 1), plan.targets[1].output.len);
    try std.testing.expect(plan.targets[1].output[0].contains("hello.txt"));
}

fn checkPlanOptionalSink() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    {
        // A unit file that exports .sink contributes one Sink naming its
        // target.
        var f = try PlanFixture.init(alloc, &.{
            .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
            .{ .path = "sink.txt.want", .data = planSinkSnippet },
        });
        defer f.deinit();

        const plan = try f.plan(alloc);
        try std.testing.expectEqual(@as(usize, 1), plan.targets.len);
        try std.testing.expectEqual(@as(usize, 1), plan.sinks.len);
        try std.testing.expectEqual(@as(u32, 0), plan.sinks[0].target);
        // The sink compiled to a real Proc.
        try std.testing.expect(plan.sinks[0].work.prog.has_data);
    }
    {
        // A unit file without .sink contributes no Sink (the export is
        // optional; the file still parses).
        var f = try PlanFixture.init(alloc, &.{
            .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
            .{ .path = "hello.txt.want", .data = planUnitSnippet },
        });
        defer f.deinit();

        const plan = try f.plan(alloc);
        try std.testing.expectEqual(@as(usize, 1), plan.targets.len);
        try std.testing.expectEqual(@as(usize, 0), plan.sinks.len);
    }
}

fn checkPlanBadSink() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // .sink is compiled against build.SinkCtx (Proc[SinkCtx] Unit), so a
    // non-proc export fails the compile with that file's diagnostics.
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
        .{ .path = "bad.want", .data = badSinkSnippet },
    });
    defer f.deinit();

    const msg = try f.planFailure(alloc);
    try std.testing.expect(std.mem.indexOf(u8, msg, "bad.want:") != null);
}

fn checkPlanRemapsSink() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
        // The consumer sorts first but needs the producer, whose unit file
        // carries a sink; after the sort the sink must name the producer's
        // new index.
        .{ .path = "a.want", .data =
        \\ns = (#import "core:ns")
        \\build = (#import "want:build")
        \\.input = [{.unit = "./z"}]
        \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.pick jc ctx.input "z") }
        \\
        },
        .{ .path = "z.want", .data = planSinkSnippet },
    });
    defer f.deinit();

    const plan = try f.plan(alloc);
    try std.testing.expectEqual(@as(usize, 2), plan.targets.len);
    // The producer (and its sink's target) moved to index 0.
    try std.testing.expectEqualStrings("z.want", plan.targets[0].defined_at.path);
    try std.testing.expectEqualStrings("a.want", plan.targets[1].defined_at.path);
    try std.testing.expectEqual(@as(usize, 1), plan.sinks.len);
    try std.testing.expectEqual(@as(u32, 0), plan.sinks[0].target);
}

fn checkPlanUnqualifiedImport() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // A planning file is an ordinary member of the module source, so it can
    // import another package in the module with a bare, colon-less path. The
    // spore stdlib still needs its "core:" prefix.
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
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
    defer f.deinit();

    const plan = try f.plan(alloc);

    try std.testing.expectEqual(@as(usize, 1), plan.targets.len);
    try std.testing.expectEqualStrings("hello.txt.want", plan.targets[0].defined_at.path);
    // The do proc compiled, so the module import resolved.
    try std.testing.expect(plan.targets[0].work.prog.has_data);
}

fn checkPlanDepProcSource() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The WANT declares a custom dep: its proc picks the module's "custom"
    // subtree (through the build context's jobs port, so the dep runs as a
    // child job) and the planner registers the result as the "custom:"
    // source. The planning file imports a package from it.
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data =
        \\build = (#import "want:build")
        \\.deps = [
        \\    {"custom", \(ctx: Ctx) FS { (build.pick ctx.jobs ctx.input "custom") }},
        \\]
        \\
        },
        .{ .path = "custom/pkgs/pkgs.sp", .data =
        \\.answer = \() B8 {7}
        \\
        },
        .{ .path = "hello.txt.want", .data =
        \\pkgs = (#import "custom:pkgs")
        \\ns = (#import "core:ns")
        \\.input = []
        \\.do = \(ctx: ns.NS) AnyValue { (#anyValue (pkgs.answer)) }
        \\
        },
    });
    defer f.deinit();

    const plan = try f.plan(alloc);

    try std.testing.expectEqual(@as(usize, 1), plan.targets.len);
    // The do proc compiled, so the dep's package resolved from "custom:".
    try std.testing.expect(plan.targets[0].work.prog.has_data);
}

fn checkPlanInvalidDepNames() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const cases = [_]struct { want: []const u8, msg: []const u8 }{
        // An empty name has no source prefix to register under.
        .{ .want = ".deps = [{\"\", \\(_: Ctx) FS LATEST}]", .msg = "must not be empty" },
        // A name declared twice would make the source registry ambiguous.
        .{ .want = ".deps = [{\"dup\", \\(_: Ctx) FS LATEST}, {\"dup\", \\(_: Ctx) FS LATEST}]", .msg = "declared twice" },
        // "core" is the spore stdlib's reserved namespace.
        .{ .want = ".deps = [{\"core\", \\(_: Ctx) FS LATEST}]", .msg = "reserved" },
        // A ':' would make the source prefix ambiguous.
        .{ .want = ".deps = [{\"a:b\", \\(_: Ctx) FS LATEST}]", .msg = "must not contain ':'" },
    };
    for (cases) |case| {
        var f = try PlanFixture.init(alloc, &.{
            .{ .path = "WANT", .data = case.want },
        });
        defer f.deinit();

        const msg = try f.planFailure(alloc);
        try std.testing.expect(std.mem.indexOf(u8, msg, case.msg) != null);
    }
}

fn checkPlanFailedDepProc() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The dep's proc picks a path the module does not hold: the pick faults,
    // so the dep's job fails and the plan reports which dep failed.
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data =
        \\build = (#import "want:build")
        \\.deps = [
        \\    {"missing", \(ctx: Ctx) FS { (build.pick ctx.jobs ctx.input "nope") }},
        \\]
        \\
        },
    });
    defer f.deinit();

    const msg = try f.planFailure(alloc);
    try std.testing.expect(std.mem.indexOf(u8, msg, "dep \"missing\" failed") != null);
}

fn checkPlanComputesNeeds() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
        // The consumer is listed first; the producer (listed second) writes
        // the file the consumer reads, so the plan must order them.
        .{ .path = "gen.wants", .data =
        \\paths = (#import "want:build/paths")
        \\ns = (#import "core:ns")
        \\.targets = [
        \\  {.input = [(paths.unit "mid.gen")] .output = [(paths.unit "out.gen")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }},
        \\  {.input = [(paths.unit "seed.txt")] .output = [(paths.unit "mid.gen")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }}
        \\]
        \\
        },
        .{ .path = "seed.txt", .data = "seed" },
    });
    defer f.deinit();

    const plan = try f.plan(alloc);

    // The consumer needs the producer and the producer needs nothing, so the
    // topological sort puts the producer first and rewrites the consumer's
    // need to its new index.
    try std.testing.expectEqual(@as(usize, 2), plan.targets.len);
    try std.testing.expectEqualStrings("mid.gen", plan.targets[0].output[0].unit);
    try std.testing.expectEqual(@as(usize, 0), plan.targets[0].needs.len);
    try std.testing.expectEqualStrings("out.gen", plan.targets[1].output[0].unit);
    try std.testing.expectEqual(@as(usize, 1), plan.targets[1].needs.len);
    try std.testing.expectEqual(@as(u32, 0), plan.targets[1].needs[0]);
}

fn checkPlanSelectsTargets() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Four targets: a producer, a consumer that reads the producer's output,
    // an independent multi target, and a unit target whose whole result is a
    // subtree. The plan orders them producer, consumer, independent, unit
    // (the ready targets keep path order; the consumer follows its need).
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
        .{ .path = "gen.wants", .data =
        \\paths = (#import "want:build/paths")
        \\ns = (#import "core:ns")
        \\.targets = [
        \\  {.input = [(paths.unit "mid.gen")] .output = [(paths.unit "out.gen")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }},
        \\  {.input = [(paths.unit "seed.txt")] .output = [(paths.unit "mid.gen")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }},
        \\  {.input = [] .output = [(paths.unit "other.txt")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }}
        \\]
        \\
        },
        .{ .path = "seed.txt", .data = "seed" },
        .{ .path = "tree.want", .data = planUnitSnippet },
    });
    defer f.deinit();

    const plan = try f.plan(alloc);
    try std.testing.expectEqual(@as(usize, 4), plan.targets.len);
    try std.testing.expectEqualStrings("mid.gen", plan.targets[0].output[0].unit);
    try std.testing.expectEqualStrings("out.gen", plan.targets[1].output[0].unit);
    try std.testing.expectEqualStrings("other.txt", plan.targets[2].output[0].unit);
    try std.testing.expectEqualStrings("tree", plan.targets[3].output[0].unit);

    // A query for the consumer's output selects it and the producer it needs,
    // but not the independent or unit targets.
    {
        const selected = try want.Planner.selectTargets(alloc, plan.targets, &.{.{ .unit = "out.gen" }});
        defer alloc.free(selected);
        try std.testing.expectEqualSlices(bool, &.{ true, true, false, false }, selected);
    }
    // A path under the unit target's derived output matches the unit target:
    // its whole produced tree lands beneath that path.
    {
        const selected = try want.Planner.selectTargets(alloc, plan.targets, &.{.{ .unit = "tree/sub/file" }});
        defer alloc.free(selected);
        try std.testing.expectEqualSlices(bool, &.{ false, false, false, true }, selected);
    }
    // A suffix query matches the multi target that declares the suffix, and
    // conservatively the unit target, whose tree could contain any path.
    {
        const selected = try want.Planner.selectTargets(alloc, plan.targets, &.{.{ .suffix = ".txt" }});
        defer alloc.free(selected);
        try std.testing.expectEqualSlices(bool, &.{ false, false, true, true }, selected);
    }
    // An empty query (the default) and `all` select every target.
    {
        const selected = try want.Planner.selectTargets(alloc, plan.targets, &.{});
        defer alloc.free(selected);
        try std.testing.expectEqualSlices(bool, &.{ true, true, true, true }, selected);
    }
    {
        const selected = try want.Planner.selectTargets(alloc, plan.targets, &.{.all});
        defer alloc.free(selected);
        try std.testing.expectEqualSlices(bool, &.{ true, true, true, true }, selected);
    }
}

fn checkPlanPrefixQueryMatchesMultiOutput() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // A multi wantfile in a subdirectory with concrete outputs (unit and
    // prefix) alongside a similarly named sibling. `want ls dir` queries the
    // directory with a trailing-slash prefix, so that prefix must match the
    // multi targets' outputs beneath it and only those.
    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
        .{ .path = "sub/gen.wants", .data =
        \\paths = (#import "want:build/paths")
        \\ns = (#import "core:ns")
        \\.targets = [
        \\  {.input = [] .output = [(paths.unit "dist/gen.txt")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }},
        \\  {.input = [] .output = [(paths.unit "distractor.txt")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }},
        \\  {.input = [] .output = [(paths.prefix "out/")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }},
        \\  {.input = [] .output = [(paths.unit "other/file.txt")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }}
        \\]
        \\
        },
    });
    defer f.deinit();

    const plan = try f.plan(alloc);
    try std.testing.expectEqual(@as(usize, 4), plan.targets.len);

    // A trailing-slash prefix (the form `want ls` sends) selects the concrete
    // multi output under that directory, not its similarly-prefixed sibling
    // or targets elsewhere.
    {
        const selected = try want.Planner.selectTargets(alloc, plan.targets, &.{.{ .prefix = "sub/dist/" }});
        defer alloc.free(selected);
        try std.testing.expectEqualSlices(bool, &.{ true, false, false, false }, selected);
    }
    // A prefix output is selected directly as well.
    {
        const selected = try want.Planner.selectTargets(alloc, plan.targets, &.{.{ .prefix = "sub/out/" }});
        defer alloc.free(selected);
        try std.testing.expectEqualSlices(bool, &.{ false, false, true, false }, selected);
    }
    // A raw prefix without a trailing slash (PathSet.prefix's byte-prefix
    // semantics, as in `sub/dist*`) matches both the concrete file and the
    // sibling whose path starts with those bytes.
    {
        const selected = try want.Planner.selectTargets(alloc, plan.targets, &.{.{ .prefix = "sub/dist" }});
        defer alloc.free(selected);
        try std.testing.expectEqualSlices(bool, &.{ true, true, false, false }, selected);
    }
    // The parent directory prefix selects every target under it.
    {
        const selected = try want.Planner.selectTargets(alloc, plan.targets, &.{.{ .prefix = "sub/" }});
        defer alloc.free(selected);
        try std.testing.expectEqualSlices(bool, &.{ true, true, true, true }, selected);
    }
    // A file's own trailing-slash prefix names paths beneath the file, not the
    // file itself, and an unrelated prefix selects nothing.
    {
        const selected = try want.Planner.selectTargets(alloc, plan.targets, &.{.{ .prefix = "sub/dist/gen.txt/" }});
        defer alloc.free(selected);
        try std.testing.expectEqualSlices(bool, &.{ false, false, false, false }, selected);
    }
}

fn checkPlanCycle() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
        // Each target reads the file the other writes: a need cycle.
        .{ .path = "cycle.wants", .data =
        \\paths = (#import "want:build/paths")
        \\ns = (#import "core:ns")
        \\.targets = [
        \\  {.input = [(paths.unit "b.gen")] .output = [(paths.unit "a.gen")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }},
        \\  {.input = [(paths.unit "a.gen")] .output = [(paths.unit "b.gen")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }}
        \\]
        \\
        },
    });
    defer f.deinit();

    const msg = try f.planFailure(alloc);
    try std.testing.expect(std.mem.indexOf(u8, msg, "cycle") != null);
}

fn checkPlanSubmoduleNeeds() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
        .{ .path = "gen.wants", .data =
        \\paths = (#import "want:build/paths")
        \\ns = (#import "core:ns")
        \\.targets = [{.input = [(paths.unit "sub/out.txt")] .output = [(paths.unit "out.gen")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }}]
        \\
        },
    });
    defer f.deinit();
    f.submods = &.{"sub"};

    const plan = try f.plan(alloc);

    // The plan carries the submodule list it was planned against, and the
    // target that reads a path under "sub" needs that submodule.
    try std.testing.expectEqual(@as(usize, 1), plan.submods.len);
    try std.testing.expectEqualStrings("sub", plan.submods[0]);
    try std.testing.expectEqual(@as(usize, 1), plan.targets.len);
    try std.testing.expectEqual(@as(usize, 1), plan.targets[0].need_submodules.len);
    try std.testing.expectEqual(@as(u32, 0), plan.targets[0].need_submodules[0]);
}

fn checkPlanInputSpecs() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
        .{ .path = "gen.wants", .data =
        \\paths = (#import "want:build/paths")
        \\ns = (#import "core:ns")
        \\.targets = [{.input = [(paths.unit "sub/a.txt") (paths.unit "other/b.txt") (paths.prefix "sub/dir/") (paths.suffix ".pb.go")] .output = [(paths.unit "out.gen")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }}]
        \\
        },
    });
    defer f.deinit();
    f.submods = &.{"sub"};

    const plan = try f.plan(alloc);

    // The reads that could name a path in "sub" narrow its build: the unit,
    // the prefix and the suffix all reach it, in plan order; the unit naming
    // another directory does not.
    var reads = std.array_list.Managed(want.PathSet).init(alloc);
    defer reads.deinit();
    try want.Planner.appendReadSpecsInSubmodule(alloc, plan.targets[0], "sub", &reads);
    try std.testing.expectEqual(@as(usize, 3), reads.items.len);
    try std.testing.expectEqualStrings("sub/a.txt", reads.items[0].unit);
    try std.testing.expectEqualStrings("sub/dir/", reads.items[1].prefix);
    try std.testing.expectEqualStrings(".pb.go", reads.items[2].suffix);
}

fn checkPlanSubmoduleQuery() anyerror!void {
    const alloc = std.testing.allocator;
    const Tag = std.meta.Tag(want.PathSet);
    const Want = struct { tag: Tag, path: []const u8 = "" };
    const Case = struct {
        spec: want.PathSet,
        root: []const u8,
        want: []const Want,
    };
    const cases = [_]Case{
        // A unit spec is re-rooted inside the submodule.
        .{ .spec = .{ .unit = "sub/a.txt" }, .root = "sub", .want = &.{.{ .tag = .unit, .path = "a.txt" }} },
        // Specs naming nothing under the root are dropped.
        .{ .spec = .{ .unit = "other/a.txt" }, .root = "sub", .want = &.{} },
        .{ .spec = .{ .unit = "sub" }, .root = "sub", .want = &.{} },
        .{ .spec = .{ .prefix = "other/" }, .root = "sub", .want = &.{} },
        .{ .spec = .empty, .root = "sub", .want = &.{} },
        // A prefix under the root narrows; at or above the root it covers the
        // whole submodule.
        .{ .spec = .{ .prefix = "sub/out/" }, .root = "sub", .want = &.{.{ .tag = .prefix, .path = "out/" }} },
        .{ .spec = .{ .prefix = "sub/" }, .root = "sub", .want = &.{.{ .tag = .all }} },
        .{ .spec = .{ .prefix = "sub" }, .root = "sub", .want = &.{.{ .tag = .all }} },
        .{ .spec = .{ .prefix = "s" }, .root = "sub", .want = &.{.{ .tag = .all }} },
        // A suffix (and all) reads the same at any depth.
        .{ .spec = .{ .suffix = ".pb.go" }, .root = "sub", .want = &.{.{ .tag = .suffix, .path = ".pb.go" }} },
        .{ .spec = .all, .root = "sub", .want = &.{.{ .tag = .all }} },
    };
    for (cases) |case| {
        const got = try want.Planner.submoduleQuery(alloc, &.{case.spec}, case.root);
        defer {
            for (got) |*spec| spec.destroy(alloc);
            alloc.free(got);
        }
        try std.testing.expectEqual(case.want.len, got.len);
        for (case.want, got) |w, g| {
            try std.testing.expectEqual(w.tag, std.meta.activeTag(g));
            switch (g) {
                .unit, .prefix, .suffix => |p| try std.testing.expectEqualStrings(w.path, p),
                else => {},
            }
        }
    }

    // The whole-module build (an empty query) selects everything, and the
    // specs are OR'd like the parent's.
    const all = try want.Planner.submoduleQuery(alloc, &.{}, "sub");
    defer alloc.free(all);
    try std.testing.expectEqual(@as(usize, 1), all.len);
    try std.testing.expectEqual(Tag.all, std.meta.activeTag(all[0]));

    const both = try want.Planner.submoduleQuery(alloc, &.{ .{ .unit = "sub/a" }, .{ .suffix = ".txt" } }, "sub");
    defer {
        for (both) |*spec| spec.destroy(alloc);
        alloc.free(both);
    }
    try std.testing.expectEqual(@as(usize, 2), both.len);
    try std.testing.expectEqualStrings("a", both[0].unit);
    try std.testing.expectEqualStrings(".txt", both[1].suffix);
}

fn checkPlanWriteIntoSubmodule() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
        .{ .path = "gen.wants", .data =
        \\paths = (#import "want:build/paths")
        \\ns = (#import "core:ns")
        \\.targets = [{.input = [] .output = [(paths.unit "sub/out.gen")] .do = \(ctx: ns.NS) AnyValue { (#anyValue {}) }}]
        \\
        },
        .{ .path = "sub/WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
    });
    defer f.deinit();
    f.submods = &.{"sub"};

    const msg = try f.planFailure(alloc);
    try std.testing.expect(std.mem.indexOf(u8, msg, "writes into submodule") != null);
}

fn checkPlanOutputOverwritesSource() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
        .{ .path = "hello.txt", .data = "already here" },
        .{ .path = "hello.txt.want", .data = planUnitSnippet },
    });
    defer f.deinit();

    const plan = try f.plan(alloc);
    const issues = try want.validatePlan(std.testing.io, alloc, f.system.store.rw().ro(), f.root, plan);
    try std.testing.expect(issues != null);
    try std.testing.expect(std.mem.indexOf(u8, issues.?, "output 'hello.txt' already exists in the source tree") != null);
}

fn checkPlanOverlappingOutputs() anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var f = try PlanFixture.init(alloc, &.{
        .{ .path = "WANT", .data = "{.deps = [{\"want\", \\(_: Ctx) FS LATEST}]}" },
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
    defer f.deinit();

    const plan = try f.plan(alloc);
    const issues = try want.validatePlan(std.testing.io, alloc, f.system.store.rw().ro(), f.root, plan);
    try std.testing.expect(issues != null);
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

// buildMetadataSnippet is a unit wantfile whose do proc branches on the build
// metadata: with a non-empty namespace it picks input.txt into the derived
// output, with an empty one it returns an empty directory instead. The
// derived output is produced only when the target's BuildCtx carried
// metadata.
const buildMetadataSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.unit = "./input.txt"}]
    \\.do = \(ctx: build.Ctx) build.FS {
    \\  jc = ctx.jobs
    \\  (#match (ns.len ctx.metadata) {
    \\      0 => (build.emptyDir jc),
    \\      _ => (build.pick jc ctx.input "input.txt"),
    \\  })
    \\}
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
    \\  (build.fsAssemble jc [(build.ent "blob" (build.pick jc ctx.input "input.txt"))])
    \\}
    \\
;

// readTreeSnippet reads the directory output of the hello.txt.want tree
// producer through a prefix input, the way the build wantfiles read
// build/zig-pkg: the produced tree lands beneath the producer's output path,
// and the consumer picks that path back out of its input tree. The `.want`
// suffix also pulls in the producer's planning file, a sibling that sorts
// between hello.txt and the hello.txt/... subtree — pick must skip it, as it
// must skip build/zig-pkg.want beside build/zig-pkg in the real build.
const readTreeSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\paths = (#import "want:build/paths")
    \\.input = [{.prefix = "./hello.txt/"}, {.suffix = ".want"}]
    \\.do = \(ctx: build.Ctx) build.FS {
    \\  jc = ctx.jobs
    \\  (build.pickRoot jc ctx.input "hello.txt")
    \\}
    \\
;

// pickDirSnippet re-roots a source subtree, so its produced FS carries an
// explicit directory root entry ("" with the directory mode) and stored
// directory child entries. The unit output must keep the root as
// "pick-dir/" so the output tree still sorts before its children.
const pickDirSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\paths = (#import "want:build/paths")
    \\.input = [{.prefix = "./src/"}]
    \\.do = \(ctx: build.Ctx) build.FS {
    \\  jc = ctx.jobs
    \\  (build.pickRoot jc ctx.input "src")
    \\}
    \\
;

// The old build tests moved into the "Build" table at the end of this file:
// a trivial unit target, a tree return, a multi target with a suffix output,
// and a module with extra plain sources are all table cases. The merged-output
// assertions (hello.txt/blob, sub/out.gen) return when the build merges its
// target results into an output tree.

/// liveSource reads a source file straight off disk: the writeFiles cache
/// does not track .sp inputs, so tests use the live files instead of the
/// embedded stdlib.
fn liveSource(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    const srcdir = try std.Io.Dir.cwd().openDir(std.testing.io, ".", .{ .iterate = true });
    defer srcdir.close(std.testing.io);
    return srcdir.readFileAlloc(std.testing.io, path, alloc, .unlimited);
}

/// PlanCase is one row of the "plan" table: a named check function that builds
/// its own fixture (a fresh module tree in a fresh System) and asserts on the
/// resulting plan. The rows are independent, so the table runs several at once.
const PlanCase = struct {
    name: []const u8,
    run: *const fn () anyerror!void,
};

fn runPlanCase(io: std.Io, alloc: std.mem.Allocator, case: PlanCase) anyerror!void {
    _ = io;
    _ = alloc;
    return case.run();
}

// The toy plan tests in one parallel table. Each row owns a System and a tmp
// dir, and its assertions live in the named check functions above; running them
// in bounded batches keeps the suite's wall time down without unbounded memory
// growth (each row compiles spore).
test "plan" {
    const cases = [_]PlanCase{
        .{ .name = "bad module config diagnostics", .run = checkPlanBadModuleConfig },
        .{ .name = "allow grants", .run = checkPlanAllowGrants },
        .{ .name = "no allow", .run = checkPlanNoAllow },
        .{ .name = "validates a module", .run = checkPlanValidatesModule },
        .{ .name = "optional sink", .run = checkPlanOptionalSink },
        .{ .name = "non-proc sink", .run = checkPlanBadSink },
        .{ .name = "remaps sink", .run = checkPlanRemapsSink },
        .{ .name = "unqualified import", .run = checkPlanUnqualifiedImport },
        .{ .name = "dep proc source", .run = checkPlanDepProcSource },
        .{ .name = "invalid dep names", .run = checkPlanInvalidDepNames },
        .{ .name = "failed dep proc", .run = checkPlanFailedDepProc },
        .{ .name = "computes needs", .run = checkPlanComputesNeeds },
        .{ .name = "selects targets", .run = checkPlanSelectsTargets },
        .{ .name = "prefix query matches multi output", .run = checkPlanPrefixQueryMatchesMultiOutput },
        .{ .name = "cycle of needs", .run = checkPlanCycle },
        .{ .name = "submodule needs", .run = checkPlanSubmoduleNeeds },
        .{ .name = "submodule input specs", .run = checkPlanInputSpecs },
        .{ .name = "submodule query", .run = checkPlanSubmoduleQuery },
        .{ .name = "write into submodule", .run = checkPlanWriteIntoSubmodule },
        .{ .name = "output overwrites source", .run = checkPlanOutputOverwritesSource },
        .{ .name = "overlapping outputs", .run = checkPlanOverlappingOutputs },
    };
    // Rows are independent, so run them a few at a time: a batch of six keeps
    // memory bounded while filling the machine.
    try test_table.run(sys.testIo(), std.testing.allocator, &cases, runPlanCase, 10);
}

// The live build wantfiles (build/check.want, build/execs.want, build/test.want
// and the example module) are exercised by `./want.sh build` itself, so they are
// deliberately not planned from the test suite: a full build is the real check
// that the project's own planning files still type-check. The toy plan tests
// above and the Build table below cover the planner's behavior in isolation.

test "shapeResult rejects an undeclared output path" {
    const alloc = std.testing.allocator;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = try wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(std.testing.io, "other.txt", 0o100644, "surprise");
    const produced = try (try w.flush(std.testing.io)).clone(std.testing.allocator);
    defer produced.deinit(alloc);

    const zero_proc = exec.want_exec.Work{
        .prog = std.mem.zeroes(myc.AnyProg),
    };
    const t = want.Target{
        .input = &.{},
        .output = &.{.{ .unit = "out.txt" }},
        .defined_at = .{ .path = "gen.wants", .n = 0 },
        .unit = 0,
        .work = zero_proc,
        .needs = &.{},
    };
    var undeclared: ?[]u8 = null;
    try std.testing.expectError(error.UndeclaredOutput, want.shapeResult(alloc, std.testing.io, store.ro(), t, produced, &undeclared));
    try std.testing.expectEqualStrings("other.txt", undeclared.?);
    alloc.free(undeclared.?);
}

test "Build placeResult shifts a unit result and filters a multi result" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    const zero_proc = want.Work{ .prog = std.mem.zeroes(myc.AnyProg) };

    // A unit target's produced FS shifts beneath its derived output path:
    // the flat root file lands exactly there, deeper entries beneath it.
    var w = try wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "", 0o100644, "app");
    try w.putFile(io, "blob", 0o100644, "data");
    const produced = try (try w.flush(io)).clone(std.testing.allocator);
    defer produced.deinit(alloc);

    const unit_target = want.Target{
        .input = &.{},
        .output = &.{.{ .unit = "app" }},
        .defined_at = .{ .path = "build/app.want", .n = 0 },
        .unit = 1,
        .work = zero_proc,
        .needs = &.{},
    };
    const placed = try want.placeResult(io, alloc, store.rw(), unit_target, produced);
    defer placed.deinit(alloc);
    const app = try wantfs.readFileAlloc(io, alloc, store.ro(), placed, "build/app");
    defer alloc.free(app);
    try std.testing.expectEqualStrings("app", app);
    const blob = try wantfs.readFileAlloc(io, alloc, store.ro(), placed, "build/app/blob");
    defer alloc.free(blob);
    try std.testing.expectEqualStrings("data", blob);

    // A multi target's result keeps only its declared outputs and shifts
    // beneath the .wants file's directory.
    var pw = try wantfs.Writer.init(alloc, store.wo());
    defer pw.deinit();
    try pw.putFile(io, "out.gen", 0o100644, "gen");
    try pw.putFile(io, "secret.txt", 0o100644, "secret");
    const produced2 = try (try pw.flush(io)).clone(std.testing.allocator);
    defer produced2.deinit(alloc);

    const multi_target = want.Target{
        .input = &.{},
        .output = &.{.{ .suffix = ".gen" }},
        .defined_at = .{ .path = "sub/gen.wants", .n = 0 },
        .unit = 0,
        .work = zero_proc,
        .needs = &.{},
    };
    const placed2 = try want.placeResult(io, alloc, store.rw(), multi_target, produced2);
    defer placed2.deinit(alloc);
    const gen = try wantfs.readFileAlloc(io, alloc, store.ro(), placed2, "sub/out.gen");
    defer alloc.free(gen);
    try std.testing.expectEqualStrings("gen", gen);
    // The undeclared path is dropped, not shifted.
    try std.testing.expectError(error.MissingInfoEntry, wantfs.readFileAlloc(io, alloc, store.ro(), placed2, "sub/secret.txt"));
}

test "Build inputTree merges module sources with needed results" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    // The module sources hold one of the target's inputs and an unrelated
    // file; the producer's placed result holds the other input.
    var w = try wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "other.txt", 0o100644, "other");
    try w.putFile(io, "seed.txt", 0o100644, "from source");
    const srcfs = try (try w.flush(io)).clone(std.testing.allocator);
    defer srcfs.deinit(alloc);

    var pw = try wantfs.Writer.init(alloc, store.wo());
    defer pw.deinit();
    try pw.putFile(io, "mid.gen", 0o100644, "from producer");
    const produced = try (try pw.flush(io)).clone(std.testing.allocator);
    defer produced.deinit(alloc);

    const zero_proc = want.Work{ .prog = std.mem.zeroes(myc.AnyProg) };
    const consumer = want.Target{
        .input = &.{ .{ .unit = "seed.txt" }, .{ .unit = "mid.gen" } },
        .output = &.{.{ .unit = "out.gen" }},
        .defined_at = .{ .path = "gen.wants", .n = 0 },
        .unit = 0,
        .work = zero_proc,
        .needs = &.{},
    };

    // inputTree's filtered parts and merged result are transient; an arena
    // frees them together (their allocator is the Build's state arena in
    // production).
    var tree_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tree_arena.deinit();
    const input = try want.inputTree(io, tree_arena.allocator(), store.rw(), srcfs, consumer, &.{.{ .seg = produced }});

    // Only the declared inputs are visible: seed.txt from the source tree and
    // mid.gen from the producer; other.txt is filtered out.
    const seed = try wantfs.readFileAlloc(io, alloc, store.ro(), input, "seed.txt");
    defer alloc.free(seed);
    try std.testing.expectEqualStrings("from source", seed);
    const mid = try wantfs.readFileAlloc(io, alloc, store.ro(), input, "mid.gen");
    defer alloc.free(mid);
    try std.testing.expectEqualStrings("from producer", mid);
    try std.testing.expectError(error.MissingInfoEntry, wantfs.readFileAlloc(io, alloc, store.ro(), input, "other.txt"));
}

// -- Build table ---------------------------------------------------------

/// segment builds a wantfs.Segment from a hardcoded entry list (see `file`):
/// entries must be in ascending key order and every extent ref must already
/// exist in `wo`.
fn segment(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, entries: []const wantfs.Entry) !wantfs.Segment {
    var w = try wantfs.Writer.init(alloc, wo);
    defer w.deinit();
    for (entries) |entry| try w.push(io, entry);
    return (try w.flush(io)).clone(alloc);
}

/// file builds the entries naming a regular file at `path` — its info entry,
/// then a single extent — posting `data` to `wo` as the content blob.
fn file(io: std.Io, wo: stores.WO, path: []const u8, mode: u32, data: []const u8) ![2]wantfs.Entry {
    const cid = try wantfs.postBytes(io, wo, data);
    return .{
        .{
            .key = .{ .path = path, .end_at = 0 },
            .value = .{ .info = .{ .mode = mode } },
        },
        .{
            .key = .{ .path = path, .end_at = @intCast(data.len) },
            .value = .{ .extent = .{ .ref = cid, .len = @intCast(data.len) } },
        },
    };
}

/// build_errors are the application errors a build job reports; a job
/// Failure's code names one of them.
const build_errors = [_]anyerror{
    error.NotAModule,
    error.InvalidModuleConfig,
    error.PlanFailed,
    error.InvalidPlan,
    error.BuildFailed,
    error.SubbuildFailed,
    error.DuplicateOutput,
    error.MissingAllow,
};

/// buildError maps a build job's err payload back to an error value: a
/// Failure payload (a failed plan, &c.) maps by its code, while the Output
/// payload of a build whose targets failed maps to error.BuildFailed.
fn buildError(system: *sys.System, val: myc.AnyValue) anyerror {
    const io = system.io;
    const alloc = system.alloc;
    const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
    const fail = exec.task_marshaller.unwrapAnyValue(PlainFailure, io, alloc, system.store.rw().ro(), val) catch return error.BuildFailed;
    defer alloc.free(fail.code);
    defer alloc.free(fail.message);
    defer alloc.free(fail.trace);
    inline for (build_errors) |e| {
        if (std.mem.eql(u8, fail.code, @errorName(e))) return e;
    }
    return error.BuildFailed;
}

/// runBuildOutput runs `srcfs` as a root want.build job in `system` with the
/// given build query and returns the build's Output, or its error. It is a
/// workspace build: no metadata.
fn runBuildOutput(system: *sys.System, srcfs: wantfs.Segment, query: []const want.PathSet, publish: bool) anyerror!want.Output {
    return runBuildOutputFull(system, srcfs, query, publish, &.{}, null);
}

/// findJobByOp returns the first job in `root`'s subtree (root excluded)
/// whose op name is `op`, or error.JobNotFound. The caller allocates the
/// child snapshots from `alloc`.
fn findJobByOp(io: std.Io, alloc: std.mem.Allocator, root: *sys.Job, op: []const u8) !*sys.Job {
    root.children_lock.lockUncancelable(io);
    const ch = root.children orelse {
        root.children_lock.unlock(io);
        return error.JobNotFound;
    };
    const n = ch.jobs.items.len;
    const kids = try alloc.alloc(*sys.Job, n);
    @memcpy(kids, ch.jobs.items);
    root.children_lock.unlock(io);
    defer alloc.free(kids);

    for (kids) |kid| {
        if (std.mem.eql(u8, kid.info().opName(), op)) return kid;
        if (findJobByOp(io, alloc, kid, op) catch null) |found| return found;
    }
    return error.JobNotFound;
}

/// directJobByOp returns the direct child of `root` whose op name is `op`, or
/// null. Unlike findJobByOp it does not descend, so it finds a build's own
/// child (a target or a sub-build) rather than a dep or target descendant.
fn directJobByOp(io: std.Io, alloc: std.mem.Allocator, root: *sys.Job, op: []const u8) !?*sys.Job {
    root.children_lock.lockUncancelable(io);
    const ch = root.children orelse {
        root.children_lock.unlock(io);
        return null;
    };
    const n = ch.jobs.items.len;
    const kids = try alloc.alloc(*sys.Job, n);
    @memcpy(kids, ch.jobs.items);
    root.children_lock.unlock(io);
    defer alloc.free(kids);

    for (kids) |kid| {
        if (std.mem.eql(u8, kid.info().opName(), op)) return kid;
    }
    return null;
}

/// runBuildOutputMeta is runBuildOutput with an optional metadata namespace:
/// null is the empty namespace, a value is what `build-git` would pass.
fn runBuildOutputMeta(system: *sys.System, srcfs: wantfs.Segment, query: []const want.PathSet, publish: bool, metadata: ?myccanon.NS) anyerror!want.Output {
    return runBuildOutputFull(system, srcfs, query, publish, &.{}, metadata);
}

/// runBuildOutputFull runs `srcfs` as a root want.build job in `system` with
/// the given build query, combined parameter env, and metadata namespace (null
/// means the empty namespace) and returns the build's Output, or its error.
fn runBuildOutputFull(system: *sys.System, srcfs: wantfs.Segment, query: []const want.PathSet, publish: bool, params: []const exec.want_exec.Param, metadata: ?myccanon.NS) anyerror!want.Output {
    const io = system.io;
    const rw = system.store.rw();
    const md = metadata orelse try myccanon.makeNS(io, rw.wo(), &.{});
    const spawned = try exec.want_exec.spawnBuild(io, system, rw.ro(), rw.wo(), srcfs, query, publish, params, md);
    const res = spawned[1].await() catch |err| return err;
    const val = switch (res) {
        .ok => |v| v.value,
        .err => |v| return buildError(system, v),
    };
    return system.unwrapAnyValue(want.Output, io, system.alloc, val);
}

test "Build caches the root task and keys it by build environment" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();
    var system = try sys.System.initTestWith(aalloc, tmp.dir, try exec.Executor.create(sys.testIo(), aalloc), .{
        .budget = try sys.hostCost(),
    });
    defer system.deinit();

    var fixtures = stores.Mem.init(alloc);
    defer fixtures.deinit();
    const fw = fixtures.rw();
    const fro = fw.ro();

    const want_file = try file(io, fw.wo(), "WANT", 0o100644, ".deps = [{\"want\", \\(_: Ctx) FS LATEST}]\n");
    const input_file = try file(io, fw.wo(), "input.txt", 0o100644, "cache me\n");
    const unit_file = try file(io, fw.wo(), "hello.txt.want", 0o100644, buildUnitSnippet);
    const srcfs = try segment(io, alloc, fw.wo(), &.{
        want_file[0],  want_file[1],
        unit_file[0],  unit_file[1],
        input_file[0], input_file[1],
    });
    defer srcfs.deinit(alloc);

    const rw = system.store.rw();
    try exec.task_marshaller.sync(wantfs.Segment, io, aalloc, fro, rw.wo(), srcfs);

    // The task spawnBuild would schedule, reconstructed by hand so the test
    // can probe the cache directly.
    const buildTask = struct {
        fn make(io2: std.Io, s: *sys.System, seg: wantfs.Segment, env: stores.CID, publish: u1) !sys.Task {
            return .{
                .op_name = try myccanon.SmallString.init(exec.want_exec.OP_BUILD),
                .input = try s.makeAnyValue(exec.want_exec.BuildTask, io2, .{
                    .srcfs = seg,
                    .env = env,
                    .publish = publish,
                    .metadata = try myccanon.makeNS(io2, s.store.rw().wo(), &.{}),
                }),
            };
        }
    }.make;

    const env = exec.want_exec.buildEnvID(io);
    const task = try buildTask(io, &system, srcfs, env, 0);
    try std.testing.expect((try system.execs.cache.get(std.testing.allocator, io, task)) == null);

    const out = try runBuildOutput(&system, srcfs, &.{}, false);
    try std.testing.expect(out.all_ok);

    // The successful build stored its Output under the task, so a second
    // invocation is served from the cache.
    try std.testing.expect((try system.execs.cache.get(std.testing.allocator, io, task)) != null);

    // A different build environment (i.e. a different want binary or stdlib)
    // must not reuse that entry.
    const other = try buildTask(io, &system, srcfs, env ^ 1, 0);
    try std.testing.expect((try system.execs.cache.get(std.testing.allocator, io, other)) == null);

    // A publish build must never store its result: a repeated publish has to
    // run its sinks again. A unit file with a sink publishes; even a sink-less
    // publish build is keyed separately and marked do_not_cache.
    const publish_task = try buildTask(io, &system, srcfs, env, 1);
    try std.testing.expect((try system.execs.cache.get(std.testing.allocator, io, publish_task)) == null);
    const pub_out = try runBuildOutput(&system, srcfs, &.{}, true);
    try std.testing.expect(pub_out.all_ok);
    try std.testing.expect((try system.execs.cache.get(std.testing.allocator, io, publish_task)) == null);
}

const missingInputSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.unit = "./missing.txt"}]
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.pick jc ctx.input "missing.txt") }
    \\
;
// buildMultiSnippet is a multi wantfile in a subdirectory: its target reads a
// module-root file and declares a suffix output, so the produced out.gen is
// filtered and rooted at the .wants file's directory.
const buildMultiSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\paths = (#import "want:build/paths")
    \\.targets = [{.input = [(paths.unit "seed.txt")] .output = [(paths.suffix ".gen")]
    \\  .do = \(ctx: build.Ctx) build.FS {
    \\    jc = ctx.jobs
    \\    (build.fsAssemble jc [(build.ent "out.gen" (build.pick jc ctx.input "seed.txt"))])
    \\  }}
    \\]
    \\
;

// buildOverwriteSnippet declares a unit output on a path the module source
// tree already holds (seed.txt), so the plan check fails the build before any
// target runs. Its do proc never runs.
const buildOverwriteSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\paths = (#import "want:build/paths")
    \\.targets = [{.input = [] .output = [(paths.unit "seed.txt")]
    \\  .do = \(ctx: build.Ctx) build.FS {
    \\    jc = ctx.jobs
    \\    (build.fsAssemble jc [(build.ent "seed.txt" (build.pick jc ctx.input "seed.txt"))])
    \\  }}
    \\]
    \\
;

// buildSubmoduleSnippet declares a unit output under "sub", which is a
// submodule root in its tree — a gap in the module — so the plan check fails
// the build before any target runs.
const buildSubmoduleSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\paths = (#import "want:build/paths")
    \\.targets = [{.input = [] .output = [(paths.unit "sub/out.gen")]
    \\  .do = \(ctx: build.Ctx) build.FS {
    \\    jc = ctx.jobs
    \\    (build.fsAssemble jc [(build.ent "sub/out.gen" (build.pick jc ctx.input "seed.txt"))])
    \\  }}
    \\]
    \\
;

// subOutSnippet is a unit wantfile inside a submodule at "sub": it copies the
// submodule's seed.txt to the derived out.txt, so sub/out.txt exists only
// after the submodule's build has run.
const subOutSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.unit = "./seed.txt"}]
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.pick jc ctx.input "seed.txt") }
    \\
;

// readBuiltSnippet reads a submodule's built file: it can only run once the
// submodule's build has finished and its output landed in the parent's input.
const readBuiltSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.unit = "./sub/out.txt"}]
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.pick jc ctx.input "sub/out.txt") }
    \\
;

// readSourceSnippet reads a submodule's original file, which the parent's
// own (gapped) tree does not hold.
const readSourceSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.unit = "./sub/seed.txt"}]
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.pick jc ctx.input "sub/seed.txt") }
    \\
;

// readSuffixSnippet reads through a suffix input, which reaches every
// submodule: the file it picks is the submodule's built out.txt.
const readSuffixSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.suffix = ".txt"}]
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.pick jc ctx.input "sub/out.txt") }
    \\
;

// badSubSnippet is a unit wantfile inside a submodule whose do proc picks a
// file the submodule does not hold: its target fails, so the submodule's
// build fails.
const badSubSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.unit = "./missing.txt"}]
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.pick jc ctx.input "missing.txt") }
    \\
;

// buildDerivedSnippet is a multi wantfile whose two targets chain: the
// consumer (listed first) reads the file the producer writes, so the build
// only succeeds when needs order them and the producer's placed result lands
// in the consumer's input tree.
const buildDerivedSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\paths = (#import "want:build/paths")
    \\.targets = [
    \\  {.input = [(paths.unit "mid.gen")] .output = [(paths.unit "out.gen")]
    \\   .do = \(ctx: build.Ctx) build.FS {
    \\     jc = ctx.jobs
    \\     (build.fsAssemble jc [(build.ent "out.gen" (build.pick jc ctx.input "mid.gen"))])
    \\   }},
    \\  {.input = [(paths.unit "seed.txt")] .output = [(paths.unit "mid.gen")]
    \\   .do = \(ctx: build.Ctx) build.FS {
    \\     jc = ctx.jobs
    \\     (build.fsAssemble jc [(build.ent "mid.gen" (build.pick jc ctx.input "seed.txt"))])
    \\   }}
    \\]
    \\
;

// buildOtherSnippet is a unit wantfile independent of the derived chain: it
// copies seed.txt to other.txt, so a query that selects only the chain must
// leave other.txt out of the output.
const buildOtherSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.unit = "./seed.txt"}]
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.pick jc ctx.input "seed.txt") }
    \\
;

// sinkUnitSnippet is a unit wantfile with a sink that spawns a want.emptyDir
// op through its SinkCtx jobs port: publishing succeeds only when the sink's
// context carries a working jobs capability. Input and do are empty, so the
// same snippet works at any module depth.
const sinkUnitSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = []
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.emptyDir jc) }
    \\.sink = \(ctx: build.SinkCtx) Unit {
    \\  jc = ctx.jobs
    \\  (build.emptyDir jc)
    \\  {}
    \\}
    \\
;

// sinkFaultSnippet is sinkUnitSnippet with a sink that faults: it picks a path
// its (empty) input does not hold, so the sink's child job fails.
const sinkFaultSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = []
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.emptyDir jc) }
    \\.sink = \(ctx: build.SinkCtx) Unit {
    \\  jc = ctx.jobs
    \\  (build.pick jc ctx.input "missing.txt")
    \\}
    \\
;

// sinkProducerSnippet copies its input to its derived output path (so a
// consumer can read it) and exports a faulting sink: publishing it fails.
const sinkProducerSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.unit = "./input.txt"}]
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.pick jc ctx.input "input.txt") }
    \\.sink = \(ctx: build.SinkCtx) Unit {
    \\  jc = ctx.jobs
    \\  (build.pick jc ctx.input "missing.txt")
    \\}
    \\
;

// sinkConsumerSnippet reads the producer's derived output and has no sink.
const sinkConsumerSnippet =
    \\ns = (#import "core:ns")
    \\build = (#import "want:build")
    \\.input = [{.unit = "./prod.txt"}]
    \\.do = \(ctx: build.Ctx) build.FS { jc = ctx.jobs (build.pick jc ctx.input "prod.txt") }
    \\
;

/// OutputCheck is one file a case expects in a successful build's outfs.
const OutputCheck = struct {
    path: []const u8,
    data: []const u8,
};

/// checkBuildOutput reads each expected file from a successful build's outfs,
/// checks that no `absent` path is present, and, when the case carries a
/// submodule, checks that srcfs still holds the submodule's original file.
fn checkBuildOutput(system: *sys.System, out: want.Output, want_files: []const OutputCheck, absent: []const []const u8, sub_seed: bool) anyerror!void {
    const sio = system.io;
    const salloc = system.alloc;
    const sro = system.store.rw().ro();
    for (want_files) |f| {
        const data = try wantfs.readFileAlloc(sio, salloc, sro, out.outfs, f.path);
        defer salloc.free(data);
        try std.testing.expectEqualStrings(f.data, data);
    }
    for (absent) |path| {
        const data = wantfs.readFileAlloc(sio, salloc, sro, out.outfs, path) catch continue;
        salloc.free(data);
        std.debug.print("unexpected output file: {s}\n", .{path});
        return error.UnexpectedOutput;
    }
    if (sub_seed) {
        // srcfs is unchanged: it still holds the submodule's original file.
        const seed = try wantfs.readFileAlloc(sio, salloc, sro, out.srcfs, "sub/seed.txt");
        defer salloc.free(seed);
        try std.testing.expectEqualStrings("sub seed\n", seed);
    }
}

/// BuildCase is one row of the Build test table: the module tree the build
/// runs against (`srcfs`), the build query (`query`; empty selects the whole
/// plan), the error the build should surface (`want_err`, or null on
/// success), and an optional inspection of a successful build's output. The
/// fixture store the tree's blobs live in is read-only during the run, so
/// every row shares it.
const BuildCase = struct {
    name: []const u8,
    fixtures: stores.RO,
    srcfs: wantfs.Segment,
    /// query is the build query; empty selects the whole plan.
    query: []const want.PathSet = &.{},
    /// publish runs the plan's sinks (the `--publish` flag).
    publish: bool = false,
    /// git_info, when set, is bound into the run's metadata namespace (as
    /// `build-git` does); unset runs with the empty namespace.
    git_info: ?want.GitInfo = null,
    /// want_err is the error the build should surface, or null on success.
    want_err: ?anyerror,
    /// check, when set, inspects a successful build's output.
    check: ?struct {
        files: []const OutputCheck,
        absent: []const []const u8 = &.{},
        sub_seed: bool = true,
    } = null,
};

/// runBuildCase runs one Build row: it copies the row's tree into a fresh
/// System's store (segments are content-addressed, so the copy keeps every
/// ref valid), runs the build with the row's query and publish flag, and
/// checks the outcome.
fn runBuildCase(io: std.Io, alloc: std.mem.Allocator, case: BuildCase) anyerror!void {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // A case's System lives in an arena: the build machinery is still
    // growing its deinit story, so its allocations must not read as the
    // testing allocator's leaks. That rules out initTest (which uses the
    // testing allocator); init takes the arena explicitly.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var system = try sys.System.initTestWith(aalloc, tmp.dir, try exec.Executor.create(io, aalloc), .{ .budget = try sys.hostCost() });
    defer system.deinit();

    // Get the case's tree into this system's store, then build it.
    const rw = system.store.rw();
    try exec.task_marshaller.sync(wantfs.Segment, io, aalloc, case.fixtures, rw.wo(), case.srcfs);
    const metadata = if (case.git_info) |info| try want.gitMetadata(io, rw.wo(), info) else null;
    const out = runBuildOutputMeta(&system, case.srcfs, case.query, case.publish, metadata) catch |err| {
        try std.testing.expectEqual(case.want_err, @as(?anyerror, err));
        return;
    };
    try std.testing.expectEqual(case.want_err, @as(?anyerror, null));
    if (case.check) |check| try checkBuildOutput(&system, out, check.files, check.absent, check.sub_seed);
}

test "Build" {
    const alloc = std.testing.allocator;
    // The table rows spawn tasks that await System jobs, so the io must be
    // the System's (zio) io; see sys.testIo. std.testing.io (Threaded) rows
    // would deadlock against the zio main executor.
    const io = sys.testIo();

    // The table's trees are built against one fixture store; each case's tree
    // is copied into its own System store before its build runs. Segments are
    // content-addressed, so the copy keeps every ref valid.
    var fixtures = stores.Mem.init(alloc);
    defer fixtures.deinit();
    const fw = fixtures.rw();
    const fro = fw.ro();

    const want_file = try file(io, fw.wo(), "WANT", 0o100644, ".deps = [{\"want\", \\(_: Ctx) FS LATEST}]\n");
    const input_file = try file(io, fw.wo(), "input.txt", 0o100644, "hi from the table\n");
    const unit_file = try file(io, fw.wo(), "hello.txt.want", 0o100644, buildUnitSnippet);
    const metadata_file = try file(io, fw.wo(), "meta.txt.want", 0o100644, buildMetadataSnippet);
    // The live metadata smoke wantfile: under git metadata it resolves to the
    // revision's initial ref through want.file.
    const live_metadata = try liveSource(alloc, "stdlib/git/metadata.want");
    defer alloc.free(live_metadata);
    const git_metadata_file = try file(io, fw.wo(), "git/metadata.want", 0o100644, live_metadata);
    const tree_file = try file(io, fw.wo(), "hello.txt.want", 0o100644, buildTreeSnippet);
    const read_tree_file = try file(io, fw.wo(), "read-tree.want", 0o100644, readTreeSnippet);
    const pick_dir_file = try file(io, fw.wo(), "pick-dir.want", 0o100644, pickDirSnippet);
    const missing_file = try file(io, fw.wo(), "missing.txt.want", 0o100644, missingInputSnippet);
    const seed_file = try file(io, fw.wo(), "seed.txt", 0o100644, "seed");
    const multi_file = try file(io, fw.wo(), "sub/gen.wants", 0o100644, buildMultiSnippet);
    const derived_file = try file(io, fw.wo(), "gen.wants", 0o100644, buildDerivedSnippet);
    const other_file = try file(io, fw.wo(), "other.txt.want", 0o100644, buildOtherSnippet);
    const sink_file = try file(io, fw.wo(), "sink.txt.want", 0o100644, sinkUnitSnippet);
    const sink_fault_file = try file(io, fw.wo(), "sink-fault.txt.want", 0o100644, sinkFaultSnippet);
    const sink_producer_file = try file(io, fw.wo(), "prod.txt.want", 0o100644, sinkProducerSnippet);
    const sink_consumer_file = try file(io, fw.wo(), "cons.txt.want", 0o100644, sinkConsumerSnippet);
    const sub_sink_file = try file(io, fw.wo(), "sub/sink.txt.want", 0o100644, sinkUnitSnippet);
    const sub_sink_fault_file = try file(io, fw.wo(), "sub/sink-fault.txt.want", 0o100644, sinkFaultSnippet);
    const overwrite_file = try file(io, fw.wo(), "overwrite.wants", 0o100644, buildOverwriteSnippet);
    const submodule_file = try file(io, fw.wo(), "submodule.wants", 0o100644, buildSubmoduleSnippet);
    const sub_want_file = try file(io, fw.wo(), "sub/WANT", 0o100644, ".deps = [{\"want\", \\(_: Ctx) FS LATEST}]\n");
    const sub_seed_file = try file(io, fw.wo(), "sub/seed.txt", 0o100644, "sub seed\n");
    const sub_out_file = try file(io, fw.wo(), "sub/out.txt.want", 0o100644, subOutSnippet);
    const sub_bad_file = try file(io, fw.wo(), "sub/bad.txt.want", 0o100644, badSubSnippet);
    const read_built_file = try file(io, fw.wo(), "read-built.want", 0o100644, readBuiltSnippet);
    const read_source_file = try file(io, fw.wo(), "read-source.want", 0o100644, readSourceSnippet);
    const read_suffix_file = try file(io, fw.wo(), "read-suffix.want", 0o100644, readSuffixSnippet);
    const main_file = try file(io, fw.wo(), "src/main.zig", 0o100644, "pub fn main() void {}");
    const util_file = try file(io, fw.wo(), "src/util/util.sp", 0o100644, "x = 1\n");

    const built_checks = [_]OutputCheck{
        .{ .path = "read-built", .data = "sub seed\n" },
        .{ .path = "sub/out.txt", .data = "sub seed\n" },
    };
    const source_checks = [_]OutputCheck{
        .{ .path = "read-source", .data = "sub seed\n" },
    };
    const suffix_checks = [_]OutputCheck{
        .{ .path = "read-suffix", .data = "sub seed\n" },
        .{ .path = "sub/out.txt", .data = "sub seed\n" },
    };
    const tree_checks = [_]OutputCheck{
        .{ .path = "read-tree/blob", .data = "hi from the table\n" },
    };
    const pick_dir_checks = [_]OutputCheck{
        .{ .path = "pick-dir/main.zig", .data = "pub fn main() void {}" },
        .{ .path = "pick-dir/util/util.sp", .data = "x = 1\n" },
    };
    // The GitInfo the metadata rows bind. The names only need to live until
    // gitMetadata marshals them (and the rows' GitInfos) into each System's
    // store.
    var metadata_refs = [_][]const u8{"refs/heads/main"};
    var metadata_tags = [_][]const u8{"v1"};
    // Directory entries as they are stored: with a trailing slash (see
    // wantfs.comparePaths).
    const src_dir_entry = wantfs.Entry{ .key = .{ .path = "src/", .end_at = 0 }, .value = .{ .info = .{ .mode = 0o040755 } } };
    const util_dir_entry = wantfs.Entry{ .key = .{ .path = "src/util/", .end_at = 0 }, .value = .{ .info = .{ .mode = 0o040755 } } };
    const cases = [_]BuildCase{
        // A module with a unit target whose do proc picks a file the input
        // tree holds: the whole build runs and succeeds.
        .{
            .name = "unit target",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],  want_file[1],
                unit_file[0],  unit_file[1],
                input_file[0], input_file[1],
            }),
            .want_err = null,
        },
        // A unit target whose do proc returns a tree: the whole produced tree
        // shifts beneath the derived output path.
        .{
            .name = "tree result",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],  want_file[1],
                tree_file[0],  tree_file[1],
                input_file[0], input_file[1],
            }),
            .want_err = null,
        },
        // A target that reads another unit target's directory output through a
        // prefix input: the produced tree lands beneath the producer's output
        // path and the consumer picks that path back out of its input tree.
        .{
            .name = "read tree prefix",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],      want_file[1],
                tree_file[0],      tree_file[1],
                input_file[0],     input_file[1],
                read_tree_file[0], read_tree_file[1],
            }),
            .want_err = null,
            .check = .{ .files = &tree_checks, .sub_seed = false },
        },
        // A unit target that re-roots a source subtree (so its produced FS has
        // an explicit directory root entry): the output keeps the root as
        // "pick-dir/" and the tree's stored directory entries, and the final
        // output tree reads back through them.
        .{
            .name = "pick directory",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],     want_file[1],
                pick_dir_file[0], pick_dir_file[1],
                src_dir_entry,    main_file[0],
                main_file[1],     util_dir_entry,
                util_file[0],     util_file[1],
            }),
            .want_err = null,
            .check = .{ .files = &pick_dir_checks, .sub_seed = false },
        },
        // A multi target in a subdirectory with a suffix output.
        .{
            .name = "multi suffix",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],  want_file[1],
                seed_file[0],  seed_file[1],
                multi_file[0], multi_file[1],
            }),
            .want_err = null,
        },
        // Two chained targets: the consumer reads the file the producer
        // writes, so the build succeeds only when needs order the targets and
        // the producer's placed result is merged into the consumer's input.
        .{
            .name = "chained targets",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],    want_file[1],
                derived_file[0], derived_file[1],
                seed_file[0],    seed_file[1],
            }),
            .want_err = null,
        },
        // A build query selects only the matching target and the targets it
        // needs: the consumer and its producer run, the independent other.txt
        // target does not, so its output is absent from outfs.
        .{
            .name = "build query",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],    want_file[1],
                derived_file[0], derived_file[1],
                other_file[0],   other_file[1],
                seed_file[0],    seed_file[1],
            }),
            .query = &.{.{ .unit = "out.gen" }},
            .want_err = null,
            .check = .{
                .files = &.{
                    .{ .path = "out.gen", .data = "seed" },
                    .{ .path = "mid.gen", .data = "seed" },
                },
                .absent = &.{"other.txt"},
                .sub_seed = false,
            },
        },
        // A parent target that reads a file only the submodule's build
        // produces: the parent waits for the submodule and merges its output.
        .{
            .name = "submodule built file",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],       want_file[1],
                read_built_file[0], read_built_file[1],
                sub_want_file[0],   sub_want_file[1],
                sub_out_file[0],    sub_out_file[1],
                sub_seed_file[0],   sub_seed_file[1],
            }),
            .want_err = null,
            .check = .{ .files = &built_checks },
        },
        // A query naming a path inside a submodule is transformed into that
        // submodule's frame: only the matching target there runs, so the
        // submodule's other (failing) target cannot fail the build.
        .{
            .name = "query reaches submodule",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],     want_file[1],
                unit_file[0],     unit_file[1],
                input_file[0],    input_file[1],
                sub_want_file[0], sub_want_file[1],
                sub_bad_file[0],  sub_bad_file[1],
                sub_out_file[0],  sub_out_file[1],
                sub_seed_file[0], sub_seed_file[1],
            }),
            .query = &.{.{ .unit = "sub/out.txt" }},
            .want_err = null,
            .check = .{
                .files = &.{.{ .path = "sub/out.txt", .data = "sub seed\n" }},
                .absent = &.{"hello.txt"},
            },
        },
        // A query that names nothing under a submodule leaves it unbuilt, so
        // its failing target never runs; the parent target the query names
        // still builds.
        .{
            .name = "query skips submodule",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],     want_file[1],
                unit_file[0],     unit_file[1],
                input_file[0],    input_file[1],
                sub_want_file[0], sub_want_file[1],
                sub_bad_file[0],  sub_bad_file[1],
            }),
            .query = &.{.{ .unit = "hello.txt" }},
            .want_err = null,
            .check = .{
                .files = &.{.{ .path = "hello.txt", .data = "hi from the table\n" }},
                .sub_seed = false,
            },
        },
        // A suffix query is passed to submodules unchanged, and reaches the
        // submodule's target; the parent has no matching target.
        .{
            .name = "query suffix reaches submodule",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],     want_file[1],
                sub_want_file[0], sub_want_file[1],
                sub_out_file[0],  sub_out_file[1],
                sub_seed_file[0], sub_seed_file[1],
            }),
            .query = &.{.{ .suffix = ".txt" }},
            .want_err = null,
            .check = .{ .files = &.{
                .{ .path = "sub/out.txt", .data = "sub seed\n" },
            } },
        },
        // A selected target that reads a submodule's built file narrows the
        // submodule's build to that file: the submodule's other (failing)
        // target cannot fail the build.
        .{
            .name = "query with needed submodule",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],       want_file[1],
                read_built_file[0], read_built_file[1],
                sub_want_file[0],   sub_want_file[1],
                sub_bad_file[0],    sub_bad_file[1],
                sub_out_file[0],    sub_out_file[1],
                sub_seed_file[0],   sub_seed_file[1],
            }),
            .query = &.{.{ .unit = "read-built" }},
            .want_err = null,
            .check = .{ .files = &built_checks },
        },
        // A parent target that reads a submodule's original file: the
        // submodule's build runs narrowed to that read, which names no target
        // there, so nothing in it is built (its failing target cannot fail the
        // build) while its sources still reach the parent.
        .{
            .name = "submodule source file",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],        want_file[1],
                read_source_file[0], read_source_file[1],
                sub_want_file[0],    sub_want_file[1],
                sub_bad_file[0],     sub_bad_file[1],
                sub_out_file[0],     sub_out_file[1],
                sub_seed_file[0],    sub_seed_file[1],
            }),
            .query = &.{.{ .unit = "read-source" }},
            .want_err = null,
            .check = .{ .files = &source_checks },
        },
        // A suffix input reaches every submodule and is passed down to the
        // submodule's build unchanged; through it the target reads the
        // submodule's built file.
        .{
            .name = "suffix reaches submodule",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],        want_file[1],
                read_suffix_file[0], read_suffix_file[1],
                sub_want_file[0],    sub_want_file[1],
                sub_out_file[0],     sub_out_file[1],
                sub_seed_file[0],    sub_seed_file[1],
            }),
            .query = &.{.{ .unit = "read-suffix" }},
            .want_err = null,
            .check = .{ .files = &suffix_checks },
        },
        // A submodule whose target fails fails the whole build.
        .{
            .name = "failing submodule",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],     want_file[1],
                sub_want_file[0], sub_want_file[1],
                sub_bad_file[0],  sub_bad_file[1],
            }),
            .want_err = error.SubbuildFailed,
        },
        // Planning files plus plain module sources: files planning cannot
        // reach do not disturb the plan.
        .{
            .name = "plain sources",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],  want_file[1],
                unit_file[0],  unit_file[1],
                input_file[0], input_file[1],
                main_file[0],  main_file[1],
                util_file[0],  util_file[1],
            }),
            .want_err = null,
        },
        // A target whose output is a path the source tree already holds: the
        // plan fails before any target runs.
        .{
            .name = "overwritten source path",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],      want_file[1],
                overwrite_file[0], overwrite_file[1],
                seed_file[0],      seed_file[1],
            }),
            .want_err = error.InvalidPlan,
        },
        // A target whose output lands inside a submodule: the planner rejects
        // the write (the submodule's subtree is a gap in this module), so the
        // plan job fails before any target runs.
        .{
            .name = "write into submodule",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],      want_file[1],
                sub_want_file[0],  sub_want_file[1],
                submodule_file[0], submodule_file[1],
            }),
            .want_err = error.PlanFailed,
        },
        // No WANT at the root: the tree is not a module.
        .{
            .name = "no module config",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{ unit_file[0], unit_file[1] }),
            .want_err = error.PlanFailed,
        },
        // A target whose do proc picks a file the input tree does not hold:
        // the target fails, so the build's targets are not all ok.
        .{
            .name = "missing input",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],    want_file[1],
                missing_file[0], missing_file[1],
            }),
            .want_err = error.BuildFailed,
        },
        // A unit target with a sink: publishing runs the sink (which spawns a
        // want.emptyDir op through its context's jobs port) after the build is
        // green, and the build still succeeds.
        .{
            .name = "sink publish",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0], want_file[1],
                sink_file[0], sink_file[1],
            }),
            .publish = true,
            .want_err = null,
        },
        // The same sink is not run without publish: even a faulting one leaves
        // the build successful.
        .{
            .name = "sink skipped without publish",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],       want_file[1],
                sink_fault_file[0], sink_fault_file[1],
            }),
            .want_err = null,
        },
        // With publish, a failing sink fails the build.
        .{
            .name = "sink failure fails publish",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],       want_file[1],
                sink_fault_file[0], sink_fault_file[1],
            }),
            .publish = true,
            .want_err = error.BuildFailed,
        },
        // Sinks are per-target: a publish build whose query selects only the
        // other target never runs the faulting sink's target, so it succeeds.
        .{
            .name = "sink target unselected",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],       want_file[1],
                other_file[0],      other_file[1],
                seed_file[0],       seed_file[1],
                sink_fault_file[0], sink_fault_file[1],
            }),
            .query = &.{.{ .unit = "other.txt" }},
            .publish = true,
            .want_err = null,
        },
        // Sinks run only for targets the query names directly: the consumer
        // is queried, the producer is pulled in as a need, and the producer's
        // faulting sink must not run.
        .{
            .name = "sink of needed target is not published",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],          want_file[1],
                sink_consumer_file[0], sink_consumer_file[1],
                input_file[0],         input_file[1],
                sink_producer_file[0], sink_producer_file[1],
            }),
            .query = &.{.{ .unit = "cons.txt" }},
            .publish = true,
            .want_err = null,
        },
        // Publish propagates into submodules: their sinks run too.
        .{
            .name = "submodule sink publish",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],     want_file[1],
                sub_want_file[0], sub_want_file[1],
                sub_sink_file[0], sub_sink_file[1],
            }),
            .publish = true,
            .want_err = null,
        },
        // A failing submodule sink fails the sub-build, and so the parent.
        .{
            .name = "submodule sink failure",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],           want_file[1],
                sub_want_file[0],       sub_want_file[1],
                sub_sink_fault_file[0], sub_sink_fault_file[1],
            }),
            .publish = true,
            .want_err = error.SubbuildFailed,
        },
        // A build with metadata: the target's BuildCtx carries the "git"
        // entry, so its do proc picks the input into the derived output.
        .{
            .name = "metadata reaches target",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],     want_file[1],
                input_file[0],    input_file[1],
                metadata_file[0], metadata_file[1],
            }),
            .git_info = .{
                .commit_id = 0x0123456789abcdef,
                .refs = metadata_refs[0..],
                .tags = metadata_tags[0..],
                .initial_ref = "HEAD",
            },
            .want_err = null,
            .check = .{ .files = &.{.{ .path = "meta.txt", .data = "hi from the table\n" }}, .sub_seed = false },
        },
        // Without metadata the same target returns an empty directory, so the
        // derived output is not produced.
        .{
            .name = "no metadata",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],     want_file[1],
                input_file[0],    input_file[1],
                metadata_file[0], metadata_file[1],
            }),
            .want_err = null,
            .check = .{ .files = &.{}, .absent = &.{"meta.txt"}, .sub_seed = false },
        },
        // The live stdlib/git/metadata.want: with git metadata the do proc
        // unwraps build.GitInfo and resolves the output to initial_ref
        // through want.file, so the file's content is exactly the ref.
        .{
            .name = "git metadata wantfile",
            .fixtures = fro,
            .srcfs = try segment(io, alloc, fw.wo(), &.{
                want_file[0],         want_file[1],
                git_metadata_file[0], git_metadata_file[1],
            }),
            .git_info = .{
                .commit_id = 0x0123456789abcdef,
                .refs = metadata_refs[0..],
                .tags = metadata_tags[0..],
                .initial_ref = "release/v9",
            },
            .want_err = null,
            .check = .{ .files = &.{.{ .path = "git/metadata", .data = "release/v9" }}, .sub_seed = false },
        },
    };

    // Each row's srcfs is a test-owned fixture; free them all once the table
    // has run (runBuildCase only borrows them).
    defer for (&cases) |*c| c.srcfs.deinit(alloc);

    // Rows are independent (each owns a System and a tmp dir), so run them a
    // few at a time: a batch of six keeps the suite's memory bounded while
    // still filling the machine with the builds' internal parallelism.
    try test_table.run(io, alloc, &cases, runBuildCase, 6);
}

test "publish checks and attaches secret grants" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();
    var system = try sys.System.initTestWith(aalloc, tmp.dir, try exec.Executor.create(sys.testIo(), aalloc), .{ .budget = try sys.hostCost() });
    defer system.deinit();

    var fixtures = stores.Mem.init(alloc);
    defer fixtures.deinit();
    const fw = fixtures.rw();

    // The WANT allows the "cloudflare" parameter module-wide; the unit file
    // has a sink and imports the want stdlib through the want dep. `.deps`
    // and `.allow` are export-form, so the grant rides alongside the config
    // rather than inside a struct literal.
    const want_file = try file(io, fw.wo(), "WANT", 0o100644, ".deps = [{\"want\", \\(_: Ctx) FS LATEST}]\n.allow = [{{.all = {}}, [\"cloudflare\"]}]\n");
    const secret_sink =
        \\build = (#import "want:build")
        \\ns = (#import "core:ns")
        \\.input = []
        \\.do = \(ctx: build.Ctx) build.FS { (build.emptyDir ctx.jobs) }
        \\.sink = \(ctx: build.SinkCtx) Unit {
        \\  _ = (#unwrap (#Port Unit Unit) ((ns.get ctx.env "cloudflare") 1))
        \\  (build.emptyDir ctx.jobs)
        \\  {}
        \\}
        \\
    ;
    const sink_file = try file(io, fw.wo(), "sink.txt.want", 0o100644, secret_sink);
    const srcfs = try segment(io, alloc, fw.wo(), &.{
        want_file[0], want_file[1],
        sink_file[0], sink_file[1],
    });
    defer srcfs.deinit(alloc);

    const rw = system.store.rw();
    try exec.task_marshaller.sync(wantfs.Segment, io, aalloc, fw.ro(), rw.wo(), srcfs);

    // Publishing without the granted secret fails before any target runs.
    try std.testing.expectError(error.MissingAllow, runBuildOutput(&system, srcfs, &.{}, true));

    // Supplying it lets the publish run; the sink's task must carry exactly
    // the granted port.
    var map = std.StringHashMap([]const u8).init(alloc);
    defer map.deinit();
    const port = try system.add_port(.{ .secrets = map });
    defer system.drop_port(port);
    const named = [_]exec.want_exec.Param{.{ .name = "cloudflare", .value = .{ .secret = port } }};

    const md = try myccanon.makeNS(io, rw.wo(), &.{});
    const spawned = try exec.want_exec.spawnBuild(io, &system, rw.ro(), rw.wo(), srcfs, &.{}, true, &named, md);
    const res = try spawned[1].await();
    const val = switch (res) {
        .ok => |v| v.value,
        .err => |v| return buildError(&system, v),
    };
    const out = try system.unwrapAnyValue(want.Output, io, aalloc, val);
    try std.testing.expect(out.all_ok);

    const sink_job = try findJobByOp(io, aalloc, spawned[1], "want.sink");
    const task = try exec.task_marshaller.unwrapAnyValue(exec.want_exec.SinkTask, io, aalloc, rw.ro(), sink_job.info().task.input);
    const entries = try myccanon.nsList(io, rw.ro(), aalloc, task.env);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    const key = try zigcelium.unmarshal([]u8, aalloc, io, rw.ro(), entries[0].key);
    try std.testing.expectEqualStrings("cloudflare", key);
    const got_port = try exec.task_marshaller.unwrapAnyValue(myc.Port(void, void), io, aalloc, rw.ro(), entries[0].value);
    try std.testing.expectEqual(port.token, got_port.token);
}

test "publish checks and attaches http grants" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();
    var system = try sys.System.initTestWith(aalloc, tmp.dir, try exec.Executor.create(sys.testIo(), aalloc), .{ .budget = try sys.hostCost() });
    defer system.deinit();

    var fixtures = stores.Mem.init(alloc);
    defer fixtures.deinit();
    const fw = fixtures.rw();

    // The WANT allows the "api" parameter module-wide; the unit file has a
    // sink. `.deps` and `.allow` are export-form, so the grant rides alongside
    // the config rather than inside a struct literal.
    const want_file = try file(io, fw.wo(), "WANT", 0o100644, ".deps = [{\"want\", \\(_: Ctx) FS LATEST}]\n.allow = [{{.all = {}}, [\"api\"]}]\n");
    const http_sink =
        \\build = (#import "want:build")
        \\http = (#import "want:net/http")
        \\ns = (#import "core:ns")
        \\.input = []
        \\.do = \(ctx: build.Ctx) build.FS { (build.emptyDir ctx.jobs) }
        \\.sink = \(ctx: build.SinkCtx) Unit {
        \\  _ = (#unwrap http.Client ((ns.get ctx.env "api") 1))
        \\  (build.emptyDir ctx.jobs)
        \\  {}
        \\}
        \\
    ;
    const sink_file = try file(io, fw.wo(), "sink.txt.want", 0o100644, http_sink);
    const srcfs = try segment(io, alloc, fw.wo(), &.{
        want_file[0], want_file[1],
        sink_file[0], sink_file[1],
    });
    defer srcfs.deinit(alloc);

    const rw = system.store.rw();
    try exec.task_marshaller.sync(wantfs.Segment, io, aalloc, fw.ro(), rw.wo(), srcfs);

    // Publishing without the granted session fails before any target runs.
    try std.testing.expectError(error.MissingAllow, runBuildOutput(&system, srcfs, &.{}, true));

    // Supplying it lets the publish run; the sink's task must carry exactly
    // the granted client spec (allowed prefixes and headers).
    const api_prefixes = [_][]const u8{"https://api.example.com/"};
    const api_headers = [_]sys.http.Header{.{ .key = "Accept", .value = "application/json" }};
    const named = [_]exec.want_exec.Param{.{ .name = "api", .value = .{ .http = .{ .allowed_prefixes = &api_prefixes, .headers = &api_headers } } }};
    const md = try myccanon.makeNS(io, rw.wo(), &.{});
    const spawned = try exec.want_exec.spawnBuild(io, &system, rw.ro(), rw.wo(), srcfs, &.{}, true, &named, md);
    const res = try spawned[1].await();
    const val = switch (res) {
        .ok => |v| v.value,
        .err => |v| return buildError(&system, v),
    };
    const out = try system.unwrapAnyValue(want.Output, io, aalloc, val);
    try std.testing.expect(out.all_ok);

    const sink_job = try findJobByOp(io, aalloc, spawned[1], "want.sink");
    const task = try exec.task_marshaller.unwrapAnyValue(exec.want_exec.SinkTask, io, aalloc, rw.ro(), sink_job.info().task.input);
    const entries = try myccanon.nsList(io, rw.ro(), aalloc, task.env);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    const key = try zigcelium.unmarshal([]u8, aalloc, io, rw.ro(), entries[0].key);
    try std.testing.expectEqualStrings("api", key);
    const spec = try exec.task_marshaller.unwrapAnyValue(sys.http.ClientSpec, io, aalloc, rw.ro(), entries[0].value);
    try std.testing.expectEqual(@as(usize, 1), spec.allowed_prefixes.len);
    try std.testing.expectEqualStrings("https://api.example.com/", spec.allowed_prefixes[0]);
    try std.testing.expectEqual(@as(usize, 1), spec.headers.len);
    try std.testing.expectEqualStrings("Accept", spec.headers[0].key);
    try std.testing.expectEqualStrings("application/json", spec.headers[0].value);
}

// sinkMismatchSnippet is a unit wantfile whose sink runs download.checked
// against a callback producing an empty dir: the callback produced no output,
// so the op job fails with an EmptyDownload Failure payload (not a Zig error).
// A sink must report that Failure rather than the VM's panic mechanism.
const sinkMismatchSnippet =
    \\build = (#import "want:build")
    \\.input = []
    \\.do = \(ctx: build.Ctx) build.FS { (build.emptyDir ctx.jobs) }
    \\cb = \(dc: build.DownloadCtx, _: AnyValue) build.FS { (build.emptyDir dc.jobs) }
    \\.sink = \(ctx: build.SinkCtx) Unit {
    \\  (build.downloadChecked ctx.jobs (build.CheckedTask {
    \\    .fs = cb
    \\    .input = (#anyValue 0)
    \\    .hash = (B256 @0000000000000000000000000000000000000000000000000000000000000000)
    \\  }))
    \\}
    \\
;

test "a failing sink reports its child's failure, not the panic mechanism" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();
    var system = try sys.System.initTestWith(aalloc, tmp.dir, try exec.Executor.create(sys.testIo(), aalloc), .{ .budget = try sys.hostCost() });
    defer system.deinit();

    var fixtures = stores.Mem.init(alloc);
    defer fixtures.deinit();
    const fw = fixtures.rw();

    // The sink's child job fails with an EmptyDownload Failure; the sink job's
    // own error must carry that Failure. Before the VM had a fault state, the
    // panic that hands the child's error up lowered to NotImplemented and
    // hid the real failure.
    const want_file = try file(io, fw.wo(), "WANT", 0o100644, ".deps = [{\"want\", \\(_: Ctx) FS LATEST}]\n");
    const sink_file = try file(io, fw.wo(), "sink.txt.want", 0o100644, sinkMismatchSnippet);
    const srcfs = try segment(io, alloc, fw.wo(), &.{
        want_file[0], want_file[1],
        sink_file[0], sink_file[1],
    });
    defer srcfs.deinit(alloc);

    const rw = system.store.rw();
    try exec.task_marshaller.sync(wantfs.Segment, io, aalloc, fw.ro(), rw.wo(), srcfs);

    const md = try myccanon.makeNS(io, rw.wo(), &.{});
    const spawned = try exec.want_exec.spawnBuild(io, &system, rw.ro(), rw.wo(), srcfs, &.{}, true, &.{}, md);
    const res = try spawned[1].await();
    try std.testing.expect(res == .err);

    const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
    const sink_job = try findJobByOp(io, aalloc, spawned[1], "want.sink");
    const sink_res = try sink_job.await();
    const sink_err = switch (sink_res) {
        .ok => return error.UnexpectedSuccess,
        .err => |v| v,
    };
    const sink_fail = try exec.task_marshaller.unwrapAnyValue(PlainFailure, io, aalloc, rw.ro(), sink_err);
    try std.testing.expect(!std.mem.eql(u8, sink_fail.code, "NotImplemented"));
    try std.testing.expectEqualStrings("EmptyDownload", sink_fail.code);
}

test "git pushRef guest script keeps a malicious url after --" {
    const alloc = std.testing.allocator;

    // Read the embedded source of the VM git runner, which is exactly what the
    // builder compiles, and check the option-terminator discipline. No VM is
    // needed: this is a regression guard for the security property, not an
    // execution test (the end-to-end push is exercised by the stdlib smokes).
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, want_stdlib.json, .{});
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.ExpectedStdLibObject,
    };
    const source = switch (obj.get("git/runner.sp") orelse return error.MissingGitRunnerSource) {
        .string => |s| s,
        else => return error.ExpectedGitRunnerSource,
    };

    // A url such as "--upload-pack=sh -c 'touch /pwned'" used to reach the
    // host git binary as a positional argument and be parsed as an option,
    // executing a host command. The guest script must reject an option-shaped
    // url/ref and put every task-controlled repository argument after `--`.
    try std.testing.expect(std.mem.indexOf(u8, source, "case \"$url\" in -*)") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "case \"$ref\" in -*)") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "ls-remote --exit-code -- \"$url\" \"$ref\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "--update-head-ok -- \"$url\" \"$ref:refs/heads/upload\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "push -- \"$url\" \"HEAD:$ref\"") != null);
}
