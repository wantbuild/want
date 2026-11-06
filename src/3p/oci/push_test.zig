const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs");
const oci = @import("oci.zig");
const oci_mock = @import("oci_mock.zig");

const config_bytes = "{\"architecture\":\"amd64\",\"os\":\"linux\",\"test\":\"oci-push\"}";
const layer_bytes = "push test layer bytes\n";

// sha256HexOf returns the lowercase hex SHA-256 digest of `data`.
fn sha256HexOf(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

// digestOf returns the "sha256:<hex>" content address of `data`.
fn digestOf(alloc: std.mem.Allocator, data: []const u8) ![]const u8 {
    const hex = sha256HexOf(data);
    return std.fmt.allocPrint(alloc, "sha256:{s}", .{hex});
}

// layoutSegment writes a minimal OCI image layout into `wo`: one manifest
// referencing a config and a layer, plus index.json and oci-layout. With
// `corrupt_config` the config's bytes do not match the digest the manifest
// references. The returned tree owns nothing; the store does.
fn layoutSegment(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, corrupt_config: bool) !wantfs.Segment {
    const config_hex = sha256HexOf(config_bytes);
    const layer_hex = sha256HexOf(layer_bytes);

    const manifest = try std.fmt.allocPrint(
        alloc,
        "{{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\"," ++
            "\"config\":{{\"mediaType\":\"application/vnd.oci.image.config.v1+json\"," ++
            "\"digest\":\"sha256:{s}\",\"size\":{d}}}," ++
            "\"layers\":[{{\"mediaType\":\"application/vnd.oci.image.layer.v1.tar\"," ++
            "\"digest\":\"sha256:{s}\",\"size\":{d}}}]}}",
        .{ config_hex[0..], config_bytes.len, layer_hex[0..], layer_bytes.len },
    );
    defer alloc.free(manifest);
    const manifest_hex = sha256HexOf(manifest);

    const manifest_digest = try std.fmt.allocPrint(alloc, "sha256:{s}", .{manifest_hex});
    defer alloc.free(manifest_digest);
    const index = try oci.layoutIndex(alloc, manifest_digest, manifest.len);
    defer alloc.free(index);

    const Item = struct { hex: []const u8, data: []const u8 };
    var items = [_]Item{
        .{ .hex = config_hex[0..], .data = if (corrupt_config) "corrupt config bytes" else config_bytes },
        .{ .hex = layer_hex[0..], .data = layer_bytes },
        .{ .hex = manifest_hex[0..], .data = manifest },
    };
    std.mem.sort(Item, &items, {}, struct {
        fn lessThan(_: void, a: Item, b: Item) bool {
            return std.mem.order(u8, a.hex, b.hex) == .lt;
        }
    }.lessThan);

    // The Writer requires strictly increasing paths: the layout directories
    // come first, then the blobs in digest order, then the two root files.
    var w = try wantfs.Writer.init(alloc, wo);
    defer w.deinit();
    try w.startFile(io, "blobs/", 0o040000 | 0o755);
    try w.startFile(io, "blobs/sha256/", 0o040000 | 0o755);
    for (items) |item| {
        const path = try std.fmt.allocPrint(alloc, "blobs/sha256/{s}", .{item.hex});
        defer alloc.free(path);
        try w.putFile(io, path, 0o100644, item.data);
    }
    try w.putFile(io, "index.json", 0o100644, index);
    try w.putFile(io, "oci-layout", 0o100644, "{\"imageLayoutVersion\":\"1.0.0\"}");
    return (try w.flush(io)).clone(std.testing.allocator);
}

test "layout.load resolves the document graph and verifies blobs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const root = try layoutSegment(std.testing.io, alloc, mem.wo(), false);
    defer root.deinit(std.testing.allocator);
    const layout = try oci.Layout.load(std.testing.io, alloc, mem.ro(), root);

    try std.testing.expectEqual(@as(usize, 1), layout.manifests.len);
    try std.testing.expectEqual(@as(usize, 2), layout.blobs.len);
    try std.testing.expect(std.mem.startsWith(u8, layout.top_digest, "sha256:"));
    try std.testing.expectEqualStrings("application/vnd.oci.image.index.v1+json", layout.top_media_type);

    // A blob whose bytes do not match its content address is rejected.
    var mem2 = stores.Mem.init(alloc);
    defer mem2.deinit();
    const corrupt = try layoutSegment(std.testing.io, alloc, mem2.wo(), true);
    defer corrupt.deinit(std.testing.allocator);
    try std.testing.expectError(error.BlobDigestMismatch, oci.Layout.load(std.testing.io, alloc, mem2.ro(), corrupt));
}

test "client pushes a layout, then skips everything the registry holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var mock = try oci_mock.MockRegistry.init(alloc, std.testing.io, "127.0.0.1");
    defer mock.deinit();
    mock.require_creds = true;
    try mock.start();

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();
    const root = try layoutSegment(std.testing.io, alloc, mem.wo(), false);
    defer root.deinit(std.testing.allocator);

    var client = try oci.Client.init(alloc, std.testing.io, mock.base, "sha256", .{
        .username = "test-user",
        .password = "test-pass",
    });
    defer client.deinit();

    const first = try client.pushLayout(mem.ro(), root, &.{ "v1", "latest" });
    try std.testing.expect(std.mem.startsWith(u8, first.digest, "sha256:"));
    try std.testing.expectEqual(@as(usize, 2), first.tags.len);

    // Everything the tags name is now present in the repository: the config
    // and layer blobs, the manifest by digest, and both tags.
    try std.testing.expectEqual(@as(usize, 2), mock.blob_uploads);
    try std.testing.expectEqual(@as(usize, 3), mock.manifest_puts);
    try std.testing.expectEqualStrings(first.digest, mock.tags.get("v1").?);
    try std.testing.expectEqualStrings(first.digest, mock.tags.get("latest").?);
    const config_digest = try digestOf(alloc, config_bytes);
    const layer_digest = try digestOf(alloc, layer_bytes);
    try std.testing.expect(mock.pushed_blobs.contains(config_digest));
    try std.testing.expect(mock.pushed_blobs.contains(layer_digest));

    // The token endpoint required the Basic credentials; the registry calls
    // carried the bearer token it returned.
    const token_req = oci_mock.Request.find(mock.requests.items, .GET, "/token") orelse return error.MissingRequest;
    try std.testing.expect(std.mem.startsWith(u8, token_req.authorization, "Basic "));
    const upload_req = oci_mock.Request.find(mock.requests.items, .POST, "/blobs/uploads/") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("Bearer sekret", upload_req.authorization);

    // A second push of the same layout is a no-op: nothing is uploaded, but
    // the result is the same.
    const pushed_before = mock.blob_uploads;
    const manifests_before = mock.manifest_puts;
    const second = try client.pushLayout(mem.ro(), root, &.{ "v1", "latest" });
    try std.testing.expectEqualStrings(first.digest, second.digest);
    try std.testing.expectEqual(pushed_before, mock.blob_uploads);
    try std.testing.expectEqual(manifests_before, mock.manifest_puts);
}

test "client retags when the registry's tag points elsewhere" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var mock = try oci_mock.MockRegistry.init(alloc, std.testing.io, "127.0.0.1");
    defer mock.deinit();
    try mock.start();
    try mock.setTag("latest", "sha256:0000000000000000000000000000000000000000000000000000000000000000");

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();
    const root = try layoutSegment(std.testing.io, alloc, mem.wo(), false);
    defer root.deinit(std.testing.allocator);

    var client = try oci.Client.init(alloc, std.testing.io, mock.base, "sha256", null);
    defer client.deinit();

    const pushed = try client.pushLayout(mem.ro(), root, &.{"latest"});
    try std.testing.expectEqualStrings(pushed.digest, mock.tags.get("latest").?);
    // One manifest PUT for the child by digest, one for the retagged latest.
    try std.testing.expectEqual(@as(usize, 2), mock.manifest_puts);
}

test "client reports API failures with a detail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var mock = try oci_mock.MockRegistry.init(alloc, std.testing.io, "127.0.0.1");
    defer mock.deinit();
    mock.require_creds = true;
    try mock.start();

    var client = try oci.Client.init(alloc, std.testing.io, mock.base, "sha256", .{
        .username = "test-user",
        .password = "wrong-password",
    });
    defer client.deinit();

    const config_digest = try digestOf(alloc, config_bytes);
    try std.testing.expectError(error.OciApi, client.headBlob(config_digest));
    try std.testing.expect(client.detail != null);
    try std.testing.expect(std.mem.indexOf(u8, client.detail.?, "401") != null);
}
