const std = @import("std");
const stores = @import("stores");
const oci = @import("oci.zig");

test "digestToCid and cidToHex round-trip" {
    const digest = "sha256:00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
    const cid = try oci.digestToCid("sha256", digest);

    var out: [64]u8 = undefined;
    const hex = oci.cidToHex(cid, &out);
    try std.testing.expectEqualStrings(digest[7..], hex);

    const back = try oci.digestToCid("sha256", digest);
    try std.testing.expectEqual(cid, back);
}

test "digestToCid rejects malformed digests" {
    try std.testing.expectError(error.InvalidDigest, oci.digestToCid("sha256", "not-a-digest"));
    try std.testing.expectError(error.InvalidDigest, oci.digestToCid("sha256", "sha256:short"));
}

test "algoMatches verifies and rejects sha256 content" {
    const data = "hello wantfs";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const cid: stores.CID = @bitCast(digest);

    try std.testing.expect(try oci.algoMatches(data, cid, "sha256"));
    try std.testing.expect(!try oci.algoMatches(data, @as(stores.CID, 0), "sha256"));
}

test "sha256Hex matches the sha256 content digest of the data" {
    const data = "hello wantfs";
    var buf: [64]u8 = undefined;
    const hex = oci.sha256Hex(data, &buf);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const expected_cid: stores.CID = @bitCast(digest);
    var digest_str: [71]u8 = undefined;
    const digest_with_algo = try std.fmt.bufPrint(&digest_str, "sha256:{s}", .{hex});
    try std.testing.expectEqual(expected_cid, try oci.digestToCid("sha256", digest_with_algo));
}

test "layoutIndex renders a v1.0.0 OCI image index naming one manifest" {
    const digest = "sha256:00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
    const index_json = try oci.layoutIndex(std.testing.allocator, digest, 1234);
    defer std.testing.allocator.free(index_json);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, index_json, .{});
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.IndexNotAnObject,
    };
    try std.testing.expectEqual(@as(i64, 2), obj.get("schemaVersion").?.integer);
    try std.testing.expectEqualStrings("application/vnd.oci.image.index.v1+json", obj.get("mediaType").?.string);
    const manifests = switch (obj.get("manifests").?) {
        .array => |a| a,
        else => return error.IndexManifestsNotAnArray,
    };
    try std.testing.expectEqual(@as(usize, 1), manifests.items.len);
    const descriptor = switch (manifests.items[0]) {
        .object => |o| o,
        else => return error.IndexDescriptorNotAnObject,
    };
    try std.testing.expectEqualStrings("application/vnd.oci.image.manifest.v1+json", descriptor.get("mediaType").?.string);
    try std.testing.expectEqualStrings(digest, descriptor.get("digest").?.string);
    try std.testing.expectEqual(@as(i64, 1234), descriptor.get("size").?.integer);
    const annotations = switch (descriptor.get("annotations").?) {
        .object => |o| o,
        else => return error.DescriptorAnnotationsNotAnObject,
    };
    try std.testing.expectEqualStrings("latest", annotations.get("org.opencontainers.image.ref.name").?.string);
}
