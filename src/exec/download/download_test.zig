const std = @import("std");
const sys = @import("../../sys/root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");
const download = @import("download.zig");
const oci_mock = @import("oci_mock.zig");

// Set to `true` to run the download tests that fetch from remote servers
// (raw.githubusercontent.com / github.com). They are skipped by default so
// the suite runs offline and hermetic.
var remote_download_tests_enabled = false;

test "download executor advertises its ops" {
    try std.testing.expectEqualStrings("download.file", download.Executor.op_names[0]);
    try std.testing.expectEqualStrings("download.tree", download.Executor.op_names[1]);
    try std.testing.expectEqualStrings("download.oci_image", download.Executor.op_names[2]);

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var ops = std.array_list.Managed(myc.String).init(alloc);
    defer ops.deinit();
    try download.Executor.ops(io, store.wo(), &ops);
    try std.testing.expectEqual(@as(usize, 3), ops.items.len);
}

test "oci image task round-trips" {
    const alloc = std.testing.allocator;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    const image_task = download.OciImageTask{
        .url = "https://registry-1.docker.io/v2/library/alpine",
        .hash = @as(stores.CID, 42),
        .algo = "sha256",
    };

    const av = try zmyc.makeAnyValue(download.OciImageTask, std.testing.io, store.wo(), image_task);
    const got = try zmyc.unwrapAnyValue(download.OciImageTask, std.testing.io, aalloc, store.ro(), av);
    try std.testing.expectEqualStrings(image_task.url, got.url);
    try std.testing.expectEqualStrings("sha256", got.algo);
    try std.testing.expectEqual(@as(stores.CID, 42), got.hash);
}

test "system spawns download.oci_image root job" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    // Point at the RFC 863 discard port on loopback: nothing listens there so
    // the connect fails without needing outbound network access. The task is
    // given a zero image id so it could never match even if the connect had
    // succeeded.
    const image_task = download.OciImageTask{
        .url = "http://127.0.0.1:9/v2/library/empty",
        .hash = @as(stores.CID, 0),
        .algo = "sha256",
    };

    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, "download.oci_image");
    const input = try zmyc.makeAnyValue(download.OciImageTask, std.testing.io, wo, image_task);

    const task = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];

    const got = job.await();
    // The task must have been routed to the download executor (not the
    // UnknownOp fallthrough) and must fail because the URL is unreachable.
    if (got) |_| {
        return error.DownloadUnexpectedlySucceeded;
    } else |err| {
        try std.testing.expect(err != error.UnknownOp);
    }
}

test "tree task round-trips" {
    const alloc = std.testing.allocator;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var urls = [_][]const u8{ "https://example.com/foo.tar" };
    const tree_task = download.TreeTask{
        .urls = urls[0..],
        .hash = @as(stores.CID, 0),
        .algo = "blake3",
        .format = .tar,
    };

    const av = try zmyc.makeAnyValue(download.TreeTask, std.testing.io, store.wo(), tree_task);
    const got = try zmyc.unwrapAnyValue(download.TreeTask, std.testing.io, aalloc, store.ro(), av);
    try std.testing.expectEqual(download.ArchiveFormat.tar, got.format);
}

test "system spawns download.file root job" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    // Point at the RFC 863 discard port on loopback: nothing listens there so
    // the connect fails without needing outbound network access. The task is
    // issued a zero hash so it can never match even if the connect somehow
    // succeeded.
    var urls = [_][]const u8{ "http://127.0.0.1:9/" };
    const file_task = download.FileTask{
        .urls = urls[0..],
        .hash = @as(stores.CID, 0),
        .algo = "blake3",
    };

    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, "download.file");
    const input = try zmyc.makeAnyValue(download.FileTask, std.testing.io, wo, file_task);

    const task = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];

    const got = job.await();
    // The task must have been routed to the download executor (not the
    // UnknownOp fallthrough) and must fail because the URL is unreachable.
    if (got) |_| {
        return error.DownloadUnexpectedlySucceeded;
    } else |err| {
        try std.testing.expect(err != error.UnknownOp);
    }
}

test "download.file fetches go.mod from the pinned blobcache commit" {
    // SKIP: fetches from a remote server. Set `remote_download_tests_enabled`
    // to `true` at the top of this file to re-enable.
    if (!remote_download_tests_enabled) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    // Content-addressed download of the go.mod pinned at the commit below.
    // The expected hash is keyed BLAKE3 (zero key) of the raw file bytes at
    // that commit, matching the executor's blake3 scheme, so the download only
    // succeeds if the served bytes match exactly.
    const url = "https://raw.githubusercontent.com/blobcache/blobcache/fb7b9b698a178476b07d573d3083452d7e24a58d/go.mod";
    const expected_cid = cidFromHex("400d7219cd0f05cd5cac2a0d853c21bdfe850b3688f4d8f592800858d23278a0");

    var urls = [_][]const u8{ url };
    const file_task = download.FileTask{
        .urls = urls[0..],
        .hash = expected_cid,
        .algo = "blake3",
    };

    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, "download.file");
    const input = try zmyc.makeAnyValue(download.FileTask, std.testing.io, wo, file_task);

    const task = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];

    const res = job.await() catch |err| {
        std.debug.print("download job failed: {s}\n", .{@errorName(err)});
        return err;
    };
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    const root = try zmyc.unwrapAnyValue(wantfs.Root, std.testing.io, std.testing.allocator, rw.ro(), got);
    const content = try wantfs.readFile(std.testing.allocator, std.testing.io, rw.ro(), root);
    defer std.testing.allocator.free(content);

    // Re-hash the downloaded bytes and confirm they match the pinned file.
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(content, &digest, .{ .key = @as([32]u8, @splat(0)) });
    try std.testing.expectEqual(expected_cid, @as(stores.CID, @bitCast(digest)));
}

// cidFromHex parses a 64-character hex digest into a CID. The hex string
// lists digest bytes in order (as produced by the hash), so it round-trips
// through the same @bitCast the executor uses.
fn cidFromHex(comptime hex: []const u8) stores.CID {
    comptime {
        if (hex.len != 64) @compileError("expected 64 hex chars for a 256-bit CID");
    }
    var out: [32]u8 = undefined;
    inline for (0..32) |i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch unreachable;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch unreachable;
        out[i] = (hi << 4) | lo;
    }
    return @bitCast(out);
}

test "download.tree expands tar.gz and zip archives through the system" {
    // SKIP: fetches from a remote server. Set `remote_download_tests_enabled`
    // to `true` at the top of this file to re-enable.
    if (!remote_download_tests_enabled) return error.SkipZigTest;

    const blobs = [_]struct {
        url: []const u8,
        format: download.ArchiveFormat,
        cid: stores.CID,
    }{
        .{
            .url = "https://github.com/blobcache/blobcache/archive/refs/tags/v0.8.0.zip",
            .format = .zip,
            .cid = cidFromHex("74bd14ec8f445e17f04f4eaca467e71eeac24ac3d6a12807b046262f73738f0e"),
        },
        .{
            .url = "https://github.com/blobcache/blobcache/archive/refs/tags/v0.8.0.tar.gz",
            .format = .tar,
            .cid = cidFromHex("c51acaaf4a87f9c64acec333cfbf227f8dba18f931ba9b8088b26e5915f155d7"),
        },
    };

    for (blobs) |blob| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();

        var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
        defer system.deinit();

        const rw = system.fsstore.rw();
        const wo = rw.wo();

        var urls = [_][]const u8{ blob.url };
        const tree_task = download.TreeTask{
            .urls = urls[0..],
            .hash = blob.cid,
            .algo = "blake3",
            .format = blob.format,
        };

        const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, "download.tree");
        const input = try zmyc.makeAnyValue(download.TreeTask, std.testing.io, wo, tree_task);

        const task = sys.Task{
            .op_name = op_list,
            .input = input,
        };

        const result = try system.spawn(rw.ro(), task);
        const job = result[1];

        const res = job.await() catch |err| {
            std.debug.print("download.tree job failed: {s}\n", .{@errorName(err)});
            return err;
        };
        const got = switch (res) {
            .ok => |v| v,
            .err => return error.Unexpected,
        };

        const root = try zmyc.unwrapAnyValue(wantfs.Root, std.testing.io, std.testing.allocator, rw.ro(), got);

        // The archive must have been expanded into a multi-file tree, not a
        // single flat blob.
        const entries = try zmyc.unmarshal([]wantfs.MEntry, std.testing.allocator, std.testing.io, rw.ro(), root.idx.entries);
        defer std.testing.allocator.free(entries);
        try std.testing.expect(entries.len > 5);
    }
}

test "download.oci_image pulls a container image from a mock registry" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    // Serve a tiny in-memory image from a local OCI registry so the pull is
    // hermetic and deterministic: manifest, config blob, and one layer blob
    // are all served by digest and content-verified end to end.
    var reg = try oci_mock.MockRegistry.init(std.testing.allocator, std.testing.io, "127.0.0.1");
    defer reg.deinit();
    try reg.start();

    const image_task = download.OciImageTask{
        .url = reg.base,
        .hash = runtimeCidFromHex(reg.manifest_digest),
        .algo = "sha256",
    };

    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, "download.oci_image");
    const input = try zmyc.makeAnyValue(download.OciImageTask, std.testing.io, wo, image_task);

    const task = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];

    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };
    const root = try zmyc.unwrapAnyValue(wantfs.Root, std.testing.io, std.testing.allocator, rw.ro(), got);

    // The image must have been pulled into a tree with at least the root
    // index, the resolved manifest, the config blob and one layer blob.
    const entries = try zmyc.unmarshal([]wantfs.MEntry, std.testing.allocator, std.testing.io, rw.ro(), root.idx.entries);
    defer std.testing.allocator.free(entries);
    try std.testing.expect(entries.len >= 4);
}

// runtimeCidFromHex parses a 64-character hex digest into a CID at runtime
// (cidFromHex is comptime-only). Byte order matches cidFromHex.
fn runtimeCidFromHex(hex: []const u8) stores.CID {
    var out: [32]u8 = undefined;
    for (0..32) |i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch unreachable;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch unreachable;
        out[i] = (hi << 4) | lo;
    }
    return @bitCast(out);
}

