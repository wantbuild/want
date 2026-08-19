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
