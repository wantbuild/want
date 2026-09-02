const std = @import("std");
const sys = @import("../../sys/root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");
const download = @import("download.zig");
const oci = @import("oci.zig");
const oci_mock = @import("oci_mock.zig");

// Set to `true` to run the download tests that fetch from remote servers
// (raw.githubusercontent.com / github.com). They are skipped by default so
// the suite runs offline and hermetic.
var remote_download_tests_enabled = false;

test "download executor advertises its ops" {
    try std.testing.expectEqualStrings("download.file", download.Executor.op_names[0]);
    try std.testing.expectEqualStrings("download.tree", download.Executor.op_names[1]);
    try std.testing.expectEqualStrings("download.oci_image", download.Executor.op_names[2]);
    try std.testing.expectEqualStrings("download.oci_image_ref", download.Executor.op_names[3]);

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var ops = std.array_list.Managed(myc.String).init(alloc);
    defer ops.deinit();
    try download.Executor.ops(io, store.wo(), &ops);
    try std.testing.expectEqual(@as(usize, 4), ops.items.len);
}

test "parseImageRef resolves a docker.io reference to a registry url" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const image = try download.parseImageRef(alloc, "docker.io/debian:bookworm-slim@sha256:eb37f58646a901dc7727cf448cae36daaefaba79de33b5058dab79aa4c04aefb");
    defer alloc.free(image.url);
    defer alloc.free(image.algo);

    try std.testing.expectEqualStrings("https://registry-1.docker.io/v2/library/debian", image.url);
    try std.testing.expectEqualStrings("sha256", image.algo);

    // The bare hex digest should also parse, defaulting to sha256.
    const image2 = try download.parseImageRef(alloc, "docker.io/debian@eb37f58646a901dc7727cf448cae36daaefaba79de33b5058dab79aa4c04aefb");
    defer alloc.free(image2.url);
    defer alloc.free(image2.algo);
    try std.testing.expectEqualStrings("sha256", image2.algo);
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
        .hash = .{ .cid = 0 },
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
        .hash = .{ .cid = expected_cid },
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

    // The pull must have produced a valid OCI image layout.
    var files = try collectTree(std.testing.allocator, std.testing.io, rw.ro(), root);
    defer freeFiles(&files);

    // oci-layout marks a 1.0.0 OCI image layout.
    const oci_layout = findFile(files, "oci-layout") orelse return error.MissingOciLayout;
    try std.testing.expectEqualStrings("{\"imageLayoutVersion\":\"1.0.0\"}", oci_layout.data.items);

    // index.json is a parseable OCI image index describing the image manifest.
    const index_file = findFile(files, "index.json") orelse return error.MissingIndexJson;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, index_file.data.items, .{});
    defer parsed.deinit();
    const index_obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.IndexNotAnObject,
    };
    try std.testing.expectEqual(@as(i64, 2), index_obj.get("schemaVersion").?.integer);
    const manifests_arr = switch (index_obj.get("manifests").?) {
        .array => |a| a,
        else => return error.IndexManifestsNotAnArray,
    };
    try std.testing.expectEqual(@as(usize, 1), manifests_arr.items.len);
    const descriptor = switch (manifests_arr.items[0]) {
        .object => |o| o,
        else => return error.IndexDescriptorNotAnObject,
    };
    try std.testing.expectEqualStrings("application/vnd.oci.image.manifest.v1+json", descriptor.get("mediaType").?.string);
    const manifest_digest = descriptor.get("digest").?.string;
    if (!std.mem.startsWith(u8, manifest_digest, "sha256:")) return error.IndexDigestNotSha256;
    const manifest_size = descriptor.get("size").?.integer;

    // Exactly the manifest, config, and one layer blob, plus both metadata
    // files: five entries in the layout tree.
    try std.testing.expectEqual(@as(usize, 5), files.items.len);

    // Every blob lives at blobs/sha256/<hex> and its content hashes to that
    // path, and the descriptor's manifest blob matches what was served.
    var blob_saw_manifest = false;
    for (files.items) |f| {
        const prefix = "blobs/sha256/";
        if (!std.mem.startsWith(u8, f.path, prefix)) continue;
        try std.testing.expectEqual(@as(usize, 64), f.path.len - prefix.len);

        var hex_buf: [64]u8 = undefined;
        const hex = oci.cidToHex(@as(stores.CID, @bitCast(sha256(f.data.items))), &hex_buf);
        try std.testing.expectEqualStrings(f.path[prefix.len..], hex);

        if (std.mem.eql(u8, f.path[prefix.len..], manifest_digest["sha256:".len..])) {
            blob_saw_manifest = true;
            try std.testing.expectEqualStrings(reg.manifest, f.data.items);
            try std.testing.expectEqual(@as(i64, @intCast(f.data.items.len)), manifest_size);
        }
    }
    try std.testing.expect(blob_saw_manifest);
}

// sha256 returns the raw SHA-256 digest of `data` as a 32-byte value.
fn sha256(data: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return digest;
}

// TestFile is one regular file read out of a wantfs Root: its path and owned
// content bytes.
const TestFile = struct {
    path: []u8,
    data: std.array_list.Managed(u8),
};

// collectTree reads every file in `root` out of the store as owned
// path/content pairs, in the root's path order.
fn collectTree(allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, root: wantfs.Root) !std.array_list.Managed(TestFile) {
    var files = std.array_list.Managed(TestFile).init(allocator);
    errdefer freeFiles(&files);

    var it = try wantfs.Iter.init(allocator, io, ro, root);
    defer it.deinit();

    var cur: ?*TestFile = null;
    while (try it.next()) |entry| {
        switch (entry.value) {
            .info => {
                const f = try files.addOne();
                f.* = .{ .path = try allocator.dupe(u8, entry.key.path), .data = std.array_list.Managed(u8).init(allocator) };
                cur = f;
            },
            .extent => |ext| {
                const f = cur orelse return error.ExtentWithoutFile;
                const start = f.data.items.len;
                try f.data.resize(start + ext.len);
                const got = try ro.get(io, ext.ref.cid, f.data.items[start..]);
                if (got != ext.len) return error.ShortRead;
            },
        }
    }
    return files;
}

// freeFiles releases every owned path and data buffer in `files`, then the
// list itself.
fn freeFiles(files: *std.array_list.Managed(TestFile)) void {
    for (files.items) |f| {
        files.allocator.free(f.path);
        f.data.deinit();
    }
    files.deinit();
}

// findFile returns the file in `files` whose path equals `path`, or null.
fn findFile(files: std.array_list.Managed(TestFile), path: []const u8) ?*TestFile {
    for (files.items) |*f| {
        if (std.mem.eql(u8, f.path, path)) return f;
    }
    return null;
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

