//! layout.zig reads an OCI image layout (opencontainers/image-spec) out of a
//! wantfs tree. It is the push-side counterpart of oci.zig's layout writer:
//! index.json and oci-layout sit at the root, and the image's documents are
//! content-addressed under blobs/sha256/<hex>.
//!
//! load resolves the layout's document graph: the top-level index.json is the
//! document tags point at, the manifests it (transitively) references are
//! pushed by digest, and their config and layer blobs are uploaded. Every blob
//! is verified against its sha256 content address as it is read.
//!
//! Everything load returns is allocated with the caller's allocator and is
//! freed by freeing the allocator itself (pass an arena); partial allocations
//! are not released on error.

const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs");

const sha2 = std.crypto.hash.sha2;

/// media_type_oci_index and media_type_oci_manifest are the media types the
/// layout's documents carry; the docker aliases only differ by name.
pub const media_type_oci_index = "application/vnd.oci.image.index.v1+json";
pub const media_type_oci_manifest = "application/vnd.oci.image.manifest.v1+json";

/// Blob is one content-addressed blob to upload: a config or a layer.
pub const Blob = struct {
    /// digest is the content address, "sha256:<hex>".
    digest: []const u8,
    /// data is the verified blob's bytes.
    data: []const u8,
};

/// Manifest is one document the top-level index references (directly or
/// through another index), to be pushed by digest.
pub const Manifest = struct {
    /// digest is the manifest's content address, "sha256:<hex>".
    digest: []const u8,
    media_type: []const u8,
    data: []const u8,
};

/// Layout is a parsed OCI image layout.
pub const Layout = struct {
    /// top is index.json, the document the tags point at.
    top: []const u8,
    top_media_type: []const u8,
    top_digest: []const u8,
    /// manifests are the documents referenced by top, by digest.
    manifests: []Manifest,
    /// blobs are the config and layer blobs referenced by the manifests.
    blobs: []Blob,

    /// load parses the OCI image layout rooted at `root`.
    pub fn load(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, root: wantfs.Segment) !Layout {
        const marker = wantfs.readFileAlloc(io, alloc, ro, root, "oci-layout") catch |err| switch (err) {
            error.FileNotFound => return error.InvalidLayout,
            else => return err,
        };
        defer alloc.free(marker);
        if (std.mem.indexOf(u8, marker, "\"imageLayoutVersion\":\"1.0.0\"") == null) return error.InvalidLayout;

        const index = wantfs.readFileAlloc(io, alloc, ro, root, "index.json") catch |err| switch (err) {
            error.FileNotFound => return error.InvalidLayout,
            else => return err,
        };

        var collect = Collect{
            .io = io,
            .alloc = alloc,
            .ro = ro,
            .root = root,
            .blobs = std.array_list.Managed(Blob).init(alloc),
            .manifests = std.array_list.Managed(Manifest).init(alloc),
            .seen_blobs = std.StringHashMap(void).init(alloc),
            .seen_manifests = std.StringHashMap(void).init(alloc),
        };
        defer {
            collect.seen_blobs.deinit();
            collect.seen_manifests.deinit();
        }

        var parsed = std.json.parseFromSlice(std.json.Value, alloc, index, .{}) catch return error.InvalidLayout;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return error.InvalidLayout,
        };
        const descriptors = obj.get("manifests") orelse return error.InvalidLayout;
        try collect.descriptors(descriptors);

        const top_media = jsonString(obj, "mediaType") orelse media_type_oci_index;
        return .{
            .top = index,
            .top_media_type = if (std.mem.eql(u8, top_media, media_type_oci_index))
                media_type_oci_index
            else
                try alloc.dupe(u8, top_media),
            .top_digest = try digestOf(alloc, index),
            .manifests = try collect.manifests.toOwnedSlice(),
            .blobs = try collect.blobs.toOwnedSlice(),
        };
    }
};

// Collect walks the layout's document graph, deduplicating documents and
// blobs by digest while it goes.
const Collect = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    ro: stores.RO,
    root: wantfs.Segment,
    blobs: std.array_list.Managed(Blob),
    manifests: std.array_list.Managed(Manifest),
    seen_blobs: std.StringHashMap(void),
    seen_manifests: std.StringHashMap(void),

    fn descriptors(self: *Collect, value: std.json.Value) anyerror!void {
        const arr = switch (value) {
            .array => |a| a,
            else => return error.InvalidLayout,
        };
        for (arr.items) |descriptor| {
            const obj = switch (descriptor) {
                .object => |o| o,
                else => return error.InvalidLayout,
            };
            const digest = jsonString(obj, "digest") orelse return error.InvalidLayout;
            const media_type = jsonString(obj, "mediaType") orelse media_type_oci_manifest;
            try self.document(digest, media_type);
        }
    }

    // document reads the manifest `digest` and, when it is an index, recurses
    // into the descriptors it carries. Every document the layout holds is
    // recorded so the push can upload it by digest.
    fn document(self: *Collect, digest: []const u8, media_type: []const u8) anyerror!void {
        if (self.seen_manifests.contains(digest)) return;
        const data = try self.readBlob(digest);
        const digest_owned = try self.alloc.dupe(u8, digest);
        errdefer self.alloc.free(digest_owned);
        const media_owned = try self.alloc.dupe(u8, media_type);
        errdefer self.alloc.free(media_owned);
        try self.manifests.append(.{ .digest = digest_owned, .media_type = media_owned, .data = data });
        try self.seen_manifests.put(digest_owned, {});

        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, data, .{}) catch return error.InvalidLayout;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return error.InvalidLayout,
        };

        if (isIndexMediaType(media_type)) {
            const child = obj.get("manifests") orelse return error.InvalidLayout;
            return try self.descriptors(child);
        }

        const config = obj.get("config") orelse return error.InvalidLayout;
        const config_obj = switch (config) {
            .object => |o| o,
            else => return error.InvalidLayout,
        };
        const config_digest = jsonString(config_obj, "digest") orelse return error.InvalidLayout;
        try self.blob(config_digest);

        const layers = obj.get("layers") orelse return error.InvalidLayout;
        const layer_arr = switch (layers) {
            .array => |a| a,
            else => return error.InvalidLayout,
        };
        for (layer_arr.items) |layer| {
            const layer_obj = switch (layer) {
                .object => |o| o,
                else => return error.InvalidLayout,
            };
            const layer_digest = jsonString(layer_obj, "digest") orelse return error.InvalidLayout;
            const layer_media = jsonString(layer_obj, "mediaType") orelse "";
            // Foreign layers are fetched from the URLs the manifest carries,
            // not from the registry, so the layout does not hold their bytes.
            if (std.mem.indexOf(u8, layer_media, "foreign") != null) continue;
            try self.blob(layer_digest);
        }
    }

    fn blob(self: *Collect, digest: []const u8) !void {
        if (self.seen_blobs.contains(digest)) return;
        const data = try self.readBlob(digest);
        const digest_owned = try self.alloc.dupe(u8, digest);
        errdefer self.alloc.free(digest_owned);
        try self.blobs.append(.{ .digest = digest_owned, .data = data });
        try self.seen_blobs.put(digest_owned, {});
    }

    // readBlob reads blobs/sha256/<hex> and verifies it against its digest.
    fn readBlob(self: *Collect, digest: []const u8) ![]u8 {
        const hex = digestHex(digest) orelse return error.UnsupportedDigest;
        const path = try std.fmt.allocPrint(self.alloc, "blobs/sha256/{s}", .{hex});
        defer self.alloc.free(path);
        const data = wantfs.readFileAlloc(self.io, self.alloc, self.ro, self.root, path) catch |err| switch (err) {
            error.FileNotFound => return error.InvalidLayout,
            else => return err,
        };
        if (!sha256Matches(data, hex)) {
            self.alloc.free(data);
            return error.BlobDigestMismatch;
        }
        return data;
    }
};

// jsonString reads a string field out of a JSON object, or null when the
// field is missing or not a string.
fn jsonString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

// isIndexMediaType reports whether `media_type` names an index or a manifest
// list (as opposed to a concrete image manifest).
fn isIndexMediaType(media_type: []const u8) bool {
    return std.mem.indexOf(u8, media_type, "index") != null or std.mem.indexOf(u8, media_type, "list") != null;
}

// digestHex returns the hex part of a "sha256:<hex>" content address, or null
// for any other algorithm.
fn digestHex(digest: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, digest, "sha256:")) return null;
    const hex = digest["sha256:".len..];
    if (hex.len != 64) return null;
    for (hex) |c| {
        _ = std.fmt.charToDigit(c, 16) catch return null;
    }
    return hex;
}

// sha256Matches reports whether `data`'s sha256 hex digest is `hex`.
fn sha256Matches(data: []const u8, hex: []const u8) bool {
    var digest: [32]u8 = undefined;
    sha2.Sha256.hash(data, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    return std.mem.eql(u8, &actual, hex);
}

// digestOf returns the "sha256:<hex>" content address of `data`.
fn digestOf(alloc: std.mem.Allocator, data: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    sha2.Sha256.hash(data, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(alloc, "sha256:{s}", .{hex});
}
