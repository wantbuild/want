const std = @import("std");
const sys = @import("../../sys/root.zig");
const myc = @import("mycelium");
const stores = @import("stores");
const wantfs = @import("wantfs");
const zigcelium = @import("zigcelium");
const oci = @import("oci.zig");

const sha2 = std.crypto.hash.sha2;
const Blake3 = std.crypto.hash.Blake3;

const blake3_salt: [32]u8 = @splat(0);

pub const FileTask = struct {
    /// each URL must have one of the following schemas
    /// http
    /// https
    urls: [][]const u8,
    /// hash is the content-address of the file, verified against the
    /// downloaded bytes. It is an opaque reference (Ref(Opaque)); a spore
    /// program expresses it as a `@<64 hex>` CID literal.
    hash: myc.Ref(anyopaque),
    /// algo is the hash algorithm, sha256 and blake3 are supported.
    algo: []const u8,
};

/// ArchiveFormat is the archive container used by a tree payload.
pub const ArchiveFormat = enum {
    zip,
    tar,
};

/// TreeTask downloads an archive and expands it into a wantfs filesystem,
/// returning the root tree.
pub const TreeTask = struct {
    /// each URL must have one of the following schemas
    /// http
    /// https
    urls: [][]const u8,
    /// hash is the hash of url
    hash: stores.CID,
    /// algo is the hash algorithm, sha256 and blake3 are supported
    algo: []const u8,
    /// format is the archive format the downloaded content is in.
    format: ArchiveFormat,
};

/// OciImageTask pulls a container image from a Docker/OCI registry and
/// writes it into a wantfs filesystem, returning the resulting root tree.
///
/// `url` is the base repository URL for the image, e.g.
/// "https://registry.example.com/v2/library/alpine". `hash` is the digest of
/// the image manifest (the image id) and `algo` is the hash algorithm used to
/// verify the manifest and every blob against its content-address digest.
pub const OciImageTask = struct {
    /// url is the registry repository base URL. schema must be http or https.
    url: []const u8,
    /// algo is the hash algorithm, sha256 and blake3 are supported.
    algo: []const u8,
    /// hash is the digest of the image manifest (the image id).
    hash: stores.CID,
};

/// OciRefTask pulls a container image from a canonical reference string (e.g.
/// "docker.io/debian:bookworm-slim@sha256:<hex>"). The reference is parsed
/// server-side into an OciImageTask.
pub const OciRefTask = struct {
    ref: []const u8,
};

pub const Executor = struct {
    pub const op_names = [_][]const u8{
        "download.file",
        "download.tree",
        "download.oci_image",
        "download.oci_image_ref",
    };

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myc.String)) !void {
        for (op_names) |name| {
            try out.append(try zigcelium.marshal([]const u8, io, s, name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !sys.Result {
        _ = self;
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{
                .{ "file", "download.file", FileTask },
                .{ "tree", "download.tree", TreeTask },
                .{ "oci_image", "download.oci_image", OciImageTask },
                .{ "oci_image_ref", "download.oci_image_ref", OciRefTask },
            },
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .file => |t| try execFile(jc, t),
            .tree => |t| try execTree(jc, t),
            .oci_image => |t| try execOciImage(jc, t),
            .oci_image_ref => |t| try execOciImageRef(jc, t),
        };
    }

    /// execFile downloads from the URLs in order until one of them matches
    /// task.hash. The matching content is streamed into wantfs and its root is
    /// returned marshalled as an AnyValue. If no URL matches, an error is
    /// returned.
    pub fn execFile(jc: *sys.JobCtx, task: FileTask) !sys.Result {
        const root = try downloadMatching(jc, task.urls, task.hash.cid, task.algo);
        return .{ .ok = try zigcelium.makeAnyValue(wantfs.Root, jc.io, jc.store.wo(), root) };
    }

    /// execTree downloads an archive matching task.hash and expands it into a
    /// wantfs filesystem, returning its root marshalled as an AnyValue.
    pub fn execTree(jc: *sys.JobCtx, task: TreeTask) !sys.Result {
        var client = std.http.Client{
            .allocator = jc.allocator,
            .io = jc.io,
        };
        defer client.deinit();

        for (task.urls) |url| {
            const uri = std.Uri.parse(url) catch continue;

            const archive = downloadBytes(jc, &client, uri) catch continue;
            defer jc.allocator.free(archive);

            if (!try oci.algoMatches(archive, task.hash, task.algo)) continue;

            const root = switch (task.format) {
                .tar => try extractTar(jc, archive),
                .zip => try extractZip(jc, archive),
            };
            return .{ .ok = try zigcelium.makeAnyValue(wantfs.Root, jc.io, jc.store.wo(), root) };
        }
        return error.NoUrlMatchesHash;
    }

    /// execOciImage pulls a container image from `task.url` whose manifest hashes
    /// to `task.hash`, and writes the image into a wantfs filesystem as an OCI
    /// image layout (https://github.com/opencontainers/image-spec) that tools
    /// like umoci can unpack:
    ///
    ///   blobs/sha256/<hex> - image blobs (manifest, config, layers), each
    ///                        content-addressed by the SHA-256 of its bytes
    ///   index.json         - an OCI image index referencing the image manifest
    ///   oci-layout         - {"imageLayoutVersion":"1.0.0"}
    ///
    /// The manifest and every blob are verified against their content-address
    /// digest under `task.algo` before being committed. The resulting Root is
    /// returned marshalled as an AnyValue.
    pub fn execOciImage(jc: *sys.JobCtx, task: OciImageTask) !sys.Result {
        var reg = try oci.Registry.init(jc.allocator, jc.io, task.url, task.algo);
        defer reg.deinit();

        const index_body = try reg.manifest(task.hash);
        defer jc.allocator.free(index_body);
        if (index_body.len == 0) return error.DownloadFailed;

        const resolved = try reg.resolveManifest(index_body);
        defer jc.allocator.free(resolved.manifest);
        defer jc.allocator.free(resolved.config);
        defer jc.allocator.free(resolved.layers);

        // The wantfs Writer requires paths in strictly increasing byte order.
        // blobs/sha256/<hex> sorts before index.json, which sorts before
        // oci-layout (b < i < o), so blobs are emitted first and then the two
        // layout metadata files. Blobs are content-addressed, so gather every
        // blob (manifest, config, layers) and sort their paths by digest hex.
        var blobs = std.array_list.Managed(Blob).init(jc.allocator);
        defer blobs.deinit();
        // blob data stays owned here and is freed once wantfs has committed
        // it, since the blob list retains pointers into it after appending.
        var blob_data = std.array_list.Managed([]const u8).init(jc.allocator);
        defer blob_data.deinit();

        // The resolved image manifest is the target of index.json; its digest
        // is the SHA-256 of the manifest bytes.
        try appendBlob(&blobs, resolved.manifest);

        // config blob.
        const config = try reg.blob(resolved.config);
        try blob_data.append(config);
        try appendBlob(&blobs, config);

        // layer blobs, in the application order the manifest lists them. Each
        // digest is freed at the end of its iteration (after reg.blob has
        // consumed it), while the fetched layer data lingers until the write.
        for (resolved.layers) |digest| {
            defer jc.allocator.free(digest);
            const layer = try reg.blob(digest);
            try blob_data.append(layer);
            try appendBlob(&blobs, layer);
        }

        std.mem.sort(Blob, blobs.items, {}, lessBlob);

        var w = wantfs.Writer.init(jc.allocator, jc.io, jc.store.wo());
        defer w.deinit();

        var path_buf: [128]u8 = undefined;
        for (blobs.items) |blob| {
            const path = try std.fmt.bufPrint(&path_buf, "blobs/sha256/{s}", .{blob.hex[0..]});
            try w.putFile(path, 0o100644, blob.data);
        }
        // wantfs has committed the blob bytes, so their data can be released.
        for (blob_data.items) |data| jc.allocator.free(data);

        // index.json is an OCI image index naming the image manifest.
        var manifest_hex_buf: [64]u8 = undefined;
        const manifest_hex = oci.sha256Hex(resolved.manifest, &manifest_hex_buf);
        const manifest_digest = try std.fmt.allocPrint(jc.allocator, "sha256:{s}", .{manifest_hex});
        defer jc.allocator.free(manifest_digest);
        const index_json = try oci.layoutIndex(jc.allocator, manifest_digest, resolved.manifest.len);
        defer jc.allocator.free(index_json);
        try w.putFile("index.json", 0o100644, index_json);

        try w.putFile("oci-layout", 0o100644, "{\"imageLayoutVersion\":\"1.0.0\"}");

        const root = try w.flush();
        return .{ .ok = try zigcelium.makeAnyValue(wantfs.Root, jc.io, jc.store.wo(), root) };
    }

    /// execOciImageRef parses a canonical image reference into an OciImageTask
    /// and delegates to execOciImage.
    pub fn execOciImageRef(jc: *sys.JobCtx, task: OciRefTask) !sys.Result {
        const image = try parseImageRef(jc.allocator, task.ref);
        defer jc.allocator.free(image.url);
        defer jc.allocator.free(image.algo);
        const t = OciImageTask{
            .url = image.url,
            .algo = image.algo,
            .hash = image.hash,
        };
        return execOciImage(jc, t);
    }
};

// parseImageRef resolves a canonical "path:tag@digest" image reference (the
// string the docker stdlib's imageURL builds) into an OciImageTask: the
// registry repository base URL, the digest algorithm, and the pinned manifest
// hash. Docker Hub official images (a single path component) are expanded into
// the library/ namespace. Loopback hosts use http so a hermetic registry mock
// can be addressed by reference.
pub fn parseImageRef(allocator: std.mem.Allocator, ref: []const u8) !OciImageTask {
    const at = std.mem.lastIndexOfScalar(u8, ref, '@') orelse return error.InvalidImageRef;
    const digest = ref[at + 1 ..];
    const path_tag = ref[0..at];
    const path = if (std.mem.lastIndexOfScalar(u8, path_tag, ':')) |c| path_tag[0..c] else path_tag;
    if (path.len == 0) return error.InvalidImageRef;

    // "sha256:<hex>" or bare hex; default to sha256.
    const algo = if (std.mem.indexOfScalar(u8, digest, ':')) |c| digest[0..c] else "sha256";
    const hex = if (std.mem.indexOfScalar(u8, digest, ':')) |c| digest[c + 1 ..] else digest;
    if (hex.len != 64) return error.InvalidImageRef;

    var digest_buf: [128]u8 = undefined;
    const digest_for_cid: []const u8 = if (std.mem.indexOfScalar(u8, digest, ':') != null)
        digest
    else blk: {
        break :blk std.fmt.bufPrint(&digest_buf, "{s}:{s}", .{ algo, hex }) catch return error.InvalidImageRef;
    };

    const slash = std.mem.indexOfScalar(u8, path, '/');
    const host = if (slash) |i| path[0..i] else path;
    const repo = if (slash) |i| path[i + 1 ..] else path;

    const is_docker_hub = std.mem.eql(u8, host, "docker.io");
    const registry_host = if (is_docker_hub) "registry-1.docker.io" else host;
    const repo_path = if (is_docker_hub and std.mem.indexOfScalar(u8, repo, '/') == null)
        try std.fmt.allocPrint(allocator, "library/{s}", .{repo})
    else
        try allocator.dupe(u8, repo);
    defer allocator.free(repo_path);

    const scheme: []const u8 =
        if (is_docker_hub) "https"
        else if (std.mem.startsWith(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "localhost")) "http"
        else "https";

    const url = try std.fmt.allocPrint(allocator, "{s}://{s}/v2/{s}", .{ scheme, registry_host, repo_path });
    const hash = try oci.digestToCid(algo, digest_for_cid);
    return .{
        .url = url,
        .algo = try allocator.dupe(u8, algo),
        .hash = hash,
    };
}

// Blob is a piece of image content together with its content-address hex, for
// emitting an OCI image layout's blobs/sha256/<hex> files in sorted order.
const Blob = struct {
    hex: [64]u8,
    data: []const u8,
};

// appendBlob hashes `data` and appends it to `blobs`, keeping the blob's
// content-address hex together with its bytes for content-addressed storage.
fn appendBlob(blobs: *std.array_list.Managed(Blob), data: []const u8) !void {
    var entry: Blob = undefined;
    entry.data = data;
    _ = oci.sha256Hex(data, &entry.hex);
    try blobs.append(entry);
}

// lessBlob orders blobs by their content-address hex byte string, so blob
// paths (blobs/sha256/<hex>) are emitted in strictly increasing byte order.
fn lessBlob(_: void, a: Blob, b: Blob) bool {
    return std.mem.order(u8, a.hex[0..], b.hex[0..]) == .lt;
}

// downloadBytes fetches `uri` into an owned in-memory slice of the response
// body (HTTP content-encoding decompressed).
fn downloadBytes(jc: *sys.JobCtx, client: *std.http.Client, uri: std.Uri) ![]u8 {
    var sink = std.Io.Writer.Allocating.init(jc.allocator);
    defer sink.deinit();

    const res = try client.fetch(.{
        .location = .{ .uri = uri },
        .response_writer = &sink.writer,
    });
    if (res.status != .ok) return error.DownloadFailed;
    return sink.toOwnedSlice();
}

// extractTar expands a (optionally gzip-compressed) tar archive into a wantfs
// writer, returning the resulting Root.
fn extractTar(jc: *sys.JobCtx, archive: []const u8) !wantfs.Root {
    var input_buf: [64 * 1024]u8 = undefined;
    var mem = MemReader.init(archive, &input_buf);

    var gz: std.compress.flate.Decompress = undefined;
    const is_gzip = archive.len >= 2 and archive[0] == 0x1f and archive[1] == 0x8b;
    const tar_reader: *std.Io.Reader = if (is_gzip) blk: {
        var gz_buf: [64 * 1024]u8 = undefined;
        gz = std.compress.flate.Decompress.init(&mem.reader, .gzip, &gz_buf);
        break :blk &gz.reader;
    } else &mem.reader;

    var w = wantfs.Writer.init(jc.allocator, jc.io, jc.store.wo());
    defer w.deinit();

    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it = std.tar.Iterator.init(tar_reader, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });

    while (try it.next()) |file| {
        switch (file.kind) {
            .file => {
                var fbuf = std.Io.Writer.Allocating.init(jc.allocator);
                defer fbuf.deinit();
                try it.streamRemaining(file, &fbuf.writer);
                const data = try fbuf.toOwnedSlice();
                defer jc.allocator.free(data);
                try w.putFile(file.name, file.mode, data);
            },
            .directory => try w.startFile(file.name, file.mode),
            .sym_link => {},
        }
    }

    return w.flush();
}

// extractZip expands a zip archive into a wantfs writer, returning the
// resulting Root. std.zip requires random access, so the archive is first
// written to a temporary file in the job directory.
fn extractZip(jc: *sys.JobCtx, archive: []const u8) !wantfs.Root {
    try jc.job.dir.writeFile(jc.io, .{ .sub_path = "download.zip", .data = archive });
    var file = try jc.job.dir.openFile(jc.io, "download.zip", .{});
    defer file.close(jc.io);

    var fr_buf: [64 * 1024]u8 = undefined;
    var fr = std.Io.File.Reader.init(file, jc.io, &fr_buf);

    var it = try std.zip.Iterator.init(&fr);

    var w = wantfs.Writer.init(jc.allocator, jc.io, jc.store.wo());
    defer w.deinit();

    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (try it.next()) |entry| {
        try extractZipEntry(jc, &fr, &w, entry, &name_buf);
    }

    return w.flush();
}

fn extractZipEntry(
    jc: *sys.JobCtx,
    fr: *std.Io.File.Reader,
    w: *wantfs.Writer,
    entry: std.zip.Iterator.Entry,
    name_buf: []u8,
) !void {
    if (name_buf.len < entry.filename_len) return error.ZipInsufficientBuffer;
    switch (entry.compression_method) {
        .store, .deflate => {},
        else => return error.UnsupportedCompressionMethod,
    }

    try fr.seekTo(entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader));
    const filename = name_buf[0..entry.filename_len];
    try fr.interface.readSliceAll(filename);

    const local_data_offset = blk: {
        try fr.seekTo(entry.file_offset);
        const lh = try fr.interface.takeStruct(std.zip.LocalFileHeader, .little);
        if (!std.mem.eql(u8, &lh.signature, &std.zip.local_file_header_sig)) return error.ZipBadFileOffset;
        if (lh.filename_len != entry.filename_len) return error.ZipMismatchFilenameLen;
        break :blk @as(u64, lh.filename_len) + @as(u64, lh.extra_len);
    };
    const data_offset = entry.file_offset + @sizeOf(std.zip.LocalFileHeader) + local_data_offset;
    try fr.seekTo(data_offset);

    if (filename.len > 0 and filename[filename.len - 1] == '/') {
        // Directory entries have no content. The trailing slash is preserved
        // so directory paths keep the archive's sorted byte order.
        try w.startFile(filename, 0o040755);
        return;
    }

    var sink = std.Io.Writer.Allocating.init(jc.allocator);
    defer sink.deinit();
    switch (entry.compression_method) {
        .store => try fr.interface.streamExact64(&sink.writer, entry.uncompressed_size),
        .deflate => {
            var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
            var dec = std.compress.flate.Decompress.init(&fr.interface, .raw, &flate_buf);
            try dec.reader.streamExact64(&sink.writer, entry.uncompressed_size);
        },
        else => unreachable,
    }
    const data = try sink.toOwnedSlice();
    defer jc.allocator.free(data);
    try w.putFile(filename, 0o100644, data);
}

// MemReader is an in-memory reader over a slice, used to feed archive decoders
// with an already-downloaded buffer. `buffer` is a working buffer of at least
// a few KB that the reader fills from `data` on demand.
const MemReader = struct {
    data: []const u8,
    pos: usize,
    reader: std.Io.Reader = undefined,

    fn init(data: []const u8, buffer: []u8) MemReader {
        var self = MemReader{ .data = data, .pos = 0 };
        self.reader = .{
            .vtable = &.{ .stream = stream },
            .buffer = buffer,
            .seek = 0,
            .end = 0,
        };
        return self;
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *MemReader = @fieldParentPtr("reader", r);
        if (self.pos >= self.data.len) return error.EndOfStream;
        const buf = try w.writableSliceGreedy(1);
        const n = @min(limit.slice(buf).len, self.data.len - self.pos);
        @memcpy(buf[0..n], self.data[self.pos .. self.pos + n]);
        self.pos += n;
        w.advance(n);
        return n;
    }
};

// downloadMatching downloads from `urls` in order until one of them matches
// `expected` hash, streaming the content into wantfs. It returns the imported
// Root, or error.NoUrlMatchesHash if none match.
fn downloadMatching(
    jc: *sys.JobCtx,
    urls: [][]const u8,
    expected: stores.CID,
    algo: []const u8,
) !wantfs.Root {
    var client = std.http.Client{
        .allocator = jc.allocator,
        .io = jc.io,
    };
    defer client.deinit();

    for (urls) |url| {
        const uri = std.Uri.parse(url) catch continue;

        const root = if (std.mem.eql(u8, algo, "blake3"))
            try streamFile(Blake3, jc, &client, uri, expected, .{ .key = blake3_salt })
        else if (std.mem.eql(u8, algo, "sha256"))
            try streamFile(sha2.Sha256, jc, &client, uri, expected, .{})
        else
            return error.UnsupportedAlgorithm;

        if (root) |rb| return rb;
    }
    return error.NoUrlMatchesHash;
}

// streamFile downloads `uri` and streams the response body into wantfs while a
// `Reader.Hashed` middleware computes its running hash. It returns the
// imported Root if the body's digest matches `expected`, otherwise null.
fn streamFile(
    comptime H: type,
    jc: *sys.JobCtx,
    client: *std.http.Client,
    uri: std.Uri,
    expected: stores.CID,
    init_opts: H.Options,
) !?wantfs.Root {
    var req = try client.request(.GET, uri, .{});
    defer req.deinit();

    try req.sendBodiless();
    var redirect_buf: [8192]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    if (response.head.status != .ok) return null;

    var transfer_buf: [8192]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const decompress_buf = switch (response.head.content_encoding) {
        .identity => @as([]u8, &.{}),
        .zstd => try jc.allocator.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try jc.allocator.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompression,
    };
    defer if (decompress_buf.len > 0) jc.allocator.free(decompress_buf);

    const body = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    const hstate = H.init(init_opts);
    var hash_buf: [8192]u8 = undefined;
    var hashed = std.Io.Reader.hashed(body, hstate, &hash_buf);

    const root = try wantfs.importStream(jc.io, jc.store.wo(), &hashed.reader);

    if (@as(stores.CID, @bitCast(finalDigest(H, &hashed.hasher))) != expected) return null;
    return root;
}

fn finalDigest(comptime H: type, hasher: *H) [32]u8 {
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

test {
    _ = @import("download_test.zig");
}
