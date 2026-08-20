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
    /// hash is the hash of url
    hash: stores.CID,
    /// algo is the hash algorithm, sha256 and blake3 are supported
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

pub const Executor = struct {
    pub const op_names = [_][]const u8{
        "download.file",
        "download.tree",
        "download.oci_image",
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
        };
    }

    /// execFile downloads from the URLs in order until one of them matches
    /// task.hash. The matching content is streamed into wantfs and its root is
    /// returned marshalled as an AnyValue. If no URL matches, an error is
    /// returned.
    pub fn execFile(jc: *sys.JobCtx, task: FileTask) !sys.Result {
        const root = try downloadMatching(jc, task.urls, task.hash, task.algo);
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
    /// to `task.hash`, and writes the image into a wantfs filesystem:
    ///
    ///   index.json    - the root manifest/index bytes served for the image id
    ///   manifest.json - the resolved image manifest for the chosen platform
    ///   config.json   - the image config blob
    ///   blob/NNNNNN-<hex> - the image layer blobs, ordered, content-addressed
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

        var w = wantfs.Writer.init(jc.allocator, jc.io, jc.store.wo());
        defer w.deinit();

        // The wantfs Writer requires paths in strictly increasing byte order,
        // so files are added sorted by name: layers, then config, index and
        // manifest. Layers keep their application order via a zero-padded
        // index prefix (which also sorts lexicographically) and embed their
        // content-address digest for provenance.
        var layer_name_buf: [64 + 16]u8 = undefined;
        for (resolved.layers, 0..) |digest, i| {
            defer jc.allocator.free(digest);
            const layer = try reg.blob(digest);
            defer jc.allocator.free(layer);

            const cid = try oci.digestToCid(task.algo, digest);
            var hex_buf: [64]u8 = undefined;
            const hex = oci.cidToHex(cid, &hex_buf);
            const layer_name = try std.fmt.bufPrint(&layer_name_buf, "blob/{d:0>6}-{s}", .{ i, hex });
            try w.putFile(layer_name, 0o100644, layer);
        }
        jc.allocator.free(resolved.layers);

        // config.json is the image configuration blob.
        const config = try reg.blob(resolved.config);
        defer jc.allocator.free(config);
        jc.allocator.free(resolved.config);
        try w.putFile("config.json", 0o100644, config);

        // index.json is the root manifest/index bytes served for the image id.
        try w.putFile("index.json", 0o100644, index_body);

        // manifest.json is the resolved single-image manifest.
        try w.putFile("manifest.json", 0o100644, resolved.manifest);
        defer jc.allocator.free(resolved.manifest);

        const root = try w.flush();
        return .{ .ok = try zigcelium.makeAnyValue(wantfs.Root, jc.io, jc.store.wo(), root) };
    }
};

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
